/*
 * Thread lab: one big UDP datagram end to end (see lab_ot_traffic.h).
 */
#include "lab_ot_traffic.h"

#include <inttypes.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "esp_console.h"
#include "esp_crc.h"
#include "esp_log.h"
#include "esp_openthread.h"
#include "esp_openthread_lock.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#include "freertos/task.h"
#include "openthread/ip6.h"
#include "openthread/thread.h"
#include "openthread/udp.h"

#define TAG "lab-ot"

/* Not a Thread Management Framework port (61631) nor the lab's discovery port (49199). */
#define LAB_PORT 11777
#define LAB_DEFAULT_BYTES 32768
#define LAB_MAX_BYTES 32768
#define LAB_DEFAULT_TIMEOUT_MS 15000
#define LAB_DEFAULT_GAP_MS 16000
#define LAB_CHUNK 1024

#define LAB_MAGIC_REQUEST 0x3230544cUL /* "LT02" */
#define LAB_MAGIC_ACK 0x3230414cUL     /* "LA02" */
#define LAB_ACK_CRC_OK 0x0001

typedef struct __attribute__((packed)) {
    uint32_t magic;
    uint16_t id;
    uint16_t flags;
    uint32_t data_len;
    uint32_t data_crc;
} lab_hdr_t;

static otUdpSocket s_socket;
static SemaphoreHandle_t s_ack_sem;
static lab_hdr_t s_ack; /* written by the OpenThread task before s_ack_sem is given */
static uint16_t s_last_id;
static uint32_t s_rx_ok;
static uint32_t s_rx_bad;

/* Runs in the OpenThread task. The message belongs to the stack: otUdpReceive does not
 * transfer ownership, and freeing it here would corrupt the buffer pool. */
static void lab_receive(void *context, otMessage *message, const otMessageInfo *info)
{
    static uint8_t buf[LAB_CHUNK];
    otInstance *inst = esp_openthread_get_instance();
    lab_hdr_t hdr;
    uint16_t len = otMessageGetLength(message);

    (void)context;

    if (otMessageRead(message, 0, &hdr, sizeof(hdr)) != sizeof(hdr)) {
        return;
    }

    if (hdr.magic == LAB_MAGIC_ACK) {
        s_ack = hdr;
        xSemaphoreGive(s_ack_sem);
        return;
    }

    if (hdr.magic != LAB_MAGIC_REQUEST || hdr.data_len > LAB_MAX_BYTES) {
        return;
    }

    {
        uint32_t crc = 0;
        uint32_t off = sizeof(hdr);
        otMessage *ack;

        while (off < len) {
            uint16_t n = otMessageRead(message, off, buf, sizeof(buf));
            if (n == 0) {
                break;
            }
            crc = esp_crc32_le(crc, buf, n);
            off += n;
        }

        bool ok = (len == sizeof(hdr) + hdr.data_len) && (crc == hdr.data_crc);
        char peer[OT_IP6_ADDRESS_STRING_SIZE];

        otIp6AddressToString(&info->mPeerAddr, peer, sizeof(peer));
        ESP_LOGI(TAG, "recv id=%u from=%s bytes=%u crc=%08" PRIx32 " crc_ok=%d", hdr.id, peer,
                 (unsigned)hdr.data_len, crc, ok);

        if (ok) {
            s_rx_ok++;
        } else {
            s_rx_bad++;
        }

        ack = otUdpNewMessage(inst, NULL);
        if (ack != NULL) {
            lab_hdr_t reply = {
                .magic = LAB_MAGIC_ACK,
                .id = hdr.id,
                .flags = ok ? LAB_ACK_CRC_OK : 0,
                .data_len = hdr.data_len,
                .data_crc = crc,
            };
            otMessageInfo reply_info;
            otError err;

            memset(&reply_info, 0, sizeof(reply_info));
            reply_info.mPeerAddr = info->mPeerAddr;
            reply_info.mPeerPort = info->mPeerPort;

            err = otMessageAppend(ack, &reply, sizeof(reply));
            if (err == OT_ERROR_NONE) {
                err = otUdpSend(inst, &s_socket, ack, &reply_info);
            }
            if (err != OT_ERROR_NONE) {
                ESP_LOGE(TAG, "ack id=%u: udp send %s", hdr.id, otThreadErrorToString(err));
                otMessageFree(ack);
            }
            /* On success OpenThread owns the message from here on. */
        }
    }

}

/* Call with the OpenThread lock held. `*step` names the call that failed. */
static otError lab_send(otInstance *inst, const otIp6Address *dst, uint16_t id, uint32_t nbytes,
                        uint32_t *crc_out, const char **step)
{
    static uint8_t buf[LAB_CHUNK];
    otMessage *msg;
    otError err = OT_ERROR_NONE;
    lab_hdr_t hdr = {
        .magic = LAB_MAGIC_REQUEST,
        .id = id,
        .flags = 0,
        .data_len = nbytes,
        .data_crc = 0,
    };
    otMessageInfo info;
    uint32_t crc = 0;
    uint32_t off = 0;

    *step = "otUdpNewMessage";
    msg = otUdpNewMessage(inst, NULL);
    if (msg == NULL) {
        return OT_ERROR_NO_BUFS;
    }

    *step = "otMessageAppend";
    err = otMessageAppend(msg, &hdr, sizeof(hdr));
    while (err == OT_ERROR_NONE && off < nbytes) {
        uint32_t n = (nbytes - off > sizeof(buf)) ? sizeof(buf) : nbytes - off;

        /* The content depends on offset and id, so a stale or reordered datagram fails the CRC. */
        for (uint32_t i = 0; i < n; i++) {
            buf[i] = (uint8_t)(off + i + id);
        }
        crc = esp_crc32_le(crc, buf, n);
        err = otMessageAppend(msg, buf, (uint16_t)n);
        off += n;
    }

    if (err == OT_ERROR_NONE) {
        hdr.data_crc = crc;
        *step = "otMessageWrite";
        /* Returns the number of bytes written, not an otError. */
        if (otMessageWrite(msg, 0, &hdr, sizeof(hdr)) != (int)sizeof(hdr)) {
            err = OT_ERROR_FAILED;
        }
    }
    if (err == OT_ERROR_NONE) {
        memset(&info, 0, sizeof(info));
        info.mPeerAddr = *dst;
        info.mPeerPort = LAB_PORT;
        *step = "otUdpSend";
        err = otUdpSend(inst, &s_socket, msg, &info);
        if (err == OT_ERROR_NONE) {
            *crc_out = crc;
            return OT_ERROR_NONE; /* OpenThread owns the message from here on */
        }
    }
    otMessageFree(msg);
    return err;
}

/* "fd75:...:ff:fe00:1234" or "rloc:0x1234" (mesh-local prefix + that RLOC16). */
static bool lab_parse_dst(otInstance *inst, const char *text, otIp6Address *dst)
{
    if (strncmp(text, "rloc:", 5) != 0) {
        return otIp6AddressFromString(text, dst) == OT_ERROR_NONE;
    }

    char *end = NULL;
    unsigned long rloc = strtoul(text + 5, &end, 16);
    const otMeshLocalPrefix *prefix;

    if (end == text + 5 || *end != '\0' || rloc > 0xffff) {
        return false;
    }
    esp_openthread_lock_acquire(portMAX_DELAY);
    prefix = otThreadGetMeshLocalPrefix(inst);
    esp_openthread_lock_release();

    memset(dst, 0, sizeof(*dst));
    memcpy(dst->mFields.m8, prefix->m8, sizeof(prefix->m8));
    dst->mFields.m8[11] = 0xff;
    dst->mFields.m8[12] = 0xfe;
    dst->mFields.m8[14] = (uint8_t)(rloc >> 8);
    dst->mFields.m8[15] = (uint8_t)rloc;
    return true;
}

static int cmd_lab(int argc, char **argv)
{
    otInstance *inst = esp_openthread_get_instance();
    otIp6Address dst;
    long nbytes = LAB_DEFAULT_BYTES;
    long trials = 1;
    long timeout_ms = LAB_DEFAULT_TIMEOUT_MS;
    long gap_ms = LAB_DEFAULT_GAP_MS;

    if (argc == 2 && strcmp(argv[1], "stats") == 0) {
        ESP_LOGI(TAG, "stats rx_ok=%" PRIu32 " rx_bad=%" PRIu32, s_rx_ok, s_rx_bad);
        return 0;
    }
    if (argc < 3 || argc > 7 || strcmp(argv[1], "send") != 0) {
        printf("lab send <ipv6|rloc:0xNNNN> [bytes=%d] [trials=1] [timeout_ms=%d] [gap_ms=%d]\n"
               "lab stats\n",
               LAB_DEFAULT_BYTES, LAB_DEFAULT_TIMEOUT_MS, LAB_DEFAULT_GAP_MS);
        return 1;
    }
    if (argc >= 4) {
        nbytes = strtol(argv[3], NULL, 0);
    }
    if (argc >= 5) {
        trials = strtol(argv[4], NULL, 0);
    }
    if (argc >= 6) {
        timeout_ms = strtol(argv[5], NULL, 0);
    }
    if (argc >= 7) {
        gap_ms = strtol(argv[6], NULL, 0);
    }
    if (nbytes < 0 || nbytes > LAB_MAX_BYTES || trials < 1 || timeout_ms < 1) {
        printf("lab: bytes must be 0..%d, trials and timeout_ms at least 1\n", LAB_MAX_BYTES);
        return 1;
    }
    if (!lab_parse_dst(inst, argv[2], &dst)) {
        printf("lab: bad destination %s\n", argv[2]);
        return 1;
    }

    for (long trial = 0; trial < trials; trial++) {
        char peer[OT_IP6_ADDRESS_STRING_SIZE];
        char result[48];
        uint16_t id = (uint16_t)(s_last_id + 1);
        uint32_t crc = 0;
        const char *step = "";
        int64_t started_us;
        int64_t waited_us = 0;
        otError err;

        otIp6AddressToString(&dst, peer, sizeof(peer));

        started_us = esp_timer_get_time();
        esp_openthread_lock_acquire(portMAX_DELAY);
        err = lab_send(inst, &dst, id, (uint32_t)nbytes, &crc, &step);
        esp_openthread_lock_release();

        if (err != OT_ERROR_NONE) {
            snprintf(result, sizeof(result), "%s %s", step, otThreadErrorToString(err));
        } else {
            bool acked = false;

            /* A late ACK from an earlier trial must not pass for this one. */
            while (!acked &&
                   xSemaphoreTake(s_ack_sem, pdMS_TO_TICKS((uint32_t)timeout_ms)) == pdTRUE) {
                acked = (s_ack.id == id);
            }
            waited_us = esp_timer_get_time() - started_us;
            snprintf(result, sizeof(result), "%s",
                     !acked ? "TIMEOUT" : ((s_ack.flags & LAB_ACK_CRC_OK) ? "OK" : "CRC_MISMATCH"));
        }

        s_last_id = id;
        ESP_LOGI(TAG,
                 "send id=%u dst=%s bytes=%ld crc=%08" PRIx32 " result=%s waited_ms=%" PRId32,
                 id, peer, nbytes, crc, result, (int32_t)(waited_us / 1000));

        if (trial + 1 < trials && gap_ms > 0) {
            vTaskDelay(pdMS_TO_TICKS((uint32_t)gap_ms));
        }
    }
    return 0;
}

esp_err_t lab_ot_traffic_start(void)
{
    const esp_console_cmd_t cmd = {
        .command = "lab",
        .help = "Send one big UDP datagram over Thread and wait for the receiver's CRC check: "
                "lab send <ipv6|rloc:0xNNNN> [bytes] [trials] [timeout_ms] [gap_ms]; lab stats",
        .hint = NULL,
        .func = cmd_lab,
    };
    otInstance *inst = esp_openthread_get_instance();
    otError err;

    if (inst == NULL) {
        return ESP_ERR_INVALID_STATE;
    }
    s_ack_sem = xSemaphoreCreateBinary();
    if (s_ack_sem == NULL) {
        return ESP_ERR_NO_MEM;
    }

    esp_openthread_lock_acquire(portMAX_DELAY);
    err = otUdpOpen(inst, &s_socket, lab_receive, NULL);
    if (err == OT_ERROR_NONE) {
        otSockAddr local;

        memset(&local, 0, sizeof(local));
        local.mPort = LAB_PORT;
        err = otUdpBind(inst, &s_socket, &local, OT_NETIF_THREAD_INTERNAL);
    }
    esp_openthread_lock_release();

    if (err != OT_ERROR_NONE) {
        ESP_LOGE(TAG, "UDP port %u: %s", LAB_PORT, otThreadErrorToString(err));
        return ESP_FAIL;
    }
    return esp_console_cmd_register(&cmd);
}
