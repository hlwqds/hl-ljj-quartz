/*
 * Thread lab: 802.15.4 frame tap.
 *
 * Exports every frame the OpenThread MAC layer sends or receives, as on air
 * (before security processing), so a node of the network doubles as the capture
 * point. Output goes to the console UART, one line per frame:
 *
 *   OT-TAP <T|R> <time_us> <len> <rssi|-> <hex bytes of the PSDU, no FCS>
 *
 * Compiled in only with CONFIG_LAB_OT_TAP.
 */
#pragma once

#include <stdint.h>

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Start the tap. Call after esp_openthread_start(). With the tap compiled out this
 * is a no-op that reports ESP_OK, so callers can use ESP_ERROR_CHECK either way.
 */
esp_err_t lab_ot_tap_start(void);

#ifdef __cplusplus
}
#endif
