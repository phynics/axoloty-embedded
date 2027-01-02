// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// One lock for everything that uses or replaces a session's transport (#218).
//
// zenoh-pico's background executor clears a failed transport, opens a new one
// and replays the cached declarations. zenoh-pico 1.10.2 holds the session's
// recursive _mutex_transport for only part of that, and its own API calls do
// not take it. The redirects in transport_lock.cmake close both gaps.
//
// Lock order, outermost first:
//   1. the background executor's _mutex
//   2. the session's _mutex_transport, which is the lock below
//   3. the transport's _mutex_tx and _mutex_peer, and the session's _mutex_inner
//
// The executor holds 1 whenever a task runs, and a subscriber callback is part
// of a task. So the holder of 2 must not wait for 1 or for a callback. Never
// call z_close or z_undeclare_subscriber, or drop a session or a subscriber,
// while you hold it. Those calls take it themselves around the part that needs it.
#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "zenoh-pico.h"

// Takes the lock, or returns false when another task still holds it after
// `wait_ms`. Zero tries once and never waits. The lock is recursive.
//
// The executor holds the lock for a whole reopen attempt, connect included.
// Even one handshake can take several seconds, so a caller that must not stall
// passes a short wait and treats false as "no router is connected".
bool axoloty_transport_lock_within(const z_loaned_session_t *session, uint32_t wait_ms);
void axoloty_transport_unlock(const z_loaned_session_t *session);

// Counts the reopen attempts that ended with an open link and every cached
// declaration replayed (#239). The first open of a session does not count.
// The counter is one for the image, as the carrier has one session. Compare for
// inequality, because it can wrap.
uint32_t axoloty_transport_reconnect_generation(void);

// Whether a reopen attempt is running now. It holds the lock from the open to
// the end of the replay or of its cleanup, so a caller that finds the lock busy
// can tell that attempt from another holder. It never blocks.
bool axoloty_transport_reopening(void);

// Whether zenoh-pico's reopen attempts for this session ended without a link:
// an attempt returned "ready" and the transport was not open. zenoh-pico does
// that for an open error that it does not retry, and nothing reopens the link
// afterwards. The session stays allocated until its owner closes it. Neither
// call blocks. Call `forget_end` before the close, because a later session can
// have the same address.
bool axoloty_transport_ended(const z_loaned_session_t *session);
void axoloty_transport_forget_end(const z_loaned_session_t *session);

// Stream retirement (#239). A stream link that may hold part of a batch takes
// no further write: no publish, no keep-alive and no close message. The bytes of
// a later write would complete the unfinished length-prefixed batch with
// unrelated data. zenoh-pico's keep-alive task then fails, frees the link, and
// a reopen attempt makes a new stream and replays the declarations.
//
// A write retires its stream when it is short, when it fails after the same
// batch or the same watched call had bytes accepted, and when it fails with
// anything but would-block: lwIP can report an error after it copied bytes.
// The mark is set in the write call, under the transport's send lock, so it
// is in place before the caller can release the transport lock.
typedef enum {
    AXOLOTY_STREAM_UNTOUCHED, // no write was attempted
    AXOLOTY_STREAM_WRITTEN,   // every attempted batch was written whole
    AXOLOTY_STREAM_BLOCKED,   // a write would block and no byte was accepted
    AXOLOTY_STREAM_RETIRED,   // a batch may be partly submitted; the stream is retired
    AXOLOTY_STREAM_UNWATCHED  // no watch slot was free; nothing is known
} axoloty_stream_write_t;

// Watches the stream writes of the calling task, from `watch` to `watched`.
// The caller holds the transport lock for the whole interval.
void axoloty_stream_watch(void);
axoloty_stream_write_t axoloty_stream_watched(void);

// Whether the session's current link is retired. The caller holds the
// transport lock.
bool axoloty_stream_retired(const z_loaned_session_t *session);

// Whether the session has an open unicast transport with a link that is not
// retired. The caller holds the transport lock.
bool axoloty_stream_usable(const z_loaned_session_t *session);

// The mark on one link, for a writer that holds the transport's send lock.
// Both are one atomic word, so they need no other lock.
bool axoloty_stream_link_retired(const _z_link_t *link);
void axoloty_stream_retire(_z_link_t *link);

#ifdef AXOLOTY_BACKGROUND_PUBLISH
// A worker must discard offers queued before or during a reopen attempt.
unsigned axoloty_transport_generation(void);
#endif
