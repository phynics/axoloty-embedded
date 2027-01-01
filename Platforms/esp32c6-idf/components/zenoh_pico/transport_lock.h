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

#ifdef AXOLOTY_BACKGROUND_PUBLISH
// A worker must discard offers queued before or during a reopen attempt.
unsigned axoloty_transport_generation(void);
#endif
