/*
 * Thread lab: one big UDP datagram end to end.
 *
 * `lab send <dst> [bytes] ...` hands ONE UDP datagram to OpenThread. Nothing is
 * chunked here: IPv6 fragmentation, 6LoWPAN fragmentation and MAC retries are all
 * done by the stack. The receiver checks the payload with CRC32 and answers with a
 * small ACK, so "result=OK" means the whole datagram arrived intact.
 *
 * Both ends bind the same UDP port on the Thread netif. The command runs in the
 * console task and takes the OpenThread lock only around stack calls, never while
 * it waits for the ACK.
 */
#pragma once

#include "esp_err.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Open the UDP socket and register the `lab` console command. Call after
 * esp_openthread_start() and after the console REPL exists.
 */
esp_err_t lab_ot_traffic_start(void);

#ifdef __cplusplus
}
#endif
