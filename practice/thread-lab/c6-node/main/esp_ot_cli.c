/*
 * SPDX-FileCopyrightText: 2021-2026 Espressif Systems (Shanghai) CO LTD
 *
 * SPDX-License-Identifier: CC0-1.0
 *
 * OpenThread Command Line Example
 *
 * This example code is in the Public Domain (or CC0 licensed, at your option.)
 *
 * Unless required by applicable law or agreed to in writing, this
 * software is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR
 * CONDITIONS OF ANY KIND, either express or implied.
*/

#include <stdio.h>
#include <unistd.h>
#include <string.h>
#include <inttypes.h>

#include "sdkconfig.h"
#include "esp_err.h"
#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_netif_types.h"
#include "esp_openthread.h"
#include "esp_openthread_lock.h"
#include "esp_openthread_netif_glue.h"
#include "esp_openthread_types.h"
#include "esp_ot_config.h"
#include "esp_vfs_eventfd.h"
#include "lab_ot_tap.h"
#include "nvs_flash.h"
#include "ot_examples_common.h"

/* OpenThread APIs for the automatic fixed-dataset join and state logging. */
#include "openthread/dataset.h"
#include "openthread/error.h"
#include "openthread/ip6.h"
#include "openthread/link.h"
#include "openthread/thread.h"
#include "openthread/platform/radio.h"

#if CONFIG_OPENTHREAD_STATE_INDICATOR_ENABLE
#include "ot_led_strip.h"
#endif

#if CONFIG_OPENTHREAD_CLI_ESP_EXTENSION
#include "esp_ot_cli_extension.h"
#endif // CONFIG_OPENTHREAD_CLI_ESP_EXTENSION

#if CONFIG_ESP_COEX_EXTERNAL_COEXIST_ENABLE
#include "ext_coex_cmd.h"
#endif

#define TAG "C6-NODE"

/*
 * Fixed Thread Active Dataset TLVs (PROTOCOL.md / thread-lab, identical to the
 * ESP-IDF ot_cli README example): Channel 24, PAN ID 0x5832, Network Name
 * "OpenThread-5832", Ext PAN ID fe7bb701f5f1125d.
 * Same dataset must be used by the S31 border router.
 */
static const uint8_t s_active_dataset_tlvs[] = {
    0x0e, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, /* Active Timestamp */
    0x00, 0x03, 0x00, 0x00, 0x18,                               /* Channel: page 0, channel 24 */
    0x35, 0x06, 0x00, 0x04, 0x00, 0x1f, 0xff, 0xe0,             /* Channel Mask */
    0x02, 0x08, 0xfe, 0x7b, 0xb7, 0x01, 0xf5, 0xf1, 0x12, 0x5d, /* Extended PAN ID */
    0x07, 0x08, 0xfd, 0x75, 0xcb, 0xde, 0x7c, 0x66, 0x47, 0xbd, /* Mesh Local Prefix */
    0x05, 0x10, 0xb3, 0x91, 0x47, 0x92, 0xd4, 0x4f, 0x45, 0xb6, /* Network Master Key */
    0xc7, 0xd7, 0x6e, 0xb9, 0x30, 0x6e, 0xec, 0x94,
    0x03, 0x0f, 0x4f, 0x70, 0x65, 0x6e, 0x54, 0x68, 0x72, 0x65, /* Network Name "OpenThread-5832" */
    0x61, 0x64, 0x2d, 0x35, 0x38, 0x33, 0x32,
    0x01, 0x02, 0x58, 0x32,                                     /* PAN ID 0x5832 */
    0x04, 0x10, 0xe3, 0x5c, 0x58, 0x1a, 0xf5, 0x02, 0x9b, 0x05, /* PSKc */
    0x4f, 0xc9, 0x04, 0xa2, 0x4c, 0x2b, 0x27, 0x70,
    0x0c, 0x04, 0x02, 0xa0, 0xff, 0xf8,                         /* Security Policy */
};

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

static void log_thread_state(otInstance *instance)
{
    char addr_str[OT_IP6_ADDRESS_STRING_SIZE];
    const otExtAddress *extaddr = otLinkGetExtendedAddress(instance);
    const otExtendedPanId *extpanid = otThreadGetExtendedPanId(instance);
    const otNetifAddress *addr = otIp6GetUnicastAddresses(instance);

    /* Log the actual network identity: proves which dataset the node joined
     * (PROTOCOL.md's sample JSON channel 15 / panid 12286 is illustrative only). */
    ESP_LOGI(TAG, "network channel=%u panid=0x%04x extpanid=%02x%02x%02x%02x%02x%02x%02x%02x",
             otLinkGetChannel(instance), otLinkGetPanId(instance),
             extpanid->m8[0], extpanid->m8[1], extpanid->m8[2], extpanid->m8[3],
             extpanid->m8[4], extpanid->m8[5], extpanid->m8[6], extpanid->m8[7]);

    ESP_LOGI(TAG, "state=%s rloc16=0x%04x partition_id=%" PRIu32 " extaddr=%02x%02x%02x%02x%02x%02x%02x%02x",
             role_to_str(otThreadGetDeviceRole(instance)),
             otThreadGetRloc16(instance),
             otThreadGetPartitionId(instance),
             extaddr->m8[0], extaddr->m8[1], extaddr->m8[2], extaddr->m8[3],
             extaddr->m8[4], extaddr->m8[5], extaddr->m8[6], extaddr->m8[7]);

    while (addr != NULL) {
        otIp6AddressToString(&addr->mAddress, addr_str, sizeof(addr_str));
        ESP_LOGI(TAG, "addr %s", addr_str);
        addr = addr->mNext;
    }
}

/* Runs in the OpenThread task context: the OT lock is already held here. */
static void ot_state_changed_cb(otChangedFlags flags, void *context)
{
    if (flags & (OT_CHANGED_THREAD_ROLE | OT_CHANGED_IP6_ADDRESS_ADDED | OT_CHANGED_IP6_ADDRESS_REMOVED)) {
        log_thread_state(esp_openthread_get_instance());
    }
}

/*
 * Join the fixed Thread network without any manual CLI input:
 * otDatasetSetActiveTlvs() + otIp6SetEnabled(true) + otThreadSetEnabled(true).
 * The OpenThread CLI stays available for `state` / `ipaddr` / `neighbor table`.
 */
static void c6_thread_auto_start(void)
{
    otInstance *instance = esp_openthread_get_instance();
    otOperationalDatasetTlvs dataset;
    otError err;
    otExtAddress extaddr;

    memset(&dataset, 0, sizeof(dataset));
    dataset.mLength = sizeof(s_active_dataset_tlvs);
    memcpy(dataset.mTlvs, s_active_dataset_tlvs, sizeof(s_active_dataset_tlvs));

    esp_openthread_lock_acquire(portMAX_DELAY);
    /* Use the factory 802.15.4 EUI-64 as extended address instead of OpenThread's
     * random default, so the border router can map this node to a stable name
     * (s31-br/main/esp_ot_br.c k_c6_eui64_*). Only allowed while Thread is disabled;
     * a failure here only costs the name, the node still joins. */
    otPlatRadioGetIeeeEui64(instance, extaddr.m8);
    ESP_LOGI(TAG, "extaddr <- factory EUI-64: %s",
             otThreadErrorToString(otLinkSetExtendedAddress(instance, &extaddr)));
    err = otSetStateChangedCallback(instance, ot_state_changed_cb, NULL);
    ESP_LOGI(TAG, "otSetStateChangedCallback: %s", otThreadErrorToString(err));
    err = otDatasetSetActiveTlvs(instance, &dataset);
    ESP_LOGI(TAG, "otDatasetSetActiveTlvs (%u bytes): %s", sizeof(s_active_dataset_tlvs),
             otThreadErrorToString(err));
    if (err == OT_ERROR_NONE) {
        err = otIp6SetEnabled(instance, true);
        ESP_LOGI(TAG, "otIp6SetEnabled(true): %s", otThreadErrorToString(err));
    }
    if (err == OT_ERROR_NONE) {
        err = otThreadSetEnabled(instance, true);
        ESP_LOGI(TAG, "otThreadSetEnabled(true): %s", otThreadErrorToString(err));
    }
    esp_openthread_lock_release();

    if (err != OT_ERROR_NONE) {
        ESP_LOGE(TAG, "Auto-join failed (%s); CLI remains available for manual dataset/thread commands.",
                 otThreadErrorToString(err));
    }
}

void app_main(void)
{
    // Used eventfds:
    // * netif
    // * ot task queue
    // * radio driver
    esp_vfs_eventfd_config_t eventfd_config = {
        .max_fds = 3,
    };

    ESP_ERROR_CHECK(nvs_flash_init());
    ESP_ERROR_CHECK(esp_event_loop_create_default());
#if CONFIG_OPENTHREAD_PLATFORM_NETIF
    ESP_ERROR_CHECK(esp_netif_init());
#endif
    ESP_ERROR_CHECK(esp_vfs_eventfd_register(&eventfd_config));

#if CONFIG_OPENTHREAD_CLI
    ot_console_start();
    ot_register_external_commands();
#if CONFIG_ESP_COEX_EXTERNAL_COEXIST_ENABLE
    register_cmd_extcoex();
#endif
#endif

    static esp_openthread_config_t config = {
#if CONFIG_OPENTHREAD_PLATFORM_NETIF
        .netif_config = ESP_NETIF_DEFAULT_OPENTHREAD(),
#endif
        .platform_config = {
            .radio_config = ESP_OPENTHREAD_DEFAULT_RADIO_CONFIG(),
            .host_config = ESP_OPENTHREAD_DEFAULT_HOST_CONFIG(),
            .port_config = ESP_OPENTHREAD_DEFAULT_PORT_CONFIG(),
        },
    };

    ESP_ERROR_CHECK(esp_openthread_start(&config));
    /* No-op unless CONFIG_LAB_OT_TAP is enabled (see sniff/README.md). */
    ESP_ERROR_CHECK(lab_ot_tap_start());
#if CONFIG_OPENTHREAD_CLI_ESP_EXTENSION
    esp_cli_custom_command_init();
#endif
#if CONFIG_OPENTHREAD_STATE_INDICATOR_ENABLE
    ESP_ERROR_CHECK(esp_openthread_state_indicator_init(esp_openthread_get_instance()));
#endif

    /* Join the fixed Thread network from PROTOCOL.md automatically on boot. */
    c6_thread_auto_start();
}
