// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_PICO_QUEUE_H
#define AXOLOTY_ZENOH_PICO_QUEUE_H

// Bounded receive state for the `zenoh-pico` backend of the Axoloty Zenoh
// facade.
//
// This module owns the parts of the facade that are pure carrier mechanics: the
// fixed session and subscriber registries, the per-subscription bounded receive
// queue, the drop counters, and the generation token that rejects a callback
// that arrives after its subscriber was removed. It includes no Zenoh header
// and no SDK header, so the host seam can exercise the bounds and the counters
// with no board, no zenoh-pico, and no ESP-IDF.
//
// The `axoloty_zenoh_*` entry points live in `zenoh_pico_facade.c`, which
// translates Zenoh calls into calls on this state. Every result code and bound
// here is the Core-owned facade contract in `axoloty_zenoh.h`; nothing is
// restated. The queue length is firmware's own, from `zenoh_carrier_bounds.h`.

#include <stdint.h>

#include "axoloty_zenoh.h"
#include "zenoh_carrier_bounds.h"

// The facade bounds are Core's. The composed bounds may be smaller, never larger.
#if AXOLOTY_CARRIER_MAX_TOPIC_BYTES > AXOLOTY_ZENOH_MAX_KEY_BYTES
#error "the composed topic bound exceeds the Zenoh facade key bound"
#endif
#if AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES > AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES
#error "the composed payload bound exceeds the Zenoh facade payload bound"
#endif

/// One bounded inbound frame, sized to the composed key and payload bounds.
///
/// A frame beyond them is dropped and counted as oversized, never truncated.
///
/// `published` is the per-slot publication state: 0 for a slot that is free or
/// is being filled, else one of the two values below. A producer claims a write
/// position, fills the slot, and then publishes it; the consumer reads only
/// published slots and clears the state as it releases them. No lock is
/// involved, and two producers never share a slot because a position is
/// claimed with one compare-and-swap.
typedef struct {
    uint32_t key_length;
    uint32_t payload_length;
    uint32_t published;
    uint8_t key[AXOLOTY_CARRIER_MAX_TOPIC_BYTES];
    uint8_t payload[AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES];
} ZenohPicoFrame;

/// A published frame.
#define ZENOH_PICO_FRAME_READY 1u
/// A published frame with a gap before it whose report was not polled yet.
#define ZENOH_PICO_FRAME_READY_AFTER_GAP 2u

/// One subscription's bounded receive queue and its cumulative counters.
///
/// The counters are cumulative for the lifetime of the queue. The report fields
/// carry the pending poll notifications: one for each oversized frame, each
/// damaged frame and each foreign encoding.
///
/// `write_state` holds the next write position in its upper 31 bits. Its lowest
/// bit is set while a full queue has dropped frames since the frame before that
/// position. The bit and the position are one word on purpose: a producer can
/// set the bit only at the position for which it found the queue full, and the
/// producer that claims the position takes the bit into its frame. So a gap is
/// always reported at its place, however many producers there are and wherever
/// they are preempted. `read_index` is a 31-bit position too.
///
/// One report covers the drops at one place until it is taken. A drop that marks
/// its gap after that has its own report, although it is at the same place. While the
/// queue stays full, the consumer gets at least one frame between two reports, so
/// a flood cannot keep it busy with reports alone.
typedef struct {
    uint32_t read_index;
    uint32_t write_state;
    uint32_t dropped;
    uint32_t oversized;
    uint32_t unsupported_encodings;
    uint32_t report_oversized;
    uint32_t report_damaged;
    uint32_t report_unsupported_encodings;
    uint32_t session_index;
    uint32_t subscriber_index;
    uint32_t generation;
    ZenohPicoFrame frames[ZENOH_PICO_QUEUE_CAPACITY];
} ZenohPicoQueue;

/// One subscriber slot of one session.
///
/// A slot is static storage, so its address is never a Zenoh or queue pointer:
/// the opaque handle the facade hands out encodes the session, the slot, and
/// the generation instead of addressing this record.
struct axoloty_zenoh_subscription {
    ZenohPicoQueue *queue;
    uint32_t generation;
    uint32_t active;
    uint32_t in_flight;
    uint32_t session_index;
    uint32_t subscriber_index;
};

/// One fixed session slot.
struct axoloty_zenoh_session {
    uint32_t state;
    uint32_t session_index;
    struct axoloty_zenoh_subscription subscribers[AXOLOTY_ZENOH_MAX_SUBSCRIBERS];
};

/// Returns the registry index of a session handle, or -1 when the pointer does
/// not address one of this process's fixed session slots.
int zenoh_pico_session_index(const axoloty_zenoh_session_t *session);

/// Returns the fixed slot for a registry index, or NULL when out of range.
struct axoloty_zenoh_session *zenoh_pico_session_at(int index);

/// Returns one fixed subscriber slot of a session, or NULL when out of range.
///
/// The slot is only live while it holds a queue; a caller that walks the slots
/// must check that, which `zenoh_pico_subscription_resolve` does for a handle.
struct axoloty_zenoh_subscription *zenoh_pico_session_subscriber(const axoloty_zenoh_session_t *session,
                                                                  int subscriber_index);

/// Marks a free session slot open and returns it, or returns NULL when every
/// slot is occupied.
struct axoloty_zenoh_session *zenoh_pico_session_reserve(void);

/// Returns a session slot to the free pool after its subscribers were removed.
void zenoh_pico_session_release(struct axoloty_zenoh_session *session);

/// Reserves one free subscriber slot of a session, bumps its generation, and
/// hands out the generation-guarded handle for it.
///
/// Returns `AXOLOTY_ZENOH_CAPACITY_EXCEEDED` without changing any occupied
/// slot, and `AXOLOTY_ZENOH_NOT_OPEN` for a session that is not open. The
/// reserved record is handed back as well, because the backend needs its queue
/// and its slot index to declare the Zenoh subscriber.
axoloty_zenoh_result_t zenoh_pico_subscription_reserve(const axoloty_zenoh_session_t *session,
                                                       axoloty_zenoh_subscription_t **out_subscription,
                                                       struct axoloty_zenoh_subscription **out_record);

/// Deactivates a subscriber slot so a callback that was already in flight, or
/// one that Zenoh still has queued, can no longer copy into the queue.
///
/// A backend calls this before it undeclares the Zenoh subscriber, so no
/// callback can start copying after the undeclare returns.
void zenoh_pico_subscription_deactivate(struct axoloty_zenoh_subscription *record);

/// Deactivates a subscriber slot, waits for the callbacks already copying, and
/// releases its queue.
///
/// The generation is left as it is: the slot is inactive, so a stale handle is
/// already rejected, and the next reservation bumps the generation again.
void zenoh_pico_subscription_release(struct axoloty_zenoh_subscription *record);

/// Resolves a subscription handle against a session.
///
/// Returns `AXOLOTY_ZENOH_INVALID_ARGUMENT` for a null, foreign, stale, or
/// already removed handle, and `AXOLOTY_ZENOH_NOT_OPEN` for a closed session.
axoloty_zenoh_result_t zenoh_pico_subscription_resolve(const axoloty_zenoh_session_t *session,
                                                       const axoloty_zenoh_subscription_t *subscription,
                                                       struct axoloty_zenoh_subscription **out_record);

/// Claims a callback invocation for the declaration it was registered for.
///
/// Returns 1 when the callback may copy a frame and must afterwards call
/// `zenoh_pico_callback_leave`, and 0 when the callback belongs to a removed or
/// replaced declaration. The claim is taken before any Zenoh memory is read, so
/// a removed subscriber can wait for it before its queue is released.
int zenoh_pico_callback_claim(struct axoloty_zenoh_subscription *record, uint32_t generation);

/// Releases a claim taken by `zenoh_pico_callback_claim`.
void zenoh_pico_callback_leave(struct axoloty_zenoh_subscription *record);

/// Waits, with a bounded spin, for the callbacks that are copying a frame.
void zenoh_pico_callback_drain(struct axoloty_zenoh_subscription *record);

/// Copies one validated frame into the queue, dropping the newest frame and
/// counting the drop when the queue is full.
int zenoh_pico_queue_admit(ZenohPicoQueue *queue,
                           const void *key, uint32_t key_length,
                           const void *payload, uint32_t payload_length);

/// Counts one frame that the bounded-sample guard rejected and queues its
/// oversized-frame notification.
void zenoh_pico_queue_note_oversized(ZenohPicoQueue *queue);

/// Queues the notification for one frame that was dropped because its checksum
/// did not match.
void zenoh_pico_queue_note_damaged(ZenohPicoQueue *queue);

/// Counts one frame whose advisory encoding is not `application/cbor` and
/// queues its notification. The frame itself is admitted like any other.
void zenoh_pico_queue_note_unsupported_encoding(ZenohPicoQueue *queue);

/// Copies the oldest complete frame into caller storage, or returns the next
/// notification.
///
/// `AXOLOTY_ZENOH_QUEUE_FULL` comes at the place of the gap: after every frame
/// queued before the first drop, and before any later one. The others come when
/// no frame is queued.
axoloty_zenoh_result_t zenoh_pico_queue_poll(ZenohPicoQueue *queue,
                                             uint8_t *key, uint32_t key_capacity, uint32_t *out_key_length,
                                             uint8_t *payload, uint32_t payload_capacity,
                                             uint32_t *out_payload_length);

/// Counts the consecutive published frames the sole consumer can poll now.
/// A gap notification may precede a frame and does not itself count as one.
uint32_t zenoh_pico_queue_depth(const ZenohPicoQueue *queue);

/// Reads the cumulative full-queue drop count.
uint32_t zenoh_pico_queue_dropped(const ZenohPicoQueue *queue);

/// Reads the cumulative oversized-frame count.
uint32_t zenoh_pico_queue_oversized(const ZenohPicoQueue *queue);

/// Reads the cumulative count of frames with a foreign encoding.
uint32_t zenoh_pico_queue_unsupported_encodings(const ZenohPicoQueue *queue);

#endif
