// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_CARRIER_V1_H
#define AXOLOTY_CARRIER_V1_H

#include <stdint.h>
#include <stddef.h>
#include "axoloty_abi_status_v1.h"

#ifdef __cplusplus
extern "C" {
#endif

#define AXOLOTY_CARRIER_ABI_V1 AXOLOTY_ABI_V1

#define AXOLOTY_CARRIER_CAP_LAST_WILL UINT64_C(0x0000000000000001)
#define AXOLOTY_CARRIER_CAP_CONNECT UINT64_C(0x0000000000000002)
#define AXOLOTY_CARRIER_CAP_SUBSCRIBE UINT64_C(0x0000000000000004)
#define AXOLOTY_CARRIER_CAP_UNSUBSCRIBE UINT64_C(0x0000000000000008)
#define AXOLOTY_CARRIER_CAP_PUBLISH UINT64_C(0x0000000000000010)
#define AXOLOTY_CARRIER_CAP_POLL UINT64_C(0x0000000000000020)
#define AXOLOTY_CARRIER_CAP_RECONNECT UINT64_C(0x0000000000000040)
#define AXOLOTY_CARRIER_CAP_DISCONNECT UINT64_C(0x0000000000000080)
#define AXOLOTY_CARRIER_CAP_NETWORK_PROBE UINT64_C(0x0000000000000100)
#define AXOLOTY_CARRIER_CAP_LOOPBACK UINT64_C(0x0000000000000200)

/* Optional operations under the existing publish capability. Only ACCEPTED
 * means synchronous local acceptance. QUEUED transfers one owned copy.
 * REFUSED guarantees no submission. An INDETERMINATE send may have effects. */
#define AXOLOTY_PUBLISH_ACCEPTED AXOLOTY_ABI_STATUS_OK
#define AXOLOTY_PUBLISH_QUEUED ((int32_t)4)
#define AXOLOTY_PUBLISH_REFUSED ((int32_t)5)
#define AXOLOTY_PUBLISH_INDETERMINATE ((int32_t)6)
typedef int32_t (*axoloty_offer_v1)(void *, const uint8_t *, uint32_t, const uint8_t *, uint32_t);

typedef struct {
    axoloty_offer_v1 direct;
    axoloty_offer_v1 background;
    /* One outstanding offer. NO_EVENT until its terminal result can be consumed. */
    int32_t (*take_completion)(void *);
} axoloty_publisher_v1;

/* Link state (#239). The state is one observation, not a subscription phase.
 * CONNECTED: an open link with every declaration replayed.
 * RECOVERING: the session is open, but the link is down or a replay is running.
 * CLOSED: no live session, after a disconnect or a terminal failure. */
#define AXOLOTY_LINK_CONNECTED ((uint32_t)1)
#define AXOLOTY_LINK_RECOVERING ((uint32_t)2)
#define AXOLOTY_LINK_CLOSED ((uint32_t)3)

typedef struct {
    uint32_t state;
    /* Changes only when a reconnect finished its declaration replay. Compare
     * for inequality: the value can wrap. */
    uint32_t generation;
} axoloty_link_state_v1;

/* Why a publish was not accepted. A reason states only what that call
 * established. NONE goes with ACCEPTED and QUEUED. */
#define AXOLOTY_PUBLISH_REASON_NONE ((uint32_t)0)
#define AXOLOTY_PUBLISH_REASON_BUSY ((uint32_t)1)
#define AXOLOTY_PUBLISH_REASON_OFFLINE ((uint32_t)2)
#define AXOLOTY_PUBLISH_REASON_INVALID_KEY ((uint32_t)3)
#define AXOLOTY_PUBLISH_REASON_TOO_LARGE ((uint32_t)4)
#define AXOLOTY_PUBLISH_REASON_WRONG_PHASE ((uint32_t)5)
#define AXOLOTY_PUBLISH_REASON_RESOURCE_EXHAUSTION ((uint32_t)6)
#define AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE ((uint32_t)7)
#define AXOLOTY_PUBLISH_REASON_UNKNOWN ((uint32_t)8)

typedef struct {
    int32_t outcome; /* AXOLOTY_PUBLISH_ACCEPTED, QUEUED, REFUSED or INDETERMINATE */
    uint32_t reason; /* AXOLOTY_PUBLISH_REASON_* */
} axoloty_publish_result_v1;

/* The sized publisher. axoloty_publisher_v1 has no size field and keeps its
 * layout. This one has its own version and grows at its end. */
#define AXOLOTY_PUBLISHER_ABI_V2 ((uint32_t)2)
typedef struct {
    uint32_t abi_version;
    uint32_t struct_size;
    /* The synchronous publish, with its outcome and reason. Returns the status
     * that `publish` returns for the same call. Every return writes
     * *out_result. A null out_result returns INVALID_ARGUMENT and submits
     * nothing. Never repeat an INDETERMINATE publish automatically. */
    int32_t (*publish)(void *context, const uint8_t *topic, uint32_t topic_length,
                       const uint8_t *payload, uint32_t payload_length,
                       axoloty_publish_result_v1 *out_result);
} axoloty_publisher_v2;

/* Counters for read_metric. A carrier returns FAILED for one it does not keep. */
#define AXOLOTY_CARRIER_METRIC_PUBLISH_ATTEMPTS ((uint32_t)0)
#define AXOLOTY_CARRIER_METRIC_PUBLISH_FAILURES ((uint32_t)1)
#define AXOLOTY_CARRIER_METRIC_FRAMES_RECEIVED ((uint32_t)2)
#define AXOLOTY_CARRIER_METRIC_FRAMES_DROPPED ((uint32_t)3)
#define AXOLOTY_CARRIER_METRIC_FRAMES_OVERSIZED ((uint32_t)4)
#define AXOLOTY_CARRIER_METRIC_FRAMES_DAMAGED ((uint32_t)5)
#define AXOLOTY_CARRIER_METRIC_POLL_ERRORS ((uint32_t)6)
#define AXOLOTY_CARRIER_METRIC_SESSION_OPENS ((uint32_t)7)
#define AXOLOTY_CARRIER_METRIC_SESSION_CLOSES ((uint32_t)8)
#define AXOLOTY_CARRIER_METRIC_SESSION_FAILURES ((uint32_t)9)
#define AXOLOTY_CARRIER_METRIC_RECONNECTS_OBSERVED ((uint32_t)10)
#define AXOLOTY_CARRIER_METRIC_CONVERSION_FAILURES ((uint32_t)11)
#define AXOLOTY_CARRIER_METRIC_DEFERRED_RELEASES ((uint32_t)12)
#define AXOLOTY_CARRIER_METRIC_ACTIVE_SUBSCRIPTIONS ((uint32_t)13)
#define AXOLOTY_CARRIER_METRIC_ACTIVE_SUBSCRIPTIONS_PEAK ((uint32_t)14)

typedef struct axoloty_carrier_v1 {
    uint32_t abi_version;
    uint32_t struct_size;
    uint64_t capabilities;
    void *context;

    int32_t (*supports_last_will)(void *context, uint32_t *out_supported);
    int32_t (*configure_last_will)(void *context,
                                   const uint8_t *topic, uint32_t topic_length,
                                   const uint8_t *payload, uint32_t payload_length);
    int32_t (*connect)(void *context, uint32_t deadline_ms);
    int32_t (*subscribe)(void *context, const uint8_t *topic, uint32_t topic_length, uint32_t deadline_ms);
    int32_t (*unsubscribe)(void *context, const uint8_t *topic, uint32_t topic_length, uint32_t deadline_ms);
    int32_t (*publish)(void *context, const uint8_t *topic, uint32_t topic_length,
                       const uint8_t *payload, uint32_t payload_length);
    int32_t (*poll_one_event)(void *context,
                              uint8_t *topic, uint32_t topic_capacity, uint32_t *out_topic_length,
                              uint8_t *payload, uint32_t payload_capacity, uint32_t *out_payload_length);
    int32_t (*wait_for_reconnect)(void *context, uint32_t deadline_ms);
    int32_t (*wait_for_loopback)(void *context, uint32_t deadline_ms);
    int32_t (*disconnect)(void *context);
    int32_t (*copy_probe_topic)(void *context, uint8_t *buffer, uint32_t capacity, uint32_t *out_length);
    int32_t (*copy_probe_payload)(void *context, uint8_t *buffer, uint32_t capacity, uint32_t *out_length);
    /* Optional tail. Older tables end before this field. */
    const axoloty_publisher_v1 *publisher;
    /* Optional tail of #239. Older tables end before these fields, and a
     * carrier may leave any of them NULL. Reach each through its accessor. */
    int32_t (*link_state)(void *context, axoloty_link_state_v1 *out_state);
    int32_t (*wait_for_next_reconnect)(void *context, uint32_t observed_generation,
                                       uint32_t deadline_ms, uint32_t *out_generation);
    int32_t (*read_metric)(void *context, uint32_t metric, uint32_t *out_value);
    const axoloty_publisher_v2 *reporting_publisher;
} axoloty_carrier_v1;

static inline const axoloty_publisher_v1 *axoloty_carrier_publisher_v1(const axoloty_carrier_v1 *table) {
    if (!table || table->abi_version != AXOLOTY_CARRIER_ABI_V1 ||
        table->struct_size < offsetof(axoloty_carrier_v1, publisher) + sizeof(table->publisher) ||
        !(table->capabilities & AXOLOTY_CARRIER_CAP_PUBLISH)) return NULL;
    return table->publisher;
}

/* True when the table is version 1 and reaches the end of `field`. */
#define AXOLOTY_CARRIER_HAS_FIELD(table, field) \
    ((table) != NULL && (table)->abi_version == AXOLOTY_CARRIER_ABI_V1 && \
     (table)->struct_size >= offsetof(axoloty_carrier_v1, field) + sizeof((table)->field))

/* Each accessor returns NULL for a short table or a missing function. */
static inline int32_t (*axoloty_carrier_link_state_v1(const axoloty_carrier_v1 *table))(
    void *, axoloty_link_state_v1 *) {
    return AXOLOTY_CARRIER_HAS_FIELD(table, link_state) ? table->link_state : NULL;
}

static inline int32_t (*axoloty_carrier_wait_for_next_reconnect_v1(const axoloty_carrier_v1 *table))(
    void *, uint32_t, uint32_t, uint32_t *) {
    return AXOLOTY_CARRIER_HAS_FIELD(table, wait_for_next_reconnect) ? table->wait_for_next_reconnect : NULL;
}

static inline int32_t (*axoloty_carrier_read_metric_v1(const axoloty_carrier_v1 *table))(
    void *, uint32_t, uint32_t *) {
    return AXOLOTY_CARRIER_HAS_FIELD(table, read_metric) ? table->read_metric : NULL;
}

/* NULL unless the table also advertises publish and the publisher is a
 * version 2 structure that reaches the end of its `publish` field. */
static inline const axoloty_publisher_v2 *axoloty_carrier_publisher_v2(const axoloty_carrier_v1 *table) {
    if (!AXOLOTY_CARRIER_HAS_FIELD(table, reporting_publisher) ||
        !(table->capabilities & AXOLOTY_CARRIER_CAP_PUBLISH)) return NULL;
    const axoloty_publisher_v2 *publisher = table->reporting_publisher;
    if (publisher == NULL || publisher->abi_version != AXOLOTY_PUBLISHER_ABI_V2 ||
        publisher->struct_size < offsetof(axoloty_publisher_v2, publish) + sizeof(publisher->publish) ||
        publisher->publish == NULL) return NULL;
    return publisher;
}

/* The returned table and its context are immutable and live for the image. */
const axoloty_carrier_v1 *axoloty_carrier_get_v1(void);

/* Function mask indices follow the unique field order in capability_catalog.py. */
static inline int axoloty_carrier_v1_validate_requirements(
    const axoloty_carrier_v1 *table, uint64_t required_capabilities,
    uint64_t required_functions
) {
    if (table == NULL || table->abi_version != AXOLOTY_CARRIER_ABI_V1 ||
        table->struct_size < 2u * sizeof(uint32_t)) return 0;
    if (required_capabilities != 0 &&
        table->struct_size < offsetof(axoloty_carrier_v1, capabilities) + sizeof(table->capabilities)) return 0;
    if (required_capabilities != 0 &&
        (table->capabilities & required_capabilities) != required_capabilities) return 0;
    if (required_functions != 0 &&
        table->struct_size < offsetof(axoloty_carrier_v1, context) + sizeof(table->context)) return 0;
#define AXOLOTY_CARRIER_CHECK_FIELD(index, field) \
    if ((required_functions & (UINT64_C(1) << (index))) != 0 && \
        (table->struct_size < offsetof(axoloty_carrier_v1, field) + sizeof(table->field) || \
         table->field == NULL)) return 0
    AXOLOTY_CARRIER_CHECK_FIELD(0, supports_last_will);
    AXOLOTY_CARRIER_CHECK_FIELD(1, configure_last_will);
    AXOLOTY_CARRIER_CHECK_FIELD(2, connect);
    AXOLOTY_CARRIER_CHECK_FIELD(3, subscribe);
    AXOLOTY_CARRIER_CHECK_FIELD(4, unsubscribe);
    AXOLOTY_CARRIER_CHECK_FIELD(5, publish);
    AXOLOTY_CARRIER_CHECK_FIELD(6, poll_one_event);
    AXOLOTY_CARRIER_CHECK_FIELD(7, wait_for_reconnect);
    AXOLOTY_CARRIER_CHECK_FIELD(8, disconnect);
    AXOLOTY_CARRIER_CHECK_FIELD(9, copy_probe_topic);
    AXOLOTY_CARRIER_CHECK_FIELD(10, copy_probe_payload);
#undef AXOLOTY_CARRIER_CHECK_FIELD
    return 1;
}

#ifdef __cplusplus
}
#endif

#endif
