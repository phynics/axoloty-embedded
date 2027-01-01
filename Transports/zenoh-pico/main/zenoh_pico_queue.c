// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include "zenoh_pico_queue.h"
#include "carrier_diagnostics.h"
#ifdef AXOLOTY_SENSOR_PROBES
// Engineering image only (Tests/sensor-probes). The hooks below observe the
// queue and take no part in the claim: admission stays lock-free.
#include "sensor_probes.h"
#endif

#include <stddef.h>
#include <stdlib.h>
#include <string.h>

// A handle carries the whole identity of one subscription, so a handle copied
// out of its session, or out of a slot that was reused, is rejected instead of
// addressing a live queue. The subscriber index and the session index each
// take their exact bit width, and the generation takes the rest.
#define ZENOH_PICO_HANDLE_SUBSCRIBER_MASK 0x07u
#define ZENOH_PICO_HANDLE_SESSION_SHIFT 3u
#define ZENOH_PICO_HANDLE_SESSION_MASK 0x03u
#define ZENOH_PICO_HANDLE_GENERATION_SHIFT 5u

_Static_assert(AXOLOTY_ZENOH_MAX_SUBSCRIBERS == 8, "the handle layout assumes eight subscriber slots");
_Static_assert(AXOLOTY_ZENOH_MAX_SESSIONS == 4, "the handle layout assumes four session slots");

// Deactivation and admission must be ordered on the same atomic word.
#define ZENOH_PICO_ACCEPTING (1u << 31)
#define ZENOH_PICO_DRAIN_SPIN_LIMIT 10000u

static struct axoloty_zenoh_session zenoh_pico_session_slots[AXOLOTY_ZENOH_MAX_SESSIONS];

// The ABI takes a session handle as a const pointer, because a caller must not
// mutate a session through it. The registry owns the slots and validates the
// handle first, so reaching the subscriber array through a const handle is the
// registry's own storage access and not a caller's write.
static struct axoloty_zenoh_subscription *subscribers_of(const axoloty_zenoh_session_t *session) {
    return (struct axoloty_zenoh_subscription *)session->subscribers;
}

static uint32_t load_u32(const volatile uint32_t *value) {
    return __atomic_load_n(value, __ATOMIC_ACQUIRE);
}

static void store_u32(volatile uint32_t *value, uint32_t next) {
    __atomic_store_n(value, next, __ATOMIC_RELEASE);
}

static void add_u32(volatile uint32_t *value, uint32_t amount) {
    (void)__atomic_fetch_add(value, amount, __ATOMIC_ACQ_REL);
}

static void sub_u32(volatile uint32_t *value) {
    (void)__atomic_fetch_sub(value, 1u, __ATOMIC_ACQ_REL);
}

// Takes one pending notification. Only the consumer decrements, so the value
// cannot fall below zero between the check and the subtraction.
static int take_one_u32(volatile uint32_t *value) {
    if (load_u32(value) == 0u) return 0;
    sub_u32(value);
    return 1;
}

static uintptr_t encode_handle(uint32_t session_index, uint32_t subscriber_index, uint32_t generation) {
    return ((uintptr_t)generation << ZENOH_PICO_HANDLE_GENERATION_SHIFT) |
           ((uintptr_t)session_index << ZENOH_PICO_HANDLE_SESSION_SHIFT) | (uintptr_t)subscriber_index;
}

int zenoh_pico_session_index(const axoloty_zenoh_session_t *session) {
    if (!session) return -1;
    for (int index = 0; index < AXOLOTY_ZENOH_MAX_SESSIONS; ++index) {
        if (session == &zenoh_pico_session_slots[index]) return index;
    }
    return -1;
}

struct axoloty_zenoh_session *zenoh_pico_session_at(int index) {
    if (index < 0 || index >= AXOLOTY_ZENOH_MAX_SESSIONS) return NULL;
    return &zenoh_pico_session_slots[index];
}

struct axoloty_zenoh_subscription *zenoh_pico_session_subscriber(const axoloty_zenoh_session_t *session,
                                                                 int subscriber_index) {
    if (!session || zenoh_pico_session_index(session) < 0) return NULL;
    if (subscriber_index < 0 || subscriber_index >= AXOLOTY_ZENOH_MAX_SUBSCRIBERS) return NULL;
    return &subscribers_of(session)[subscriber_index];
}

struct axoloty_zenoh_session *zenoh_pico_session_reserve(void) {
    for (int index = 0; index < AXOLOTY_ZENOH_MAX_SESSIONS; ++index) {
        struct axoloty_zenoh_session *session = &zenoh_pico_session_slots[index];
        if (load_u32(&session->state) == AXOLOTY_ZENOH_SESSION_OPEN) continue;
        store_u32(&session->state, AXOLOTY_ZENOH_SESSION_OPEN);
        session->session_index = (uint32_t)index;
        return session;
    }
    return NULL;
}

void zenoh_pico_session_release(struct axoloty_zenoh_session *session) {
    if (!session) return;
    for (int index = 0; index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++index) {
        if (session->subscribers[index].queue) zenoh_pico_subscription_release(&session->subscribers[index]);
    }
    store_u32(&session->state, AXOLOTY_ZENOH_SESSION_CLOSED);
}

// Only the lifecycle owner frees queues. A closed slot cannot gain a claim.
static void release_queue(struct axoloty_zenoh_subscription *record) {
#ifdef AXOLOTY_SENSOR_PROBES
    sensor_probe_release();
#endif
    free(record->queue);
    record->queue = NULL;
    record->deferred = 0u;
}

axoloty_zenoh_result_t zenoh_pico_subscription_reserve(const axoloty_zenoh_session_t *session,
                                                       axoloty_zenoh_subscription_t **out_subscription,
                                                       struct axoloty_zenoh_subscription **out_record) {
    if (!session || !out_subscription || !out_record) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    *out_subscription = NULL;
    *out_record = NULL;
    if (load_u32(&session->state) != AXOLOTY_ZENOH_SESSION_OPEN) return AXOLOTY_ZENOH_NOT_OPEN;
    for (int index = 0; index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++index) {
        struct axoloty_zenoh_subscription *record = &subscribers_of(session)[index];
        if (record->deferred && load_u32(&record->claims) == 0u) release_queue(record);
        if (record->queue) continue;
        ZenohPicoQueue *queue = calloc(1, sizeof(ZenohPicoQueue));
        if (!queue) return AXOLOTY_ZENOH_TRANSPORT_ERROR;
        uint32_t generation = record->generation + 1u;
        generation &= (uint32_t)(UINTPTR_MAX >> ZENOH_PICO_HANDLE_GENERATION_SHIFT);
        if (!generation) generation = 1u;
        record->generation = generation;
        record->subscriber_index = (uint32_t)index;
        record->queue = queue;
        store_u32(&record->claims, ZENOH_PICO_ACCEPTING);
        *out_subscription = (axoloty_zenoh_subscription_t *)encode_handle(
            session->session_index, (uint32_t)index, generation);
        *out_record = record;
        return AXOLOTY_ZENOH_OK;
    }
    return AXOLOTY_ZENOH_CAPACITY_EXCEEDED;
}

int zenoh_pico_subscription_active(const struct axoloty_zenoh_subscription *record) {
    return (load_u32(&record->claims) & ZENOH_PICO_ACCEPTING) != 0u;
}

void zenoh_pico_subscription_deactivate(struct axoloty_zenoh_subscription *record) {
    if (record) __atomic_fetch_and(&record->claims, ~ZENOH_PICO_ACCEPTING, __ATOMIC_ACQ_REL);
}

void zenoh_pico_subscription_release(struct axoloty_zenoh_subscription *record) {
    if (!record || !record->queue) return;
    zenoh_pico_subscription_deactivate(record);
    for (uint32_t spin = 0; spin < ZENOH_PICO_DRAIN_SPIN_LIMIT; ++spin) {
        if (load_u32(&record->claims) == 0u) {
            release_queue(record);
            return;
        }
    }
    if (!record->deferred) {
        record->deferred = 1u;
        carrier_diagnostics_add(CARRIER_METRIC_DEFERRED_RELEASES, 1u);
    }
}

axoloty_zenoh_result_t zenoh_pico_subscription_resolve(const axoloty_zenoh_session_t *session,
                                                       const axoloty_zenoh_subscription_t *subscription,
                                                       struct axoloty_zenoh_subscription **out_record) {
    if (!session || !subscription || !out_record) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    *out_record = NULL;
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (load_u32(&session->state) != AXOLOTY_ZENOH_SESSION_OPEN) return AXOLOTY_ZENOH_NOT_OPEN;
    uintptr_t raw = (uintptr_t)subscription;
    uint32_t generation = (uint32_t)(raw >> ZENOH_PICO_HANDLE_GENERATION_SHIFT);
    uint32_t encoded_session = (uint32_t)((raw >> ZENOH_PICO_HANDLE_SESSION_SHIFT) & ZENOH_PICO_HANDLE_SESSION_MASK);
    uint32_t subscriber_index = (uint32_t)(raw & ZENOH_PICO_HANDLE_SUBSCRIBER_MASK);
    if (generation == 0u || (uint32_t)session_index != encoded_session ||
        subscriber_index >= AXOLOTY_ZENOH_MAX_SUBSCRIBERS) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    struct axoloty_zenoh_subscription *record = &subscribers_of(session)[subscriber_index];
    if (!record->queue || !zenoh_pico_subscription_active(record) || record->generation != generation) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    *out_record = record;
    return AXOLOTY_ZENOH_OK;
}

struct axoloty_zenoh_subscription *zenoh_pico_callback_claim(const axoloty_zenoh_subscription_t *handle) {
    uintptr_t raw = (uintptr_t)handle;
    uint32_t session = (raw >> ZENOH_PICO_HANDLE_SESSION_SHIFT) & ZENOH_PICO_HANDLE_SESSION_MASK;
    uint32_t index = raw & ZENOH_PICO_HANDLE_SUBSCRIBER_MASK;
    struct axoloty_zenoh_subscription *record = &zenoh_pico_session_slots[session].subscribers[index];
    uint32_t claims = load_u32(&record->claims);
    while ((claims & ZENOH_PICO_ACCEPTING) && claims != UINT32_MAX) {
        if (!__atomic_compare_exchange_n(&record->claims, &claims, claims + 1u, 0,
                                         __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE)) continue;
        // Even a callback paused across slot reuse now pins the queue. Check
        // identity only here, while the owner cannot change the generation.
        if (record->generation == (raw >> ZENOH_PICO_HANDLE_GENERATION_SHIFT)) return record;
        zenoh_pico_callback_leave(record);
        break;
    }
    return NULL;
}

void zenoh_pico_callback_leave(struct axoloty_zenoh_subscription *record) {
    sub_u32(&record->claims);
}

// The lowest bit of `write_state`; see ZenohPicoQueue. Positions have 31 bits.
#define ZENOH_PICO_GAP_BIT 1u
#define ZENOH_PICO_POSITION_MASK 0x7FFFFFFFu

static uint32_t position_of(uint32_t write_state) {
    return write_state >> 1;
}

static uint32_t queued_between(uint32_t read, uint32_t write) {
    return (write - read) & ZENOH_PICO_POSITION_MASK;
}

static int replace_write_state(ZenohPicoQueue *queue, uint32_t *expected, uint32_t next) {
    return __atomic_compare_exchange_n(&queue->write_state, expected, next, 0, __ATOMIC_ACQ_REL, __ATOMIC_ACQUIRE);
}

int zenoh_pico_queue_admit(ZenohPicoQueue *queue,
                           const void *key, uint32_t key_length,
                           const void *payload, uint32_t payload_length) {
    if (!queue) return 0;
    // A frame that cannot fit the composed receive bounds is dropped, never
    // truncated, and is counted as oversized exactly as the callback-side
    // sample guard counts it.
    if (!key || key_length == 0u || key_length > AXOLOTY_CARRIER_MAX_TOPIC_BYTES ||
        payload_length > AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES || (payload_length > 0u && !payload)) {
        zenoh_pico_queue_note_oversized(queue);
        return 0;
    }

    // Both outcomes replace the write state that this producer decided on, so
    // neither applies to a position that another producer has claimed since. A
    // failed replacement means that another call moved on, never that it waits.
    //
    // The write state does not show how far the consumer is. A drop means that the
    // queue was full when this producer read `read_index`; the consumer may have
    // made room since. The drop is still counted, and reported at its place.
    uint32_t state = load_u32(&queue->write_state);
    for (;;) {
        uint32_t read = load_u32(&queue->read_index);
        if (queued_between(read, position_of(state)) >= ZENOH_PICO_QUEUE_CAPACITY) {
            if (!replace_write_state(queue, &state, state | ZENOH_PICO_GAP_BIT)) continue;
            // The report first: whoever sees the count then also finds the report.
            // Count each refusal here. Several can share one gap, and the
            // subscription can disappear before the gap is polled.
            (void)carrier_diagnostics_add(CARRIER_METRIC_FRAMES_DROPPED, 1u);
            add_u32(&queue->dropped, 1u);
            return 0;
        }
        // The next position, without the gap: this frame takes it.
        if (replace_write_state(queue, &state, (state | ZENOH_PICO_GAP_BIT) + 1u)) {
#ifdef AXOLOTY_SENSOR_PROBES
            // After the claim, from the snapshot that decided it. A poll may
            // have advanced `read` since, so this depth is an upper bound.
            sensor_probe_reserve(key_length, payload_length,
                                 queued_between(read, position_of(state)) + 1u);
#endif
            break;
        }
    }

    ZenohPicoFrame *frame = &queue->frames[position_of(state) % ZENOH_PICO_QUEUE_CAPACITY];
    memcpy(frame->key, key, key_length);
    if (payload_length > 0u) memcpy(frame->payload, payload, payload_length);
    frame->key_length = key_length;
    frame->payload_length = payload_length;
    store_u32(&frame->published,
              (state & ZENOH_PICO_GAP_BIT) != 0u ? ZENOH_PICO_FRAME_READY_AFTER_GAP : ZENOH_PICO_FRAME_READY);
    return 1;
}

void zenoh_pico_queue_note_oversized(ZenohPicoQueue *queue) {
    if (!queue) return;
    // The report first: whoever sees the count then also finds the report.
    add_u32(&queue->report_oversized, 1u);
    (void)carrier_diagnostics_add(CARRIER_METRIC_FRAMES_OVERSIZED, 1u);
    add_u32(&queue->oversized, 1u);
}

void zenoh_pico_queue_note_damaged(ZenohPicoQueue *queue) {
    if (queue) add_u32(&queue->report_damaged, 1u);
}

void zenoh_pico_queue_note_unsupported_encoding(ZenohPicoQueue *queue) {
    if (!queue) return;
    add_u32(&queue->report_unsupported_encodings, 1u);
    add_u32(&queue->unsupported_encodings, 1u);
}

axoloty_zenoh_result_t zenoh_pico_queue_poll(ZenohPicoQueue *queue,
                                             uint8_t *key, uint32_t key_capacity, uint32_t *out_key_length,
                                             uint8_t *payload, uint32_t payload_capacity,
                                             uint32_t *out_payload_length) {
    if (!queue || !key || !out_key_length || !payload || !out_payload_length) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    uint32_t read = __atomic_load_n(&queue->read_index, __ATOMIC_RELAXED);
    uint32_t state = load_u32(&queue->write_state);
    // Every frame from before the gap was polled, and none came after it. When a
    // producer claims this position first, its frame carries the gap instead.
    if (state == ((read << 1) | ZENOH_PICO_GAP_BIT) &&
        replace_write_state(queue, &state, state & ~ZENOH_PICO_GAP_BIT)) {
#ifdef AXOLOTY_SENSOR_PROBES
        sensor_probe_gap();
#endif
        return AXOLOTY_ZENOH_QUEUE_FULL;
    }
    if (position_of(state) == read) {
        // No frame is queued, so the other notifications are reported here.
        if (take_one_u32(&queue->report_oversized)) return AXOLOTY_ZENOH_FRAME_TOO_LARGE;
        if (take_one_u32(&queue->report_damaged)) return AXOLOTY_ZENOH_DAMAGED_FRAME;
        if (take_one_u32(&queue->report_unsupported_encodings)) return AXOLOTY_ZENOH_UNSUPPORTED_ENCODING;
        return AXOLOTY_ZENOH_QUEUE_EMPTY;
    }
    ZenohPicoFrame *frame = &queue->frames[read % ZENOH_PICO_QUEUE_CAPACITY];
    uint32_t published = load_u32(&frame->published);
    if (published == 0u) return AXOLOTY_ZENOH_QUEUE_EMPTY;
    if (published == ZENOH_PICO_FRAME_READY_AFTER_GAP) {
        // Only the consumer changes a published slot.
        store_u32(&frame->published, ZENOH_PICO_FRAME_READY);
#ifdef AXOLOTY_SENSOR_PROBES
        sensor_probe_gap();
#endif
        return AXOLOTY_ZENOH_QUEUE_FULL;
    }
    if (frame->key_length > key_capacity || frame->payload_length > payload_capacity) {
        // The frame stays queued, so a caller with a large enough buffer still
        // receives it in order.
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    memcpy(key, frame->key, frame->key_length);
    memcpy(payload, frame->payload, frame->payload_length);
    *out_key_length = frame->key_length;
    *out_payload_length = frame->payload_length;
    // Releasing the slot un-publishes it and only then claims the position, so
    // a producer that already claimed the next wrap-around position cannot
    // overwrite a frame the consumer is still reading.
    __atomic_store_n(&frame->published, 0u, __ATOMIC_RELAXED);
    store_u32(&queue->read_index, (read + 1u) & ZENOH_PICO_POSITION_MASK);
#ifdef AXOLOTY_SENSOR_PROBES
    sensor_probe_consume(*out_key_length, *out_payload_length);
#endif
    return AXOLOTY_ZENOH_OK;
}

uint32_t zenoh_pico_queue_depth(const ZenohPicoQueue *queue) {
    if (!queue) return 0u;
    // Only the consumer clears publication. Stop at the first unfinished
    // copy, even if another producer has published a later position.
    uint32_t read = load_u32(&queue->read_index);
    uint32_t depth = 0u;
    while (depth < ZENOH_PICO_QUEUE_CAPACITY &&
           load_u32(&queue->frames[(read + depth) % ZENOH_PICO_QUEUE_CAPACITY].published) != 0u) {
        ++depth;
    }
    return depth;
}

uint32_t zenoh_pico_queue_dropped(const ZenohPicoQueue *queue) {
    return queue ? load_u32(&queue->dropped) : 0u;
}

uint32_t zenoh_pico_queue_oversized(const ZenohPicoQueue *queue) {
    return queue ? load_u32(&queue->oversized) : 0u;
}

uint32_t zenoh_pico_queue_unsupported_encodings(const ZenohPicoQueue *queue) {
    return queue ? load_u32(&queue->unsupported_encodings) : 0u;
}
