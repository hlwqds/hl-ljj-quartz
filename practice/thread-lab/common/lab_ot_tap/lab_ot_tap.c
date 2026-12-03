/*
 * Thread lab: 802.15.4 frame tap.
 *
 * Exports every frame the OpenThread MAC layer sends or receives, as on air
 * (before security processing), so a node of the network doubles as the capture
 * point. Output goes to the console UART, one line per event:
 *
 *   OT-TAP <T|R> <time_us> <len> <rssi|-> <hex bytes of the PSDU, no FCS>
 *   OT-TAP D <time_us> <OK|NOACK|CCA|ABORT|ERR> <seq> <frame counter>
 *
 * A T line is written when the radio starts a transmission, a D line when the
 * driver reports how that attempt ended: OK (acknowledged, or no ACK requested),
 * NOACK (on air but not acknowledged; the MAC then retries or gives up), CCA
 * (channel busy, nothing went on air), ABORT. One frame therefore shows one T
 * line per attempt, each followed by its D line; tools/ot_tap.py turns them into
 * a per-frame retry histogram.
 *
 * Compiled in only with CONFIG_LAB_OT_TAP.
 */
#include "lab_ot_tap.h"

#include "sdkconfig.h"

#if CONFIG_LAB_OT_TAP

#include <inttypes.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>

#include "esp_log.h"
#include "esp_openthread.h"
#include "esp_openthread_lock.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "openthread/link.h"
#include "openthread/platform/radio.h"

#define TAP_TAG "ot-tap"

/* Events waiting for the UART. A full-size frame is ~270 characters, i.e. 23 ms at
 * 115200 baud, so the queue covers well over a second of continuous traffic. */
#define TAP_QUEUE_LEN 64
#define TAP_POLL_MS 10
#define TAP_TASK_STACK 4096
#define TAP_TASK_PRIO 1

#define TAP_KIND_TX 'T'
#define TAP_KIND_RX 'R'
#define TAP_KIND_DONE 'D'

enum {
    TAP_RESULT_OK = 0,
    TAP_RESULT_NOACK,
    TAP_RESULT_CCA,
    TAP_RESULT_ABORT,
    TAP_RESULT_ERROR,
};

static const char *const s_result_name[] = {"OK", "NOACK", "CCA", "ABORT", "ERR"};

typedef struct {
    int64_t time_us;
    uint16_t len;
    uint8_t kind;
    uint8_t result;
    uint8_t seq;
    uint32_t counter;
    int8_t rssi;
    uint8_t psdu[OT_RADIO_FRAME_MAX_SIZE];
} tap_record_t;

static tap_record_t s_queue[TAP_QUEUE_LEN];
static volatile int s_head;
static volatile int s_tail;
static uint32_t s_dropped;
static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;

/* Runs in the 802.15.4 interrupt or the OpenThread task: copy and return. */
static void tap_enqueue(const tap_record_t *rec)
{
    bool in_isr = xPortInIsrContext();
    bool stored = false;
    int next;

    if (in_isr) {
        portENTER_CRITICAL_ISR(&s_lock);
    } else {
        portENTER_CRITICAL(&s_lock);
    }
    next = (s_head + 1) % TAP_QUEUE_LEN;
    if (next != s_tail) {
        s_queue[s_head] = *rec;
        s_head = next;
        stored = true;
    }
    if (in_isr) {
        portEXIT_CRITICAL_ISR(&s_lock);
    } else {
        portEXIT_CRITICAL(&s_lock);
    }
    if (!stored) {
        s_dropped++;
    }
}

static void tap_pcap_cb(const otRadioFrame *aFrame, bool aIsTx, void *aContext)
{
    tap_record_t rec;
    uint16_t len = aFrame->mLength;

    (void)aContext;
    memset(&rec, 0, sizeof(rec));
    if (len > OT_RADIO_FRAME_MAX_SIZE) {
        len = OT_RADIO_FRAME_MAX_SIZE;
    }
    rec.time_us = esp_timer_get_time();
    rec.len = len;
    rec.kind = aIsTx ? TAP_KIND_TX : TAP_KIND_RX;
    rec.rssi = aIsTx ? 0 : aFrame->mInfo.mRxInfo.mRssi;
    memcpy(rec.psdu, aFrame->mPsdu, len);
    tap_enqueue(&rec);
}

/* MAC frame counter of a secured frame; 0 when the frame is not secured. */
static uint32_t tap_frame_counter(const uint8_t *psdu, uint16_t len)
{
    const uint8_t addr_len[4] = {0, 0, 2, 8};
    uint16_t fcf = psdu[0] | (psdu[1] << 8);
    uint8_t dst_mode = (fcf >> 10) & 3;
    uint8_t src_mode = (fcf >> 14) & 3;
    uint16_t pos = 3 + 2 + addr_len[dst_mode] + addr_len[src_mode];

    if (!(fcf & 0x0008) || pos + 5 > len) {
        return 0;
    }
    return psdu[pos + 1] | (psdu[pos + 2] << 8) | (psdu[pos + 3] << 16) | ((uint32_t)psdu[pos + 4] << 24);
}

/* Linked in front of otPlatRadioTxDone() with -Wl,--wrap, so every finished
 * transmission attempt is logged before OpenThread decides whether to retry. */
void __real_otPlatRadioTxDone(otInstance *aInstance, otRadioFrame *aFrame, otRadioFrame *aAckFrame, otError aError);

void __wrap_otPlatRadioTxDone(otInstance *aInstance, otRadioFrame *aFrame, otRadioFrame *aAckFrame, otError aError)
{
    tap_record_t rec;

    memset(&rec, 0, sizeof(rec));
    rec.time_us = esp_timer_get_time();
    rec.kind = TAP_KIND_DONE;
    switch (aError) {
    case OT_ERROR_NONE:
        rec.result = TAP_RESULT_OK;
        break;
    case OT_ERROR_NO_ACK:
        rec.result = TAP_RESULT_NOACK;
        break;
    case OT_ERROR_CHANNEL_ACCESS_FAILURE:
        rec.result = TAP_RESULT_CCA;
        break;
    case OT_ERROR_ABORT:
        rec.result = TAP_RESULT_ABORT;
        break;
    default:
        rec.result = TAP_RESULT_ERROR;
        break;
    }
    if (aFrame != NULL && aFrame->mLength >= 3) {
        rec.seq = aFrame->mPsdu[2];
        rec.counter = tap_frame_counter(aFrame->mPsdu, aFrame->mLength);
    }
    tap_enqueue(&rec);

    __real_otPlatRadioTxDone(aInstance, aFrame, aAckFrame, aError);
}

static void tap_task(void *arg)
{
    static char line[40 + 2 * OT_RADIO_FRAME_MAX_SIZE];
    uint32_t reported_drops = 0;

    for (;;) {
        int tail = s_tail;

        if (s_dropped != reported_drops) {
            reported_drops = s_dropped;
            printf("OT-TAP DROP %" PRIu32 "\n", reported_drops);
        }
        if (tail == s_head) {
            vTaskDelay(pdMS_TO_TICKS(TAP_POLL_MS));
            continue;
        }
        {
            const tap_record_t *rec = &s_queue[tail];
            int n = 0;

            if (rec->kind == TAP_KIND_DONE) {
                n = snprintf(line, sizeof(line), "OT-TAP D %" PRId64 " %s %02x %08" PRIx32, rec->time_us,
                             s_result_name[rec->result], rec->seq, rec->counter);
            } else {
                n = snprintf(line, sizeof(line), "OT-TAP %c %" PRId64 " %u ", rec->kind, rec->time_us,
                             (unsigned)rec->len);
                if (rec->kind == TAP_KIND_TX) {
                    n += snprintf(&line[n], sizeof(line) - n, "- ");
                } else {
                    n += snprintf(&line[n], sizeof(line) - n, "%d ", rec->rssi);
                }
                for (uint16_t i = 0; i < rec->len && n < (int)sizeof(line); i++) {
                    n += snprintf(&line[n], sizeof(line) - n, "%02x", rec->psdu[i]);
                }
            }
            /* One stdio call per line: it holds the stdout lock, so log lines cannot
             * split an OT-TAP line. */
            if (n > (int)sizeof(line) - 3) {
                n = (int)sizeof(line) - 3;
            }
            /* The console adds CR in front of every LF (CONFIG_NEWLIB_STDOUT_ADDCR). */
            line[n++] = '\n';
            line[n] = '\0';
            fputs(line, stdout);
            fflush(stdout);
        }
        s_tail = (tail + 1) % TAP_QUEUE_LEN;
    }
}

esp_err_t lab_ot_tap_start(void)
{
    otInstance *ot = esp_openthread_get_instance();

    if (ot == NULL) {
        return ESP_ERR_INVALID_STATE;
    }
    esp_openthread_lock_acquire(portMAX_DELAY);
    otLinkSetPcapCallback(ot, tap_pcap_cb, NULL);
    esp_openthread_lock_release();

    if (xTaskCreate(tap_task, "ot-tap", TAP_TASK_STACK, NULL, TAP_TASK_PRIO, NULL) != pdPASS) {
        return ESP_ERR_NO_MEM;
    }
    ESP_LOGI(TAP_TAG, "802.15.4 frame tap enabled (queue %d, tx results on)", TAP_QUEUE_LEN);
    return ESP_OK;
}

#else /* !CONFIG_LAB_OT_TAP */

esp_err_t lab_ot_tap_start(void)
{
    return ESP_OK;
}

#endif /* CONFIG_LAB_OT_TAP */
