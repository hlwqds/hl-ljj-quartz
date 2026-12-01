/*
 * SPDX-FileCopyrightText: 2021-2026 Espressif Systems (Shanghai) CO LTD
 *
 * SPDX-License-Identifier: CC0-1.0
 *
 * ESP32-S31 Thread Border Router lab node.
 *
 * Derived from the ESP-IDF OpenThread Border Router example
 * (Public Domain / CC0 licensed, at your option).
 *
 * Backbone: Wi-Fi STA to the lab hotspot (SSID/password via Kconfig, DHCP address).
 * Thread:   fixed Active Dataset, native 802.15.4 radio, FTD + border router.
 * HTTP:     GET /status and GET /devices on port 80.
 * Discovery: UDP 49199 responder announcing the HTTP endpoint (DHCP address varies).
 */

#include <errno.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "sdkconfig.h"
#include "esp_check.h"
#include "esp_coexist.h"
#include "esp_console.h"
#include "esp_err.h"
#include "esp_event.h"
#include "esp_http_server.h"
#include "esp_log.h"
#include "esp_mac.h"
#include "esp_netif.h"
#include "esp_wifi.h"
#include "esp_openthread.h"
#include "esp_openthread_border_router.h"
#include "esp_openthread_lock.h"
#include "esp_openthread_types.h"
#include "esp_ot_config.h"
#include "esp_openthread_netif_glue.h"
#include "esp_vfs_eventfd.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "lab_ot_tap.h"
#include "lwip/sockets.h"
#include "mdns.h"
#include "nvs_flash.h"
#include "openthread/dataset.h"
#include "openthread/instance.h"
#include "openthread/link.h"
#include "openthread/thread.h"

#ifndef DIAG_NO_THREAD
#define DIAG_NO_THREAD 0
#endif

#define TAG "s31_br"

#define FIRMWARE_VERSION            "0.1.0"
#define SELF_NODE_NAME              "S31-BR"
#define HTTPD_MAX_NEIGHBORS         10
#define THREAD_MONITOR_PERIOD_MS    5000
#define DISCOVERY_PORT              49199

/* Backbone credentials come from Kconfig so they stay in the gitignored sdkconfig. */
#define WIFI_SSID                   CONFIG_LAB_WIFI_SSID
#define WIFI_PASSWORD               CONFIG_LAB_WIFI_PASSWORD

_Static_assert(sizeof(WIFI_SSID) > 1, "CONFIG_LAB_WIFI_SSID is empty: idf.py menuconfig -> Thread lab");
_Static_assert(sizeof(WIFI_SSID) <= 32, "CONFIG_LAB_WIFI_SSID is longer than 31 bytes");
_Static_assert(sizeof(WIFI_PASSWORD) <= 64, "CONFIG_LAB_WIFI_PASSWORD is longer than 63 bytes");

/* Fixed Active Operational Dataset from practice/thread-lab/PROTOCOL.md
 * (same TLV blob as the ESP-IDF ot_cli README example).
 *
 * Decoded TLVs: ActiveTimestamp, Channel (page 0, ch 24), ChannelMask,
 * Extended PAN ID fe7bb701f5f1125d, Mesh-Local Prefix fd75:cbde:7c66:47bd::/64,
 * Master Key, Network Name "OpenThread-5832", PAN ID 0x5832, PSKc, SecurityPolicy.
 * The C6 node must be provisioned with the exact same TLVs. */
#define OT_ACTIVE_DATASET_TLVS_HEX \
    "0e080000000000010000000300001835060004001fffe00208fe7bb701f5f1125d" \
    "0708fd75cbde7c6647bd0510b3914792d44f45b6c7d76eb9306eec94" \
    "030f4f70656e5468726561642d35383332010258320410e35c581af5029b054fc904a24c2b27700c0402a0fff8"

/* ESP 802.15.4 EUI-64 = base_mac[0..2] + efuse MAC_EXT[0..1] + base_mac[3..5]
 * (esp_hw_support/mac_addr.c, ESP_MAC_IEEE802154 case). The lab C6 node's base
 * MAC is 90:64:9b:90:cd:fc, which pins 6 of the 8 extended-address bytes. */
static const uint8_t k_c6_eui64_prefix[3] = {0x90, 0x64, 0x9b};
static const uint8_t k_c6_eui64_suffix[3] = {0x90, 0xcd, 0xfc};

static esp_netif_t *s_backbone_netif;

#if CONFIG_OPENTHREAD_CLI
static esp_console_repl_t *s_repl;
#endif

/* ---------------- OpenThread helpers (call with the OT lock held) ---------------- */

static const char *role_to_str(otDeviceRole role)
{
    switch (role) {
    case OT_DEVICE_ROLE_DISABLED:
        return "disabled";
    case OT_DEVICE_ROLE_DETACHED:
        return "detached";
    case OT_DEVICE_ROLE_CHILD:
        return "child";
    case OT_DEVICE_ROLE_ROUTER:
        return "router";
    case OT_DEVICE_ROLE_LEADER:
        return "leader";
    default:
        return "unknown";
    }
}

/* 16 lowercase hex chars, no separators. */
static void fmt_extaddr(char out[17], const uint8_t m8[8])
{
    for (int i = 0; i < 8; i++) {
        snprintf(&out[i * 2], 3, "%02x", m8[i]);
    }
    out[16] = '\0';
}

/* RLOC16 of the partition leader; the leader shows up as a plain router in the
 * neighbor table, so compare against its mesh-local RLOC address (last 2 bytes). */
static uint16_t leader_rloc16(otInstance *ot)
{
    otIp6Address rloc = {0};

    /* OT_ERROR_INVALID_STATE (no leader) leaves the zeroed address -> 0, no match. */
    (void)otThreadGetLeaderRloc(ot, &rloc);
    return (uint16_t)((rloc.mFields.m8[14] << 8) | rloc.mFields.m8[15]);
}

/* The lab C6 node, identified by its fixed base MAC (see k_c6_eui64_* above).
 * NULL means unknown neighbor -> caller falls back to "node-<last 4 hex>". */
static const char *c6_node_name(const otExtAddress *extaddr)
{
    if (memcmp(extaddr->m8, k_c6_eui64_prefix, sizeof(k_c6_eui64_prefix)) == 0 &&
            memcmp(&extaddr->m8[5], k_c6_eui64_suffix, sizeof(k_c6_eui64_suffix)) == 0) {
        return "C6-NODE";
    }
    return NULL;
}

typedef struct {
    char network[OT_NETWORK_NAME_MAX_SIZE + 1];
    unsigned panid;
    unsigned channel;
    const char *role;
    int neighbors;
    char self_extaddr[17];
    unsigned self_rloc16;
} thread_snapshot_t;

static void ot_snapshot(thread_snapshot_t *snap)
{
    otInstance *ot = esp_openthread_get_instance();
    otNeighborInfoIterator iter = OT_NEIGHBOR_INFO_ITERATOR_INIT;
    otNeighborInfo info;

    memset(snap, 0, sizeof(*snap));
    snprintf(snap->network, sizeof(snap->network), "%s", otThreadGetNetworkName(ot));
    snap->panid = otLinkGetPanId(ot);
    snap->channel = otLinkGetChannel(ot);
    snap->role = role_to_str(otThreadGetDeviceRole(ot));
    snap->self_rloc16 = otThreadGetRloc16(ot);
    fmt_extaddr(snap->self_extaddr, otLinkGetExtendedAddress(ot)->m8);

    while (otThreadGetNextNeighborInfo(ot, &iter, &info) == OT_ERROR_NONE) {
        snap->neighbors++;
    }
}

/* ---------------- Wi-Fi STA backbone ---------------- */

/* Hotspot toggled or out of range: keep retrying so the router recovers without a reboot. */
static void wifi_event_handler(void *arg, esp_event_base_t base, int32_t id, void *data)
{
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        esp_wifi_connect();
    }
}


static void wifi_sta_start(void)
{
    wifi_init_config_t cfg = WIFI_INIT_CONFIG_DEFAULT();
    wifi_config_t sta_config = { 0 };
    esp_netif_ip_info_t ip_info = {0};

    s_backbone_netif = esp_netif_create_default_wifi_sta();

    ESP_ERROR_CHECK(esp_wifi_init(&cfg));
    ESP_ERROR_CHECK(esp_coex_wifi_i154_enable());
    ESP_ERROR_CHECK(esp_wifi_set_storage(WIFI_STORAGE_RAM));
    ESP_ERROR_CHECK(esp_wifi_set_mode(WIFI_MODE_STA));
    ESP_ERROR_CHECK(esp_event_handler_register(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED,
                                               wifi_event_handler, NULL));

    memcpy(sta_config.sta.ssid, WIFI_SSID, strlen(WIFI_SSID));
    memcpy(sta_config.sta.password, WIFI_PASSWORD, strlen(WIFI_PASSWORD));
    sta_config.sta.threshold.authmode = WIFI_AUTH_WPA2_PSK;
    ESP_ERROR_CHECK(esp_wifi_set_config(WIFI_IF_STA, &sta_config));
    ESP_ERROR_CHECK(esp_wifi_start());
    ESP_ERROR_CHECK(esp_wifi_connect());
    /* Keep the radio on: with modem-sleep the hotspot buffers frames until DTIM beacons
     * (measured ping avg 64 ms / tail 490 ms, vs 26 ms / 159 ms with PS off). */
    ESP_ERROR_CHECK(esp_wifi_set_ps(WIFI_PS_NONE));

    for (int i = 0; i < 30; i++) {
        if (esp_netif_get_ip_info(s_backbone_netif, &ip_info) == ESP_OK &&
            ip_info.ip.addr != 0) {
            break;
        }
        vTaskDelay(pdMS_TO_TICKS(1000));
    }
    ESP_LOGI(TAG, "Wi-Fi STA up: SSID=%s ip=" IPSTR, WIFI_SSID, IP2STR(&ip_info.ip));
}

/* ---------------- Border router discovery ---------------- */

/* The hotspot DHCP address changes between sessions and the hotspot-hosting phone
 * cannot resolve mDNS on its own downstream link, so the app finds us by
 * broadcasting on the hotspot subnet (see PROTOCOL.md). Answer any datagram on
 * DISCOVERY_PORT with our HTTP endpoint. */
static void discovery_task(void *ctx)
{
    static const char reply[] = "{\"device\":\"s31-thread-br\",\"port\":80}";
    struct sockaddr_in addr = {
        .sin_family = AF_INET,
        .sin_addr.s_addr = htonl(INADDR_ANY),
        .sin_port = htons(DISCOVERY_PORT),
    };
    int fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP);

    if (fd < 0 || bind(fd, (struct sockaddr *)&addr, sizeof(addr)) != 0) {
        ESP_LOGE(TAG, "discovery socket failed: errno=%d", errno);
        if (fd >= 0) {
            close(fd);
        }
        vTaskDelete(NULL);
    }
    ESP_LOGI(TAG, "Discovery responder listening on UDP %d", DISCOVERY_PORT);

    for (;;) {
        struct sockaddr_in peer = {0};
        socklen_t peer_len = sizeof(peer);
        char buf[32];

        if (recvfrom(fd, buf, sizeof(buf), 0, (struct sockaddr *)&peer, &peer_len) < 0) {
            if (errno != EINTR) {
                vTaskDelay(pdMS_TO_TICKS(50));
            }
            continue;
        }
        ESP_LOGI(TAG, "Discovery probe from " IPSTR ":%u",
                 IP2STR((const ip4_addr_t *)&peer.sin_addr), ntohs(peer.sin_port));
        if (sendto(fd, reply, sizeof(reply) - 1, 0, (struct sockaddr *)&peer, peer_len) < 0) {
            ESP_LOGW(TAG, "discovery reply failed: errno=%d", errno);
        }
    }
}

/* ---------------- Thread ---------------- */

static int hex_digit(char c)
{
    if (c >= '0' && c <= '9') {
        return c - '0';
    }
    if (c >= 'a' && c <= 'f') {
        return c - 'a' + 10;
    }
    if (c >= 'A' && c <= 'F') {
        return c - 'A' + 10;
    }
    return -1;
}

static size_t hex_to_bytes(const char *hex, uint8_t *out, size_t out_size)
{
    size_t len = strlen(hex);
    if (len % 2 != 0 || len / 2 > out_size) {
        return 0;
    }
    for (size_t i = 0; i < len; i += 2) {
        int hi = hex_digit(hex[i]);
        int lo = hex_digit(hex[i + 1]);
        if (hi < 0 || lo < 0) {
            return 0;
        }
        out[i / 2] = (uint8_t)((hi << 4) | lo);
    }
    return len / 2;
}

/* Apply the fixed Active Dataset and enable the Thread stack (forms/attaches
 * automatically; the device becomes the leader of the 2-node lab network). */
static esp_err_t thread_auto_start(void)
{
    otOperationalDatasetTlvs dataset = { 0 };
    uint8_t tlv_bytes[OT_OPERATIONAL_DATASET_MAX_LENGTH];
    size_t len = hex_to_bytes(OT_ACTIVE_DATASET_TLVS_HEX, tlv_bytes, sizeof(tlv_bytes));

    if (len == 0) {
        ESP_LOGE(TAG, "Invalid Active Dataset TLV hex string");
        return ESP_FAIL;
    }
    dataset.mLength = (uint8_t)len;
    memcpy(dataset.mTlvs, tlv_bytes, len);

    esp_openthread_lock_acquire(portMAX_DELAY);
    esp_err_t err = esp_openthread_auto_start(&dataset);
    esp_openthread_lock_release();
    ESP_RETURN_ON_ERROR(err, TAG, "Failed to apply fixed Active Dataset");
    ESP_LOGI(TAG, "Thread auto start applied (fixed dataset, %u TLV bytes)", (unsigned)len);
    return ESP_OK;
}

/* Border router init runs in its own task like the upstream example:
 * the OpenThread instance must be up before the backbone is attached. */
static void ot_br_init_task(void *ctx)
{
    esp_openthread_lock_acquire(portMAX_DELAY);
    esp_openthread_set_backbone_netif(s_backbone_netif);
    ESP_ERROR_CHECK(esp_openthread_border_router_init());
    esp_openthread_lock_release();
    ESP_LOGI(TAG, "Border router initialized (backbone = Wi-Fi STA)");
    vTaskDelete(NULL);
}

static esp_err_t br_backbone_start(void)
{
    return (xTaskCreate(ot_br_init_task, "ot_br_init", 6144, NULL, 4, NULL) == pdPASS)
           ? ESP_OK : ESP_FAIL;
}

/* Periodically sample Thread state and log on change, so the boot log shows
 * role/network/PAN/channel transitions (leader after attach, node joins, ...). */
static void thread_monitor_task(void *ctx)
{
    const char *last_role = "";
    int last_neighbors = -1;

    for (;;) {
        thread_snapshot_t snap;
        esp_openthread_lock_acquire(portMAX_DELAY);
        ot_snapshot(&snap);
        esp_openthread_lock_release();

        if (strcmp(snap.role, last_role) != 0 || snap.neighbors != last_neighbors) {
            ESP_LOGI(TAG, "Thread state: role=%s network=%s panid=0x%04x channel=%u neighbors=%d",
                     snap.role, snap.network, snap.panid, snap.channel, snap.neighbors);
            last_role = snap.role;
            last_neighbors = snap.neighbors;
        }
        vTaskDelay(pdMS_TO_TICKS(THREAD_MONITOR_PERIOD_MS));
    }
}

/* ---------------- HTTP server ---------------- */

static esp_err_t send_json(httpd_req_t *req, const char *buf, int len)
{
    esp_err_t err = httpd_resp_set_type(req, "application/json");
    if (err == ESP_OK) {
        err = httpd_resp_set_hdr(req, "Access-Control-Allow-Origin", "*");
    }
    if (err == ESP_OK) {
        err = httpd_resp_set_hdr(req, "Connection", "close");
    }
    if (err == ESP_OK) {
        err = httpd_resp_send(req, buf, len);
    }
    return err;
}

/* Served when Thread is not running (DIAG_NO_THREAD build): no OT locks touched. */
static const char thread_off_status_json[] =
    "{\"device\":\"s31-thread-br\",\"fw\":\"" FIRMWARE_VERSION
    "\",\"network\":\"n/a\",\"panid\":0,\"channel\":0,\"role\":\"off\",\"nodes\":0}";
static const char thread_off_devices_json[] =
    "{\"network\":\"n/a\",\"panid\":0,\"channel\":0,\"role\":\"off\",\"nodes\":[]}";

static esp_err_t status_handler(httpd_req_t *req)
{
    static char buf[256];
    thread_snapshot_t snap;
    int len;
    if (esp_openthread_get_instance() == NULL) {
        return send_json(req, thread_off_status_json, sizeof(thread_off_status_json) - 1);
    }

    esp_openthread_lock_acquire(portMAX_DELAY);
    ot_snapshot(&snap);
    esp_openthread_lock_release();

    len = snprintf(buf, sizeof(buf),
                   "{\"device\":\"s31-thread-br\",\"fw\":\"" FIRMWARE_VERSION
                   "\",\"network\":\"%s\",\"panid\":%u,\"channel\":%u,\"role\":\"%s\",\"nodes\":%d}",
                   snap.network, snap.panid, snap.channel, snap.role, 1 + snap.neighbors);
    return send_json(req, buf, len);
}

/* Append one node object; `first` omits the separator for the initial array element.
 * Returns new offset or -1 when out of space. */
static int append_neighbor_json(char *buf, size_t size, int pos, bool first, const char *name,
                                const char *role, uint16_t rloc16, const char *extaddr)
{
    int need = snprintf(&buf[pos], size - pos,
                        "%s{\"name\":\"%s\",\"role\":\"%s\",\"rloc16\":\"0x%04x\",\"extaddr\":\"%s\"}",
                        first ? "" : ",", name, role, rloc16, extaddr);
    if (need < 0 || (size_t)need >= size - pos) {
        return -1;
    }
    return pos + need;
}

static esp_err_t devices_handler(httpd_req_t *req)
{
    static const char overflow_json[] = "{\"error\":\"overflow\"}";
    static char buf[2048];
    thread_snapshot_t snap;
    otNeighborInfoIterator iter = OT_NEIGHBOR_INFO_ITERATOR_INIT;
    otNeighborInfo info;
    bool overflow = false;
    int pos = 0;
    if (esp_openthread_get_instance() == NULL) {
        return send_json(req, thread_off_devices_json, sizeof(thread_off_devices_json) - 1);
    }

    esp_openthread_lock_acquire(portMAX_DELAY);
    otInstance *ot = esp_openthread_get_instance();
    ot_snapshot(&snap);

    int need = snprintf(buf, sizeof(buf),
                        "{\"network\":\"%s\",\"panid\":%u,\"channel\":%u,\"role\":\"%s\",\"nodes\":[",
                        snap.network, snap.panid, snap.channel, snap.role);
    if (need < 0 || (size_t)need >= sizeof(buf)) {
        overflow = true;
    } else {
        pos = need;
        /* Self (this border router). */
        int end = append_neighbor_json(buf, sizeof(buf), pos, true, SELF_NODE_NAME, snap.role,
                                       (uint16_t)snap.self_rloc16, snap.self_extaddr);
        if (end < 0) {
            overflow = true;
        } else {
            pos = end;
            /* Live neighbor table: children and routers with a direct link to us.
             * Unknown/not-attached nodes are not listed. */
            for (int added = 0; added < HTTPD_MAX_NEIGHBORS; added++) {
                char extaddr[17];
                char name_buf[12];
                const char *name;

                if (otThreadGetNextNeighborInfo(ot, &iter, &info) != OT_ERROR_NONE) {
                    break;
                }
                fmt_extaddr(extaddr, info.mExtAddress.m8);
                name = c6_node_name(&info.mExtAddress);
                if (name == NULL) {
                    snprintf(name_buf, sizeof(name_buf), "node-%02x%02x",
                             info.mExtAddress.m8[6], info.mExtAddress.m8[7]);
                    name = name_buf;
                }
                end = append_neighbor_json(buf, sizeof(buf), pos, false, name,
                                           info.mIsChild ? "child" :
                                           info.mRloc16 == leader_rloc16(ot) ? "leader" : "router",
                                           info.mRloc16, extaddr);
                if (end < 0) {
                    overflow = true;
                    break;
                }
                pos = end;
            }
        }
    }
    esp_openthread_lock_release();

    if (overflow) {
        return send_json(req, overflow_json, sizeof(overflow_json) - 1);
    }
    buf[pos++] = ']';
    buf[pos++] = '}';
    return send_json(req, buf, pos);
}

static void http_server_start(void)
{
    httpd_config_t config = HTTPD_DEFAULT_CONFIG();
    httpd_handle_t server = NULL;
    httpd_uri_t status_uri = {
        .uri = "/status",
        .method = HTTP_GET,
        .handler = status_handler,
    };
    httpd_uri_t devices_uri = {
        .uri = "/devices",
        .method = HTTP_GET,
        .handler = devices_handler,
    };

    config.lru_purge_enable = true;
    ESP_ERROR_CHECK(httpd_start(&server, &config));
    ESP_ERROR_CHECK(httpd_register_uri_handler(server, &status_uri));
    ESP_ERROR_CHECK(httpd_register_uri_handler(server, &devices_uri));
    ESP_LOGI(TAG, "HTTP server started on port %d: GET /status GET /devices", config.server_port);
}

/* ---------------- OpenThread CLI console ---------------- */

#if CONFIG_OPENTHREAD_CLI
static void ot_console_start(void)
{
    esp_console_repl_config_t repl_config = ESP_CONSOLE_REPL_CONFIG_DEFAULT();
    repl_config.prompt = "s31-br>";
    repl_config.max_cmdline_length = 256;

    esp_console_dev_uart_config_t hw_config = ESP_CONSOLE_DEV_UART_CONFIG_DEFAULT();
    ESP_ERROR_CHECK(esp_console_new_repl_uart(&hw_config, &repl_config, &s_repl));
    ESP_ERROR_CHECK(esp_console_start_repl(s_repl));
}
#endif /* CONFIG_OPENTHREAD_CLI */

/* ---------------- app_main ---------------- */

void app_main(void)
{
    /* Used eventfds: netif, task queue, border router, native radio driver. */
    esp_vfs_eventfd_config_t eventfd_config = {
        .max_fds = 4,
    };

    ESP_ERROR_CHECK(esp_vfs_eventfd_register(&eventfd_config));
    ESP_ERROR_CHECK(nvs_flash_init());
    ESP_ERROR_CHECK(esp_netif_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
    ESP_ERROR_CHECK(mdns_init());
    ESP_ERROR_CHECK(mdns_hostname_set("esp-ot-br"));

#if CONFIG_OPENTHREAD_CLI
    ot_console_start();
#endif

    wifi_sta_start();
    xTaskCreate(discovery_task, "s31_discovery", 3072, NULL, 4, NULL);

#if !DIAG_NO_THREAD
    static esp_openthread_config_t config = {
        .netif_config = ESP_NETIF_DEFAULT_OPENTHREAD(),
        .platform_config = {
            .radio_config = ESP_OPENTHREAD_DEFAULT_RADIO_CONFIG(),
            .host_config = ESP_OPENTHREAD_DEFAULT_HOST_CONFIG(),
            .port_config = ESP_OPENTHREAD_DEFAULT_PORT_CONFIG(),
        },
    };

    ESP_ERROR_CHECK(esp_openthread_start(&config));

    /* No-op unless CONFIG_LAB_OT_TAP is enabled (see sniff/README.md). */
    ESP_ERROR_CHECK(lab_ot_tap_start());

    ESP_ERROR_CHECK(thread_auto_start());

    /* Attach the Wi-Fi STA as the border router backbone. */
    ESP_ERROR_CHECK(br_backbone_start());

    /* Coex was enabled once in wifi_sta_start() before esp_wifi_start(). */
#endif

    http_server_start();

#if !DIAG_NO_THREAD
    xTaskCreate(thread_monitor_task, "ot_monitor", 4096, NULL, 3, NULL);
#endif

    ESP_LOGI(TAG, "S31 Thread Border Router started (fw " FIRMWARE_VERSION ")");
}
