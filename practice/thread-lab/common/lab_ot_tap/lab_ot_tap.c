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

/* Frames waiting for the UART. A full-size frame is ~270 characters, i.e. 23 ms at
 * 115200 baud, so the queue covers well over a second of continuous traffic. */
#define TAP_QUEUE_LEN 64
#define TAP_POLL_MS 10
#define TAP_TASK_STACK 4096
#define TAP_TASK_PRIO 1

typedef struct {
    int64_t time_us;
    uint16_t len;
    bool is_tx;
    int8_t rssi;
    uint8_t psdu[OT_RADIO_FRAME_MAX_SIZE];
} tap_record_t;

static tap_record_t s_queue[TAP_QUEUE_LEN];
static volatile int s_head;
static volatile int s_tail;
static uint32_t s_dropped;
static portMUX_TYPE s_lock = portMUX_INITIALIZER_UNLOCKED;

/* Runs in the 802.15.4 receive ISR or the OpenThread task: copy and return. */
static void tap_pcap_cb(const otRadioFrame *aFrame, bool aIsTx, void *aContext)
{
    bool in_isr = xPortInIsrContext();
    bool stored = false;
    uint16_t len = aFrame->mLength;
    int next;

    if (len > OT_RADIO_FRAME_MAX_SIZE) {
        len = OT_RADIO_FRAME_MAX_SIZE;
    }
    if (in_isr) {
        portENTER_CRITICAL_ISR(&s_lock);
    } else {
        portENTER_CRITICAL(&s_lock);
    }
    next = (s_head + 1) % TAP_QUEUE_LEN;
    if (next != s_tail) {
        tap_record_t *rec = &s_queue[s_head];

        rec->time_us = esp_timer_get_time();
        rec->len = len;
        rec->is_tx = aIsTx;
        rec->rssi = aIsTx ? 0 : aFrame->mInfo.mRxInfo.mRssi;
        memcpy(rec->psdu, aFrame->mPsdu, len);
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
            int n = snprintf(line, sizeof(line), "OT-TAP %c %" PRId64 " %u ", rec->is_tx ? 'T' : 'R',
                             rec->time_us, (unsigned)rec->len);

            if (rec->is_tx) {
                n += snprintf(&line[n], sizeof(line) - n, "- ");
            } else {
                n += snprintf(&line[n], sizeof(line) - n, "%d ", rec->rssi);
            }
            for (uint16_t i = 0; i < rec->len && n < (int)sizeof(line); i++) {
                n += snprintf(&line[n], sizeof(line) - n, "%02x", rec->psdu[i]);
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
    ESP_LOGI(TAP_TAG, "802.15.4 frame tap enabled (queue %d)", TAP_QUEUE_LEN);
    return ESP_OK;
}

#else /* !CONFIG_LAB_OT_TAP */

esp_err_t lab_ot_tap_start(void)
{
    return ESP_OK;
}

#endif /* CONFIG_LAB_OT_TAP */
