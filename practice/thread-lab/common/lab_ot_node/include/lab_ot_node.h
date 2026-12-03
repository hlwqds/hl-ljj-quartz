/*
 * Thread lab: a node of the fixed lab network, for any 802.15.4 board.
 *
 * lab_ot_node_start() joins the fixed dataset from PROTOCOL.md, uses the factory
 * 802.15.4 EUI-64 as extended address (the border router maps it to a stable
 * name), logs role and address changes under CONFIG_LAB_OT_NODE_NAME, and starts
 * the frame tap and the `lab send` command. The OpenThread CLI stays available.
 */
#pragma once

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Join the fixed Thread network and start the lab extras. Call after
 * esp_openthread_start() and after the console REPL exists.
 */
esp_err_t lab_ot_node_start(void);

#ifdef __cplusplus
}
#endif
