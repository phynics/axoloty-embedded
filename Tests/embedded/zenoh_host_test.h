// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_HOST_TEST_H
#define AXOLOTY_ZENOH_HOST_TEST_H

#include <stdint.h>

// The real endpoint helper declaration, so the host test binds the same
// signature the firmware image compiles. The C build supplies the header's
// directory; the Swift build receives it through this umbrella.
#include "zenoh_endpoint.h"

// The transport-neutral carrier diagnostics, reached the same way. The device
// reaches these declarations through its bridging header instead, so both
// builds bind the identical signatures and the host check exercises the
// production counter implementation rather than a stand-in.
#include "carrier_diagnostics.h"

// What the backend notes beside the facade results, also as on the device.
#include "zenoh_link.h"

enum {
    HOST_ZENOH_FAIL_OPEN = 1 << 0,
    HOST_ZENOH_FAIL_SUBSCRIBE = 1 << 1,
    HOST_ZENOH_FAIL_PUBLISH = 1 << 2,
    HOST_ZENOH_FAIL_POLL = 1 << 3,
    HOST_ZENOH_FAIL_UNSUBSCRIBE = 1 << 4,
    HOST_ZENOH_FAIL_CLOSE = 1 << 5,
    HOST_ZENOH_FAIL_ROUTERS = 1 << 6,
    HOST_ZENOH_FAIL_ROUTER_DROP_AFTER_ONE = 1 << 7,
    HOST_ZENOH_FAIL_ROUTER_DROP_THEN_RESTORE = 1 << 8,
    HOST_ZENOH_FAIL_ROUTER_COUNT_ERROR = 1 << 9,
    HOST_ZENOH_FAIL_ROUTER_DROP_RESTORE_BEFORE_ENTRY = 1 << 10,
    HOST_ZENOH_FAIL_ROUTER_APPEARS_AFTER_DEADLINE = 1 << 11,
    HOST_ZENOH_FAIL_ROUTER_LOCK_BUSY = 1 << 12,
    HOST_ZENOH_REPORT_UNSUPPORTED_ENCODING = 1 << 14,
    HOST_ZENOH_REPORT_DAMAGED_FRAME = 1 << 15,
};

/// Frames one subscription of the fake holds before it drops the newest.
uint32_t host_zenoh_queue_capacity(void);

// Prints a failed check and ends the test.
void host_test_fail(const char *message) __attribute__((noreturn));
void host_zenoh_reset(void);
void host_zenoh_set_failures(unsigned failures);
unsigned host_zenoh_call_count(unsigned operation);
unsigned host_zenoh_session_multicast(unsigned session_index);
uint32_t host_zenoh_session_endpoint_length(unsigned session_index);
uint32_t host_zenoh_publish_key_length(void);
uint32_t host_zenoh_publish_payload_length(void);
void host_zenoh_set_facade_frame(
    const unsigned char *key, uint32_t key_length,
    const unsigned char *payload, uint32_t payload_length);
void host_zenoh_set_sample(
    const unsigned char *key, int key_length,
    const unsigned char *payload, int payload_length);

/// Deterministic platform clock backing the carrier's deadline waits.
/// `vTaskDelay` advances it instead of sleeping at the configured host rate.
int64_t esp_timer_get_time(void);
void vTaskDelay(uint32_t ticks);
int64_t host_zenoh_fake_time_us(void);
uint32_t host_zenoh_router_query_count(void);
/// Every router-count query since reset, in any failure mode. A query sends a
/// keep-alive on the device backend.
uint32_t host_zenoh_router_total_queries(void);
/// Sets the reconnect generation and cancels a scheduled reconnect.
void host_zenoh_set_generation(uint32_t generation);
// The backend's reconnect attempts ended without a link.
void host_zenoh_set_ended(int ended);
/// Completes one more reconnect when the fake clock reaches `time_us`.
void host_zenoh_reconnect_at_us(int64_t time_us);
/// The cause the fake notes for a failed publish, as a `ZenohPublishCause`. A
/// negative cause notes nothing, as a backend that names no cause.
void host_zenoh_set_publish_cause(int cause, int maybe_submitted);
uint32_t host_zenoh_scheduler_hz(void);
void host_zenoh_set_scheduler_hz(uint32_t hz);

/// The bounded-sample guard vectors.
int host_zenoh_sample_validation_tests(void);

/// The checksum vectors, against the production source.
int host_zenoh_checksum_tests(void);

/// The bounded receive queue, its drop counters, and the handle generations,
/// checked against the real `zenoh_pico_queue` the device links.
int host_zenoh_queue_tests(void);

/// The optional tail of the carrier table, against the production table: short
/// tables, missing functions, and the sized publisher's own checks.
struct axoloty_carrier_v1;
int host_carrier_tail_tests(const struct axoloty_carrier_v1 *production, int expects_tail);

/// The transport-neutral carrier counters, checked against the real
/// `carrier_diagnostics` the device links: bounded storage, saturating
/// increments, an exactly-sized report, and a gauge whose high-water mark only
/// grows.
int host_carrier_diagnostics_tests(void);

#endif
