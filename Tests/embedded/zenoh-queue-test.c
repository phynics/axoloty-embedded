// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Host conformance for the bounded receive state the `zenoh-pico` backend
// links: the fixed session and subscriber registries, the bounded queue, the
// drop counters, and the generation token that rejects a late callback.
//
// It runs the real `zenoh_pico_queue.c` with no board, no SDK, and no
// zenoh-pico, so the bounds and the counters are proved where they are decided
// rather than only on a device.

#include "axoloty_zenoh.h"
#include "zenoh_pico_queue.h"
#include "carrier_diagnostics.h"

#include <stddef.h>
#include <stdint.h>
#include <string.h>

static const char sample_key[] = "inbound/key";
static const char sample_payload[] = "inbound/payload";

// A real object that is not one of the registry's fixed session slots.
static struct axoloty_zenoh_session foreign_session;

static int frames_match(const uint8_t *key, uint32_t key_length,
                        const uint8_t *payload, uint32_t payload_length) {
    if (key_length != (uint32_t)strlen(sample_key) || payload_length != (uint32_t)strlen(sample_payload)) return 0;
    return memcmp(key, sample_key, key_length) == 0 && memcmp(payload, sample_payload, payload_length) == 0;
}

// One inbound frame, as a Zenoh callback would deliver it: claim the
// declaration, copy into facade-owned storage, then release the claim.
static void deliver_frame(axoloty_zenoh_subscription_t *handle) {
    struct axoloty_zenoh_subscription *record = zenoh_pico_callback_claim(handle);
    if (!record) return;
    (void)zenoh_pico_queue_admit(record->queue, sample_key, (uint32_t)strlen(sample_key), sample_payload,
                                 (uint32_t)strlen(sample_payload));
    zenoh_pico_callback_leave(record);
}

static int registry_tests(void) {
    struct axoloty_zenoh_session *sessions[AXOLOTY_ZENOH_MAX_SESSIONS + 1];
    for (int index = 0; index <= AXOLOTY_ZENOH_MAX_SESSIONS; ++index) {
        sessions[index] = zenoh_pico_session_reserve();
        if (index < AXOLOTY_ZENOH_MAX_SESSIONS && !sessions[index]) return 0;
    }
    // The fixed session capacity is exhausted without partial mutation.
    if (sessions[AXOLOTY_ZENOH_MAX_SESSIONS]) return 0;

    // A foreign handle is not a session slot: neither a real address that is
    // not a slot nor an arbitrary pointer value.
    if (zenoh_pico_session_index(&foreign_session) != -1) return 0;
    if (zenoh_pico_session_index((axoloty_zenoh_session_t *)(uintptr_t)0x1234u) != -1) return 0;
    if (zenoh_pico_session_index(NULL) != -1) return 0;
    if (zenoh_pico_session_at(AXOLOTY_ZENOH_MAX_SESSIONS) != NULL) return 0;

    struct axoloty_zenoh_session *session = sessions[0];
    if (zenoh_pico_session_index(session) != 0) return 0;
    if (session->state != AXOLOTY_ZENOH_SESSION_OPEN) return 0;

    axoloty_zenoh_subscription_t *handles[AXOLOTY_ZENOH_MAX_SUBSCRIBERS + 1];
    for (int index = 0; index <= AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++index) {
        struct axoloty_zenoh_subscription *record = NULL;
        axoloty_zenoh_result_t reserved = zenoh_pico_subscription_reserve(session, &handles[index], &record);
        if (index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS) {
            if (reserved != AXOLOTY_ZENOH_OK || handles[index] == NULL || record == NULL) return 0;
        } else if (reserved != AXOLOTY_ZENOH_CAPACITY_EXCEEDED || handles[index] != NULL) {
            return 0;
        }
    }

    // A handle from another session is foreign, and a null handle is invalid.
    struct axoloty_zenoh_subscription *resolved = NULL;
    if (zenoh_pico_subscription_resolve(sessions[1], handles[0], &resolved) != AXOLOTY_ZENOH_INVALID_ARGUMENT) {
        return 0;
    }
    if (zenoh_pico_subscription_resolve(session, NULL, &resolved) != AXOLOTY_ZENOH_INVALID_ARGUMENT) return 0;
    if (zenoh_pico_subscription_resolve(session, handles[0], &resolved) != AXOLOTY_ZENOH_OK) return 0;
    if (resolved != &session->subscribers[0]) return 0;

    // Removing a subscription rejects its handle afterwards, and a reused slot
    // rejects the stale handle because the generation moved on.
    struct axoloty_zenoh_subscription *stale_source = &session->subscribers[0];
    zenoh_pico_subscription_release(stale_source);
    if (zenoh_pico_subscription_resolve(session, handles[0], &resolved) != AXOLOTY_ZENOH_INVALID_ARGUMENT) return 0;
    if (zenoh_pico_callback_claim(handles[0]) != 0) return 0;
    axoloty_zenoh_subscription_t *reused = NULL;
    if (zenoh_pico_subscription_reserve(session, &reused, &resolved) != AXOLOTY_ZENOH_OK) return 0;
    if (reused == handles[0]) return 0;
    if (zenoh_pico_subscription_resolve(session, handles[0], &resolved) != AXOLOTY_ZENOH_INVALID_ARGUMENT) return 0;
    zenoh_pico_subscription_release(resolved);

    // Closing a session releases every subscription it still holds.
    for (int index = 1; index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++index) {
        zenoh_pico_subscription_release(&session->subscribers[index]);
    }
    zenoh_pico_session_release(session);
    if (session->state != AXOLOTY_ZENOH_SESSION_CLOSED) return 0;
    if (zenoh_pico_subscription_reserve(session, &reused, &resolved) != AXOLOTY_ZENOH_NOT_OPEN) return 0;
    for (int index = 1; index < AXOLOTY_ZENOH_MAX_SESSIONS; ++index) {
        zenoh_pico_session_release(sessions[index]);
    }
    // A released slot is reusable.
    struct axoloty_zenoh_session *reused_session = zenoh_pico_session_reserve();
    if (!reused_session) return 0;
    zenoh_pico_session_release(reused_session);
    return 1;
}

// Pause two callbacks after admission. No scheduling assumptions or sleeps:
// the owner runs release, close and reopen before either callback resumes.
static int release_in_flight(void) {
    uint32_t before = carrier_diagnostics_get().deferred_releases;
    struct axoloty_zenoh_session *session = zenoh_pico_session_reserve();
    axoloty_zenoh_subscription_t *old, *other, *replacement;
    struct axoloty_zenoh_subscription *record, *next;
    if (!session || zenoh_pico_subscription_reserve(session, &old, &record) != AXOLOTY_ZENOH_OK) return 0;
    if (zenoh_pico_callback_claim(old) != record || zenoh_pico_callback_claim(old) != record) return 0;
    ZenohPicoQueue *queue = record->queue;
    zenoh_pico_subscription_release(record);
    if (record->queue != queue || zenoh_pico_callback_claim(old)) return 0;
    if (zenoh_pico_subscription_resolve(session, old, &next) != AXOLOTY_ZENOH_INVALID_ARGUMENT) return 0;
    zenoh_pico_session_release(session);
    if (zenoh_pico_session_reserve() != session || record->queue != queue) return 0;
    if (carrier_diagnostics_get().deferred_releases != before + 1u) return 0;
    zenoh_pico_callback_leave(record);
    if (zenoh_pico_subscription_reserve(session, &other, &next) != AXOLOTY_ZENOH_OK || next == record) return 0;
    if (!zenoh_pico_queue_admit(queue, "k", 1u, "v", 1u) || zenoh_pico_queue_depth(next->queue)) return 0;
    zenoh_pico_callback_leave(record);
    if (zenoh_pico_subscription_reserve(session, &replacement, &next) != AXOLOTY_ZENOH_OK || next != record) return 0;
    if (replacement == old || zenoh_pico_callback_claim(old) || zenoh_pico_queue_depth(next->queue)) return 0;
    deliver_frame(replacement);
    if (zenoh_pico_queue_depth(next->queue) != 1u) return 0;
    zenoh_pico_session_release(session);
    return !record->queue && carrier_diagnostics_get().deferred_releases == before + 1u;
}

static int queue_tests(void) {
    struct axoloty_zenoh_session *session = zenoh_pico_session_reserve();
    if (!session) return 0;
    axoloty_zenoh_subscription_t *handle = NULL;
    struct axoloty_zenoh_subscription *record = NULL;
    if (zenoh_pico_subscription_reserve(session, &handle, &record) != AXOLOTY_ZENOH_OK) return 0;
    ZenohPicoQueue *queue = record->queue;

    uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES];
    uint8_t payload[AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES];
    uint32_t key_length = 0;
    uint32_t payload_length = 0;

    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_QUEUE_EMPTY) {
        return 0;
    }
    if (zenoh_pico_queue_depth(queue) != 0) return 0;

    // A frame larger than the caller's output buffer is left queued.
    deliver_frame(handle);
    if (zenoh_pico_queue_depth(queue) != 1) return 0;
    if (zenoh_pico_queue_poll(queue, key, 1, &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_INVALID_ARGUMENT) {
        return 0;
    }
    if (zenoh_pico_queue_depth(queue) != 1) return 0;
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, 0, &payload_length) !=
        AXOLOTY_ZENOH_INVALID_ARGUMENT) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_OK) {
        return 0;
    }
    if (!frames_match(key, key_length, payload, payload_length)) return 0;
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_QUEUE_EMPTY) {
        return 0;
    }

    // A full queue drops the newest frame and counts the drop.
    for (int index = 0; index < ZENOH_PICO_QUEUE_CAPACITY; ++index) deliver_frame(handle);
    if (zenoh_pico_queue_depth(queue) != ZENOH_PICO_QUEUE_CAPACITY) return 0;
    deliver_frame(handle);
    if (zenoh_pico_queue_depth(queue) != ZENOH_PICO_QUEUE_CAPACITY) return 0;
    if (zenoh_pico_queue_dropped(queue) != 1) return 0;

    // The queued frames are delivered in order, and only then is the pending
    // full-queue drop reported once.
    for (int index = 0; index < ZENOH_PICO_QUEUE_CAPACITY; ++index) {
        if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
            AXOLOTY_ZENOH_OK) {
            return 0;
        }
        if (!frames_match(key, key_length, payload, payload_length)) return 0;
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_QUEUE_FULL) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_QUEUE_EMPTY) {
        return 0;
    }
    if (zenoh_pico_queue_dropped(queue) != 1) return 0;

    // A frame the bounded-sample guard rejected is counted and never truncated.
    (void)zenoh_pico_queue_admit(queue, sample_key, (uint32_t)strlen(sample_key), sample_payload,
                                 (uint32_t)AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES + 1u);
    (void)zenoh_pico_queue_admit(queue, sample_key, 0u, sample_payload, 0u);
    if (zenoh_pico_queue_oversized(queue) != 2) return 0;
    if (zenoh_pico_queue_depth(queue) != 0) return 0;
    // Each rejected frame is reported.
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_FRAME_TOO_LARGE) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_FRAME_TOO_LARGE) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_QUEUE_EMPTY) {
        return 0;
    }
    if (zenoh_pico_queue_oversized(queue) != 2) return 0;

    // A full-queue notification is reported before an oversized one while both
    // are pending, and both counters stay cumulative.
    for (int index = 0; index < ZENOH_PICO_QUEUE_CAPACITY; ++index) deliver_frame(handle);
    deliver_frame(handle);
    zenoh_pico_queue_note_oversized(queue);
    for (int index = 0; index < ZENOH_PICO_QUEUE_CAPACITY; ++index) {
        if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
            AXOLOTY_ZENOH_OK) {
            return 0;
        }
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_QUEUE_FULL) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
        AXOLOTY_ZENOH_FRAME_TOO_LARGE) {
        return 0;
    }
    if (zenoh_pico_queue_dropped(queue) != 2 || zenoh_pico_queue_oversized(queue) != 3) return 0;

    // Each damaged frame is reported once, after the frames that are queued and
    // after an oversized one.
    zenoh_pico_queue_note_damaged(queue);
    zenoh_pico_queue_note_damaged(queue);
    zenoh_pico_queue_note_oversized(queue);
    deliver_frame(handle);
    static const axoloty_zenoh_result_t after_damage[] = {
        AXOLOTY_ZENOH_OK, AXOLOTY_ZENOH_FRAME_TOO_LARGE, AXOLOTY_ZENOH_DAMAGED_FRAME, AXOLOTY_ZENOH_DAMAGED_FRAME,
        AXOLOTY_ZENOH_QUEUE_EMPTY};
    for (size_t index = 0; index < sizeof(after_damage) / sizeof(after_damage[0]); ++index) {
        if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
            after_damage[index]) {
            return 0;
        }
    }

    // A foreign encoding is counted and reported once for each frame, after the
    // frames that are queued.
    zenoh_pico_queue_note_unsupported_encoding(queue);
    deliver_frame(handle);
    zenoh_pico_queue_note_unsupported_encoding(queue);
    if (zenoh_pico_queue_unsupported_encodings(queue) != 2) return 0;
    static const axoloty_zenoh_result_t after_foreign[] = {
        AXOLOTY_ZENOH_OK, AXOLOTY_ZENOH_UNSUPPORTED_ENCODING, AXOLOTY_ZENOH_UNSUPPORTED_ENCODING,
        AXOLOTY_ZENOH_QUEUE_EMPTY};
    for (size_t index = 0; index < sizeof(after_foreign) / sizeof(after_foreign[0]); ++index) {
        if (zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload, sizeof(payload), &payload_length) !=
            after_foreign[index]) {
            return 0;
        }
    }

    // A callback from a removed declaration copies nothing, and removal waits
    // for the claims that are in flight.
    zenoh_pico_subscription_deactivate(record);
    if (zenoh_pico_callback_claim(handle) != 0) return 0;
    deliver_frame(handle);
    if (zenoh_pico_queue_depth(queue) != 0) return 0;

    zenoh_pico_subscription_release(record);
    zenoh_pico_session_release(session);
    return 1;
}

// One step of a gap test: `K` keeps a frame, `D` drops one, `F` polls a frame,
// `R` polls the report of a full queue, and `E` polls nothing. Kept frames are
// numbered, and polled in that order.
static int runs(ZenohPicoQueue *queue, const char *steps) {
    static uint8_t key[AXOLOTY_ZENOH_MAX_KEY_BYTES], payload[AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES];
    uint32_t key_length = 0, payload_length = 0;
    uint8_t next_in = 0, next_out = 0;
    for (; *steps; ++steps) {
        if (*steps == 'K' || *steps == 'D') {
            if (zenoh_pico_queue_admit(queue, "k", 1u, &next_in, 1u) != (*steps == 'K')) return 0;
            if (*steps == 'K') ++next_in;
            continue;
        }
        axoloty_zenoh_result_t result = zenoh_pico_queue_poll(queue, key, sizeof(key), &key_length, payload,
                                                              sizeof(payload), &payload_length);
        axoloty_zenoh_result_t expected = *steps == 'F' ? AXOLOTY_ZENOH_OK
                                          : *steps == 'R' ? AXOLOTY_ZENOH_QUEUE_FULL : AXOLOTY_ZENOH_QUEUE_EMPTY;
        if (result != expected) return 0;
        if (result == AXOLOTY_ZENOH_OK && payload[0] != next_out++) return 0;
    }
    return 1;
}

// A full queue is reported after every frame from before the first drop, and
// before any later frame, also when the queue is never empty.
static int gap_tests(void) {
    static const char *const sequences[] = {
        "KKKKDFFFFRE",         // drained
        "KKKKDFKFFFRFE",       // a later frame waits behind the report
        "KKKKDDDFKFFFRFE",     // one report for all drops
        "KKKKDFKDFKDFFRFRFRE", // one report for each gap
        "KKKKDFFFFRKKKKDFFFFRE",   // a second gap after the first report
        "KKKKDFFKKDFFRFFRE",   // both gaps keep their places
        "KKKKDFKFFFRKKKDFFFFRE",   // a new gap while a later frame is queued
    };
    // Positions have 31 bits and run freely, so start some runs just before they
    // wrap.
    static const uint32_t starts[] = {0u, 1u, 0x7FFFFFFBu, 0x7FFFFFFCu, 0x7FFFFFFFu};
    struct axoloty_zenoh_session *session = zenoh_pico_session_reserve();
    if (!session) return 0;
    uint32_t total = carrier_diagnostics_get_metric(CARRIER_METRIC_FRAMES_DROPPED);
    for (size_t start = 0; start < sizeof(starts) / sizeof(starts[0]); ++start) {
        for (size_t index = 0; index < sizeof(sequences) / sizeof(sequences[0]); ++index) {
            axoloty_zenoh_subscription_t *handle = NULL;
            struct axoloty_zenoh_subscription *record = NULL;
            if (zenoh_pico_subscription_reserve(session, &handle, &record) != AXOLOTY_ZENOH_OK) return 0;
            record->queue->read_index = starts[start];
            record->queue->write_state = starts[start] << 1;
            if (!runs(record->queue, sequences[index])) return 0;
            for (const char *step = sequences[index]; *step; ++step) {
                if (*step == 'D') ++total;
            }
            zenoh_pico_subscription_release(record);
            if (carrier_diagnostics_get_metric(CARRIER_METRIC_FRAMES_DROPPED) != total) return 0;
        }
    }
    zenoh_pico_session_release(session);
    return 1;
}

// The queue holds frames at the composed bounds, and a frame beyond them is
// dropped, counted, and reported, without blocking the frames around it.
static int bounds_tests(void) {
    // The storage is sized to the composed bounds, not to the facade's own.
    _Static_assert(sizeof(((ZenohPicoFrame *)0)->key) == AXOLOTY_CARRIER_MAX_TOPIC_BYTES,
                   "queue frame key storage follows the composed topic bound");
    _Static_assert(sizeof(((ZenohPicoFrame *)0)->payload) == AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES,
                   "queue frame payload storage follows the composed payload bound");
    // The queue is one heap block per subscription. Its length is firmware's, so
    // a longer queue in Core's facade header must not grow it.
    _Static_assert(sizeof(((ZenohPicoQueue *)0)->frames) == 4 * sizeof(ZenohPicoFrame),
                   "the queue holds four frames");

    struct axoloty_zenoh_session *session = zenoh_pico_session_reserve();
    if (!session) return 0;
    axoloty_zenoh_subscription_t *handle = NULL;
    struct axoloty_zenoh_subscription *record = NULL;
    if (zenoh_pico_subscription_reserve(session, &handle, &record) != AXOLOTY_ZENOH_OK) return 0;
    ZenohPicoQueue *queue = record->queue;

    static uint8_t bound_key[AXOLOTY_CARRIER_MAX_TOPIC_BYTES + 1];
    static uint8_t bound_payload[AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES + 1];
    for (size_t index = 0; index < sizeof(bound_key); ++index) bound_key[index] = (uint8_t)(1u + index % 250u);
    for (size_t index = 0; index < sizeof(bound_payload); ++index) bound_payload[index] = (uint8_t)(index * 7u);

    static uint8_t out_key[AXOLOTY_CARRIER_MAX_TOPIC_BYTES];
    static uint8_t out_payload[AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES];
    uint32_t out_key_length = 0;
    uint32_t out_payload_length = 0;

    // A frame exactly at both bounds is admitted and polled back intact through
    // buffers of exactly the bounds.
    if (!zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES, bound_payload,
                                AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES)) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_OK) {
        return 0;
    }
    if (out_key_length != AXOLOTY_CARRIER_MAX_TOPIC_BYTES || out_payload_length != AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES) {
        return 0;
    }
    if (memcmp(out_key, bound_key, out_key_length) != 0 || memcmp(out_payload, bound_payload, out_payload_length) != 0) {
        return 0;
    }
    if (zenoh_pico_queue_oversized(queue) != 0) return 0;

    // A frame with an empty payload at the key bound is legal.
    if (!zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES, NULL, 0u)) return 0;
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_OK || out_payload_length != 0u) {
        return 0;
    }

    // One byte over the key bound, and one byte over the payload bound, are
    // dropped and counted, never truncated. A frame at the bounds, queued
    // before and after them, is delivered in order, and one notification for
    // each of them follows.
    if (!zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES, bound_payload, 4u)) return 0;
    if (zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES + 1u, bound_payload, 4u)) return 0;
    if (zenoh_pico_queue_admit(queue, bound_key, 4u, bound_payload, AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES + 1u)) return 0;
    if (!zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES, bound_payload,
                                AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES)) {
        return 0;
    }
    if (zenoh_pico_queue_oversized(queue) != 2) return 0;
    if (zenoh_pico_queue_depth(queue) != 2) return 0;
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_OK || out_payload_length != 4u) {
        return 0;
    }
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_OK ||
        out_payload_length != AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES) {
        return 0;
    }
    for (int report = 0; report < 2; ++report) {
        if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                                  &out_payload_length) != AXOLOTY_ZENOH_FRAME_TOO_LARGE) {
            return 0;
        }
    }
    // Each rejected frame is reported once, and the queue carries on.
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_QUEUE_EMPTY) {
        return 0;
    }
    if (!zenoh_pico_queue_admit(queue, bound_key, 4u, bound_payload, 4u)) return 0;
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_OK) {
        return 0;
    }
    if (zenoh_pico_queue_oversized(queue) != 2 || zenoh_pico_queue_dropped(queue) != 0) return 0;

    // Four frames at the bounds fill the queue; the next is a counted drop and
    // the four already queued are intact.
    for (uint32_t index = 0; index < ZENOH_PICO_QUEUE_CAPACITY; ++index) {
        bound_payload[0] = (uint8_t)(0xA0u + index);
        if (!zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES, bound_payload,
                                    AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES)) {
            return 0;
        }
    }
    if (zenoh_pico_queue_admit(queue, bound_key, AXOLOTY_CARRIER_MAX_TOPIC_BYTES, bound_payload,
                               AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES)) {
        return 0;
    }
    for (uint32_t index = 0; index < ZENOH_PICO_QUEUE_CAPACITY; ++index) {
        if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                                  &out_payload_length) != AXOLOTY_ZENOH_OK || out_payload[0] != (uint8_t)(0xA0u + index)) {
            return 0;
        }
    }
    if (zenoh_pico_queue_poll(queue, out_key, sizeof(out_key), &out_key_length, out_payload, sizeof(out_payload),
                              &out_payload_length) != AXOLOTY_ZENOH_QUEUE_FULL) {
        return 0;
    }
    if (zenoh_pico_queue_dropped(queue) != 1) return 0;

    zenoh_pico_subscription_release(record);
    zenoh_pico_session_release(session);
    return 1;
}

int host_zenoh_queue_tests(void) {
    return registry_tests() && release_in_flight() && queue_tests() && gap_tests() && bounds_tests();
}
