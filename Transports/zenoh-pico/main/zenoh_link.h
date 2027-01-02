// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_LINK_H
#define AXOLOTY_ZENOH_LINK_H

#include <stdbool.h>
#include <stdint.h>

// What the backend learned in its last router count and its last publish
// (#239). Core owns the facade's signatures and result codes, and they have no
// room for these facts. The backend notes them here, and the carrier reads
// them after the facade call returns.
//
// One application task makes every carrier call, so one record is enough. The
// fields are atomic, so a read on another task cannot tear. In the experimental
// background mode the worker publishes only while the table refuses every
// synchronous publish, so it cannot replace a record that the application
// still has to read.
//
// No Zenoh type and no SDK type appears here. The host fake notes the same
// facts, so the carrier runs unchanged over it.

typedef enum {
    ZENOH_LINK_UNOBSERVED = 0, // the lock was busy or the count failed: no fact
    ZENOH_LINK_UP,             // a router link is open and accepted a keep-alive
    ZENOH_LINK_DOWN            // the session is open without a usable router link
} ZenohLinkObservation;

// Notes the result of one router count. The backend calls this.
void zenoh_link_note(ZenohLinkObservation observation);
// Returns the noted result and clears it. The carrier calls `zenoh_link_forget`
// before the count, so a count that never reached the backend reads as no fact.
void zenoh_link_forget(void);
ZenohLinkObservation zenoh_link_taken(void);

// The number of reconnects that finished their declaration replay. The backend
// defines this. It never blocks.
uint32_t zenoh_link_generation(void);

// Whether the backend's reconnect attempts ended without a link, so that no
// reconnect follows until the session is closed and opened again. The backend
// defines this. It never blocks.
bool zenoh_link_ended(void);

typedef enum {
    ZENOH_PUBLISH_UNKNOWN = 0, // the backend named no cause, or noted nothing
    ZENOH_PUBLISH_BUSY,        // the transport lock or the worker slot was taken
    ZENOH_PUBLISH_OFFLINE,     // no open link, or the stream is retired
    ZENOH_PUBLISH_INVALID_KEY, // zenoh-pico refused the key
    ZENOH_PUBLISH_RESOURCES,   // an allocation failed before the send
    ZENOH_PUBLISH_TRANSPORT    // the write failed
} ZenohPublishCause;

// Notes why a publish failed, and whether bytes may have left. The backend
// calls this before it returns an error.
void zenoh_publish_note(ZenohPublishCause cause, bool maybe_submitted);
// The carrier calls this before the publish. A call that then notes nothing
// reads as an unknown cause with a possible submission.
void zenoh_publish_forget(void);
ZenohPublishCause zenoh_publish_cause(void);
bool zenoh_publish_maybe_submitted(void);

#endif
