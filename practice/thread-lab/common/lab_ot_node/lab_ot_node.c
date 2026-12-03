/*
 * Thread lab: a node of the fixed lab network (see lab_ot_node.h).
 */
#include "lab_ot_node.h"

#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#include "sdkconfig.h"
#include "esp_log.h"
#include "esp_openthread.h"
#include "esp_openthread_lock.h"
#include "lab_ot_tap.h"
#include "lab_ot_traffic.h"
#include "openthread/dataset.h"
#include "openthread/error.h"
#include "openthread/ip6.h"
#include "openthread/link.h"
#include "openthread/thread.h"
#include "openthread/platform/radio.h"

#define TAG CONFIG_LAB_OT_NODE_NAME

/*
 * Fixed Thread Active Dataset TLVs (PROTOCOL.md): Channel 24, PAN ID 0x5832,
 * Network Name "OpenThread-5832", Ext PAN ID fe7bb701f5f1125d. Identical to the
 * ESP-IDF ot_cli README example and to the S31 border router.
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
    (void)context;
}

esp_err_t lab_ot_node_start(void)
{
    otInstance *instance = esp_openthread_get_instance();
    otOperationalDatasetTlvs dataset;
    otError err;
    otExtAddress extaddr;
    esp_err_t esp_err;

    if (instance == NULL) {
        return ESP_ERR_INVALID_STATE;
    }

    /* No-op unless CONFIG_LAB_OT_TAP is enabled (see sniff/README.md). */
    esp_err = lab_ot_tap_start();
    if (esp_err != ESP_OK) {
        return esp_err;
    }
    esp_err = lab_ot_traffic_start();
    if (esp_err != ESP_OK) {
        return esp_err;
    }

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
    return ESP_OK;
}
