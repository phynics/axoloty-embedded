// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// `zenoh-pico` backend of the Axoloty Zenoh facade.
//
// This file implements the Core-owned `axoloty_zenoh_*` ABI declared in
// `axoloty_zenoh.h` on top of the pinned `zenoh-pico`. It is carrier mechanics
// only: it moves bounded bytes between the facade contract and Zenoh, and it
// decides nothing about what a key means.
//
// Two rules shape the whole file. No Zenoh-owned or Zenoh-loaned type crosses
// the ABI, and no caller or Zenoh pointer is ever retained: every borrowed
// buffer is copied into Zenoh-owned or facade-owned storage and consumed before
// the call returns. The bounded receive queue, its counters, and the session
// and subscriber registries live in `zenoh_pico_queue.c`, which includes no
// Zenoh and no SDK header so the host seam can check them without a board.
//
// A Zenoh callback runs on a Zenoh task. It claims its generation, copies one
// bounded frame into facade-owned storage, and returns. It never calls Swift
// or keeps Zenoh memory. Converting a nonempty payload allocates.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "esp_timer.h"
#include "zenoh-pico.h"
// Internal: the public zp_send_keep_alive exists only when
// Z_FEATURE_MULTI_THREAD is 0. See axoloty_zenoh_connected_router_count.
#include "zenoh-pico/net/session.h"

#include "axoloty_zenoh.h"
#include "carrier_diagnostics.h"
#include "transport_lock.h"
#include "tcp_deadline.h"
#include "zenoh_checksum.h"
#include "zenoh_link.h"
#include "zenoh_pico_queue.h"
#include "zenoh_sample_validation.h"
#ifdef AXOLOTY_TRY_PUBLISH
#include "zenoh_publish.h"
#endif

_Static_assert(AXOLOTY_TCP_OPEN_SLOTS == AXOLOTY_ZENOH_MAX_SESSIONS, "one TCP open per session");

// How long a publish or a router count waits for the transport lock. A reopen
// attempt can hold it for many seconds, and the caller is the application's only
// task, so both give up after this and report the lost link. The wait covers the
// executor's other use of the lock, which is to free a dead link's memory. The
// two waits together stay at a tenth of the 1,000 ms report gap limit (#107).
#define ZENOH_PICO_TRANSPORT_WAIT_MS 50u

#define ZENOH_PICO_MAX_ENDPOINT_TEXT (AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES + 1u)

static z_owned_session_t zenoh_pico_open_sessions[AXOLOTY_ZENOH_MAX_SESSIONS];
static z_owned_subscriber_t
    zenoh_pico_declared_subscribers[AXOLOTY_ZENOH_MAX_SESSIONS][AXOLOTY_ZENOH_MAX_SUBSCRIBERS];

// zenoh-pico declares the part of a subscribed key before its first wildcard to
// the router under a numeric id, and forgets the id when the last subscriber
// that uses it goes. The router sends that id until it has read the undeclare.
// A frame that it sends in between fails with _Z_ERR_KEYEXPR_UNKNOWN: the frame
// is lost to every other subscriber, and zenoh-pico closes and reopens the link.
//
// So the backend holds each prefix declared after the last unsubscribe. The
// table has room for every live subscriber and as many idle prefixes. Only a
// session that goes beyond that undeclares one, the one idle for longest.
#define ZENOH_PICO_MAX_HELD_PREFIXES (2 * AXOLOTY_ZENOH_MAX_SUBSCRIBERS)

typedef struct {
    z_owned_keyexpr_t declared;
    uint32_t users;
    uint32_t idle_since;
} ZenohPicoHeldPrefix;

typedef struct {
    ZenohPicoHeldPrefix prefixes[ZENOH_PICO_MAX_HELD_PREFIXES];
    ZenohPicoHeldPrefix *used_by[AXOLOTY_ZENOH_MAX_SUBSCRIBERS];
    uint32_t releases;
} ZenohPicoHeldPrefixes;

// Allocated while the session is open.
static ZenohPicoHeldPrefixes *zenoh_pico_held_prefixes[AXOLOTY_ZENOH_MAX_SESSIONS];

// An endpoint is configuration, not a routing key. It is validated before any
// Zenoh call so a malformed one never reaches the protocol. A zero-length
// endpoint carries no bytes, so its pointer is not read.
static bool endpoint_is_valid(const axoloty_zenoh_config_t *config) {
    if (config->connect_endpoint_length > AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES) return false;
    if (config->connect_endpoint_length == 0u) return true;
    if (!config->connect_endpoint) return false;
    for (uint32_t index = 0; index < config->connect_endpoint_length; ++index) {
        uint8_t byte = config->connect_endpoint[index];
        // Printable ASCII without a space, and neither a quote nor a backslash,
        // which the JSON5 configuration value cannot carry unescaped.
        if (byte <= 0x20u || byte > 0x7Eu || byte == '"' || byte == '\\') return false;
    }
    return true;
}

static uint32_t milliseconds_since(int64_t start) {
    return (uint32_t)((esp_timer_get_time() - start) / 1000);
}

static const z_loaned_session_t *session_loan(int session_index) {
    return z_loan(zenoh_pico_open_sessions[session_index]);
}

// Closing a session is the one Zenoh call that takes its loan mutably.
static z_loaned_session_t *session_loan_mutable(int session_index) {
    return z_loan_mut(zenoh_pico_open_sessions[session_index]);
}

// Zenoh invokes this count-only callback once per connected router and never
// concurrently, so a plain counter is enough.
static void count_connected_router(const z_id_t *zid, void *context) {
    (void)zid;
    if (context) ++*(uint32_t *)context;
}

// Whether the sample's checksum matches, or it has none that has to. The
// attachment is read in place, piece by piece. A sample without an attachment has
// no piece. An empty attachment that arrives over a link is not that: zenoh-pico's
// decoder (_z_push_body_decode_extensions) stores every attachment as exactly one
// piece, whatever its length, so an empty one reaches the check. Only a sample
// that zenoh-pico delivers inside its own session could lose that difference, and
// that delivery (Z_FEATURE_LOCAL_SUBSCRIBER) is off.
static bool sample_is_intact(const z_loaned_sample_t *sample, const void *key, size_t key_length,
                             const void *payload, size_t payload_length) {
    z_bytes_slice_iterator_t pieces = z_bytes_get_slice_iterator(z_sample_attachment(sample));
    z_view_slice_t piece;
    if (!z_bytes_slice_iterator_next(&pieces, &piece)) return true;
    ZenohChecksumCheck check;
    zenoh_checksum_begin(&check, key, key_length, payload, payload_length);
    do {
        const z_loaned_slice_t *bytes = z_view_slice_loan(&piece);
        zenoh_checksum_add(&check, z_slice_data(bytes), z_slice_len(bytes));
    } while (z_bytes_slice_iterator_next(&pieces, &piece));
    return zenoh_checksum_accepts(&check, key, key_length);
}

// One bounded inbound sample. The sample is borrowed for the duration of this
// call: the key is read through a view, the payload is copied into a Zenoh-owned
// string, and both are copied into facade-owned queue storage or dropped.
static void receive_sample(z_loaned_sample_t *sample, void *context) {
    if (!sample) return;
    struct axoloty_zenoh_subscription *record = zenoh_pico_callback_claim(context);
    if (!record) return;
    ZenohPicoQueue *queue = record->queue;

    z_view_string_t key_view;
    const void *key = NULL;
    size_t key_length = 0;
    if (z_keyexpr_as_view_string(z_sample_keyexpr(sample), &key_view) == 0) {
        const z_loaned_string_t *key_string = z_view_string_loan(&key_view);
        key = (const void *)z_string_data(key_string);
        key_length = z_string_len(key_string);
    }

    const z_loaned_bytes_t *bytes = z_sample_payload(sample);
    const size_t payload_length = z_bytes_len(bytes);
    z_owned_string_t payload_string;
    const void *payload = NULL;
    bool payload_copied = false;
    if (!axoloty_zenoh_sample_fits(key, key_length, payload_length)) {
        zenoh_pico_queue_note_oversized(queue);
        goto done;
    }
    // Only the original loan can establish that the payload was empty.
    // A local conversion error says nothing about its checksum or encoding.
    if (payload_length != 0u) {
        if (z_bytes_to_string(bytes, &payload_string) != 0) {
            (void)carrier_diagnostics_add(CARRIER_METRIC_CONVERSION_FAILURES, 1u);
            goto done;
        }
        payload_copied = true;
        const z_loaned_string_t *view = z_string_loan(&payload_string);
        payload = z_string_data(view);
        if (!payload || z_string_len(view) != payload_length) {
            (void)carrier_diagnostics_add(CARRIER_METRIC_CONVERSION_FAILURES, 1u);
            goto done;
        }
    }

    if (!sample_is_intact(sample, key, key_length, payload, payload_length)) {
        zenoh_pico_queue_note_damaged(queue);
    } else {
        // The encoding is a hint and never decides admission. A label other than
        // CBOR, or none, is counted before the frame can be polled.
        const z_loaned_encoding_t *encoding = z_sample_encoding(sample);
        if (!encoding || !z_encoding_equals(encoding, z_encoding_application_cbor())) {
            zenoh_pico_queue_note_unsupported_encoding(queue);
        }
        (void)zenoh_pico_queue_admit(queue, key, (uint32_t)key_length, payload, (uint32_t)payload_length);
    }

done:
    if (payload_copied) z_string_drop(z_string_move(&payload_string));
    zenoh_pico_callback_leave(record);
}

// The length of the part of a key that zenoh-pico declares: the whole key, or
// everything before the first chunk with a wildcard. Zero when it declares none.
static size_t declared_prefix_length(const char *key, size_t key_length) {
    const char *wildcard = memchr(key, '*', key_length);
    if (!wildcard) return key_length;
    while (wildcard != key && *wildcard != '/') --wildcard;
    return (size_t)(wildcard - key);
}

static bool holds_prefix(const ZenohPicoHeldPrefix *prefix, const char *key, size_t length) {
    z_view_string_t view;
    if (!z_internal_check(prefix->declared) || z_keyexpr_as_view_string(z_loan(prefix->declared), &view) < 0) {
        return false;
    }
    const z_loaned_string_t *text = z_view_string_loan(&view);
    return z_string_len(text) == length && memcmp(z_string_data(text), key, length) == 0;
}

// Returns the held declaration of a prefix, declaring it when it is new, or
// NULL when that fails.
static ZenohPicoHeldPrefix *hold_prefix(int session_index, const char *key, size_t length) {
    ZenohPicoHeldPrefixes *held = zenoh_pico_held_prefixes[session_index];
    ZenohPicoHeldPrefix *slot = NULL;
    for (int index = 0; index < ZENOH_PICO_MAX_HELD_PREFIXES; ++index) {
        ZenohPicoHeldPrefix *prefix = &held->prefixes[index];
        if (holds_prefix(prefix, key, length)) return prefix;
        if (prefix->users > 0u) continue;
        // Prefer an empty slot, then the prefix that is idle for longest.
        if (!slot || (z_internal_check(slot->declared) &&
                      (!z_internal_check(prefix->declared) ||
                       held->releases - prefix->idle_since > held->releases - slot->idle_since))) {
            slot = prefix;
        }
    }
    if (!slot) return NULL;
    z_drop(z_move(slot->declared));
    z_view_keyexpr_t view;
    if (z_view_keyexpr_from_substr(&view, key, length) < 0 ||
        z_declare_keyexpr(session_loan(session_index), &slot->declared, z_loan(view)) < 0) {
        z_internal_null(&slot->declared);
        return NULL;
    }
    return slot;
}

static axoloty_zenoh_result_t remove_subscription(const axoloty_zenoh_session_t *session, int subscriber_index) {
    struct axoloty_zenoh_subscription *record = zenoh_pico_session_subscriber(session, subscriber_index);
    if (!record) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    int session_index = zenoh_pico_session_index(session);
    // A callback that starts after this point copies nothing, and the ones
    // already copying are waited for before the queue is released.
    zenoh_pico_subscription_deactivate(record);
    // The undeclare waits for the transport lock itself, however long a reopen
    // attempt holds it: the handle is gone afterwards, so there is no retry.
    // Do not take the lock here. The wait for a callback must happen without it.
    if (z_undeclare_subscriber(z_move(zenoh_pico_declared_subscribers[session_index][subscriber_index])) != 0) {
        // zenoh-pico consumes the handle even on failure. We cannot retry it
        // or assume it drained the callback. Keep the inactive slot and
        // prefix reserved until the session is dropped.
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    ZenohPicoHeldPrefixes *held = zenoh_pico_held_prefixes[session_index];
    ZenohPicoHeldPrefix *prefix = held->used_by[subscriber_index];
    held->used_by[subscriber_index] = NULL;
    if (prefix && --prefix->users == 0u) prefix->idle_since = ++held->releases;
    zenoh_pico_subscription_release(record);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_open(const axoloty_zenoh_config_t *config,
                                          axoloty_zenoh_session_t **out_session) {
    if (!out_session) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    *out_session = NULL;
    if (!config) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (config->mode != AXOLOTY_ZENOH_MODE_CLIENT && config->mode != AXOLOTY_ZENOH_MODE_PEER) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    // zenoh-pico reads one locator for each mode, so this backend supports one
    // endpoint and no separate listener. The contract's answer is a refusal.
    if (config->further_connect_endpoint_count > 0u || config->listen_endpoint_count > 0u) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (!endpoint_is_valid(config)) return AXOLOTY_ZENOH_INVALID_ARGUMENT;

    struct axoloty_zenoh_session *session = zenoh_pico_session_reserve();
    if (!session) return AXOLOTY_ZENOH_CAPACITY_EXCEEDED;
    int session_index = zenoh_pico_session_index(session);

    // The borrowed endpoint is copied into a bounded, terminated buffer here,
    // so no caller pointer reaches Zenoh and none outlives this call.
    char endpoint[ZENOH_PICO_MAX_ENDPOINT_TEXT];
    endpoint[0] = '\0';
    if (config->connect_endpoint_length > 0u) {
        memcpy(endpoint, config->connect_endpoint, config->connect_endpoint_length);
        endpoint[config->connect_endpoint_length] = '\0';
    }

    bool peer = config->mode == AXOLOTY_ZENOH_MODE_PEER;
    z_owned_config_t zenoh_config;
    if (z_config_default(&zenoh_config) < 0) {
        zenoh_pico_session_release(session);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    int inserted = zp_config_insert(z_loan_mut(zenoh_config), Z_CONFIG_MODE_KEY,
                                    peer ? Z_CONFIG_MODE_PEER : Z_CONFIG_MODE_CLIENT);
    if (inserted == 0 && config->connect_endpoint_length > 0u) {
        // A client connects to its endpoint and a peer listens on it, which is
        // how zenoh-pico reads one locator per mode.
        inserted = zp_config_insert(z_loan_mut(zenoh_config),
                                    peer ? Z_CONFIG_LISTEN_KEY : Z_CONFIG_CONNECT_KEY, endpoint);
    }
    if (inserted == 0) {
        inserted = zp_config_insert(z_loan_mut(zenoh_config), Z_CONFIG_MULTICAST_SCOUTING_KEY,
                                    config->multicast_scouting_enabled ? "true" : "false");
    }
    if (inserted < 0) {
        z_drop(z_move(zenoh_config));
        zenoh_pico_session_release(session);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }

    int64_t started = esp_timer_get_time();
    z_owned_session_t zenoh_session;
    if (z_open(&zenoh_session, z_move(zenoh_config), NULL) < 0) {
        zenoh_pico_session_release(session);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    // No reopen attempt of this session has run yet, so a recorded end
    // belongs to an earlier session at the same address.
    axoloty_transport_forget_end(z_loan(zenoh_session));
    if (milliseconds_since(started) > ZENOH_PICO_OPEN_DEADLINE_MS) {
        z_drop(z_move(zenoh_session));
        zenoh_pico_session_release(session);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }

    ZenohPicoHeldPrefixes *held = calloc(1, sizeof *held);
    if (!held) {
        z_drop(z_move(zenoh_session));
        zenoh_pico_session_release(session);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    for (int index = 0; index < ZENOH_PICO_MAX_HELD_PREFIXES; ++index) {
        z_internal_null(&held->prefixes[index].declared);
    }
    zenoh_pico_held_prefixes[session_index] = held;

    zenoh_pico_open_sessions[session_index] = zenoh_session;
    *out_session = session;
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_close(axoloty_zenoh_session_t *session) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (session->state != AXOLOTY_ZENOH_SESSION_OPEN) return AXOLOTY_ZENOH_NOT_OPEN;

    bool removed = true;
    for (int index = 0; index < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++index) {
        // An inactive slot still holding a queue already consumed its handle.
        if (zenoh_pico_subscription_active(&session->subscribers[index]) &&
            remove_subscription(session, index) != AXOLOTY_ZENOH_OK) {
            removed = false;
        }
    }
    // This waits for the executor, so never call it with the transport lock.
    int closed = z_close(session_loan_mutable(session_index), NULL);
    // A reopen attempt can end during the close, so forget its end only now:
    // the executor has stopped, and the session is allocated until the drop
    // below. A later session can have this one's address.
    axoloty_transport_forget_end(session_loan(session_index));
    // The session is closed, so this only frees memory and sends nothing.
    ZenohPicoHeldPrefixes *held = zenoh_pico_held_prefixes[session_index];
    for (int index = 0; index < ZENOH_PICO_MAX_HELD_PREFIXES; ++index) {
        z_drop(z_move(held->prefixes[index].declared));
    }
    free(held);
    zenoh_pico_held_prefixes[session_index] = NULL;
    // Every release path frees the handle, so a reported close failure still
    // leaves the slot closed.
    z_drop(z_move(zenoh_pico_open_sessions[session_index]));
    zenoh_pico_session_release(session);
    return removed && closed == 0 ? AXOLOTY_ZENOH_OK : AXOLOTY_ZENOH_TRANSPORT_ERROR;
}

axoloty_zenoh_result_t axoloty_zenoh_state(const axoloty_zenoh_session_t *session,
                                           axoloty_zenoh_session_state_t *out_state) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0 || !out_state) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    *out_state = session->state == AXOLOTY_ZENOH_SESSION_OPEN ? AXOLOTY_ZENOH_SESSION_OPEN
                                                              : AXOLOTY_ZENOH_SESSION_CLOSED;
    return AXOLOTY_ZENOH_OK;
}

uint32_t zenoh_link_generation(void) { return axoloty_transport_reconnect_generation(); }

// The carrier has one session, so any open session that ended is the carrier's.
bool zenoh_link_ended(void) {
    for (int index = 0; index < AXOLOTY_ZENOH_MAX_SESSIONS; ++index) {
        // A slot without a session holds a null handle.
        if (z_internal_check(zenoh_pico_open_sessions[index]) &&
            axoloty_transport_ended(session_loan(index))) return true;
    }
    return false;
}

axoloty_zenoh_result_t axoloty_zenoh_connected_router_count(const axoloty_zenoh_session_t *session,
                                                            uint32_t *out_count) {
    if (!out_count) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    *out_count = 0u;
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (session->state != AXOLOTY_ZENOH_SESSION_OPEN) return AXOLOTY_ZENOH_NOT_OPEN;
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    // Leave link access to the worker during a handoff.
    if (zenoh_publish_pending()) return AXOLOTY_ZENOH_TRANSPORT_ERROR;
#endif
    // No router is connected until a reopen has replayed every declaration.
    // A reopen attempt that holds the lock is a fact about the link. Another
    // holder is not, so the count is zero without an observation.
    if (!axoloty_transport_lock_within(session_loan(session_index), ZENOH_PICO_TRANSPORT_WAIT_MS)) {
        if (axoloty_transport_reopening()) zenoh_link_note(ZENOH_LINK_DOWN);
        return AXOLOTY_ZENOH_OK;
    }
    uint32_t count = 0u;
    z_owned_closure_zid_t closure;
    z_closure(&closure, count_connected_router, NULL, &count);
    if (z_info_routers_zid(session_loan(session_index), z_move(closure)) < 0) {
        axoloty_transport_unlock(session_loan(session_index));
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    // zenoh-pico 1.10 treats a receive error on a TCP stream as "nothing to
    // read" (src/transport/unicast/read.c), so a link that Wi-Fi loss already
    // tore down keeps reporting its router until the keep-alive or lease task
    // notices, up to a third of the lease later. A router counts as connected
    // only if the link still accepts a keep-alive. A failed send does not mark
    // the transport as transmitted, so zenoh-pico's own keep-alive task still
    // detects the loss and reconnects. The public zp_send_keep_alive is
    // compiled only without Z_FEATURE_MULTI_THREAD, so this calls the internal
    // function it wraps, which is pinned with the zenoh-pico revision.
    // A retired stream takes no probe: it may look sound after a partial write.
    if (count > 0u && (axoloty_stream_retired(session_loan(session_index)) ||
                       _zp_send_keep_alive(_Z_RC_IN_VAL(session_loan(session_index))) < 0)) {
        count = 0u;
    }
    zenoh_link_note(count > 0u ? ZENOH_LINK_UP : ZENOH_LINK_DOWN);
    axoloty_transport_unlock(session_loan(session_index));
    *out_count = count;
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_publish(const axoloty_zenoh_session_t *session,
                                             const uint8_t *key,
                                             uint32_t key_length,
                                             const uint8_t *payload,
                                             uint32_t payload_length) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (session->state != AXOLOTY_ZENOH_SESSION_OPEN) return AXOLOTY_ZENOH_NOT_OPEN;
    if (!key || key_length == 0u || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (payload_length > AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES || (payload_length > 0u && !payload)) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    // zenoh-pico accepts a zero byte in a key expression. The contract does not.
    if (memchr(key, 0, (size_t)key_length)) return AXOLOTY_ZENOH_INVALID_ARGUMENT;

#ifdef AXOLOTY_BACKGROUND_PUBLISH
    axoloty_zenoh_result_t admission;
    if (zenoh_publish_deferred(session, key, key_length, payload, payload_length, &admission))
        return admission;
#endif

    // Both values are Zenoh-owned before Zenoh sees them, so the borrowed
    // caller buffers are never retained.
    z_owned_keyexpr_t zenoh_key;
    z_result_t key_result = z_keyexpr_from_substr(&zenoh_key, (const char *)key, (size_t)key_length);
    if (key_result < 0) {
        zenoh_publish_note(key_result == _Z_ERR_SYSTEM_OUT_OF_MEMORY ? ZENOH_PUBLISH_RESOURCES
                                                                     : ZENOH_PUBLISH_INVALID_KEY, false);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    z_owned_bytes_t zenoh_payload;
    if (payload_length == 0u) {
        z_bytes_empty(&zenoh_payload);
    } else if (z_bytes_copy_from_buf(&zenoh_payload, payload, (size_t)payload_length) < 0) {
        z_drop(z_move(zenoh_key));
        zenoh_publish_note(ZENOH_PUBLISH_RESOURCES, false);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    // Core's Zenoh binding labels every sample `application/cbor`; do the same.
    // The route prefix stays the authority and receivers treat the label as
    // advisory, but a tool that reads it then sees the payload format.
    z_put_options_t options;
    z_put_options_default(&options);
    uint8_t checksum[ZENOH_CHECKSUM_BYTES];
    zenoh_checksum_write(checksum, key, (size_t)key_length, payload, (size_t)payload_length);
    z_owned_bytes_t attachment;
    if (z_bytes_copy_from_buf(&attachment, checksum, sizeof(checksum)) < 0) {
        z_drop(z_move(zenoh_key));
        z_drop(z_move(zenoh_payload));
        zenoh_publish_note(ZENOH_PUBLISH_RESOURCES, false);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    z_owned_encoding_t encoding;
    if (z_encoding_clone(&encoding, z_encoding_application_cbor()) < 0) {
        z_drop(z_move(zenoh_key));
        z_drop(z_move(zenoh_payload));
        z_drop(z_move(attachment));
        zenoh_publish_note(ZENOH_PUBLISH_RESOURCES, false);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    options.encoding = z_move(encoding);
    options.attachment = z_move(attachment);
    // zenoh-pico's default gives up when another task holds the send lock, for
    // example while it sends a keep-alive, and the publication fails although the
    // link is sound. Wait for the lock instead, as Core's host facade does.
    options.congestion_control = Z_CONGESTION_CONTROL_BLOCK;
    uint32_t wait_ms = ZENOH_PICO_TRANSPORT_WAIT_MS;
#ifdef AXOLOTY_TRY_PUBLISH
    if (zenoh_publish_owns_offer()) wait_ms = 0;
#endif
    if (!axoloty_transport_lock_within(session_loan(session_index), wait_ms)) {
        z_drop(z_move(zenoh_key));
        z_drop(z_move(zenoh_payload));
        z_drop(z_move(attachment));
        z_drop(z_move(encoding));
        zenoh_publish_note(ZENOH_PUBLISH_BUSY, false);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    // A retired stream takes no write, so this publish submits nothing. The
    // next link is a new stream, after the replay of the declarations.
    if (axoloty_stream_retired(session_loan(session_index))) {
        axoloty_transport_unlock(session_loan(session_index));
        z_drop(z_move(zenoh_key));
        z_drop(z_move(zenoh_payload));
        z_drop(z_move(attachment));
        z_drop(z_move(encoding));
        zenoh_publish_note(ZENOH_PUBLISH_OFFLINE, false);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    axoloty_stream_watch();
    int published = z_put(session_loan(session_index), z_loan(zenoh_key), z_move(zenoh_payload), &options);
    // The write call has already retired a stream that may hold part of a
    // batch, so the mark is in place before the lock is released.
    axoloty_stream_write_t written = axoloty_stream_watched();
    bool usable = axoloty_stream_usable(session_loan(session_index));
    axoloty_transport_unlock(session_loan(session_index));
    z_drop(z_move(zenoh_key));
    if (published == 0) return AXOLOTY_ZENOH_OK;
    switch (written) {
        case AXOLOTY_STREAM_UNTOUCHED:
            // zenoh-pico attempted no write, so nothing was submitted. Without
            // a usable link that is the cause. On a sound link the failure is
            // zenoh-pico's own: an allocation, or a cause it does not name.
            zenoh_publish_note(!usable ? ZENOH_PUBLISH_OFFLINE
                               : published == _Z_ERR_SYSTEM_OUT_OF_MEMORY ? ZENOH_PUBLISH_RESOURCES
                               : ZENOH_PUBLISH_UNKNOWN, false);
            break;
        case AXOLOTY_STREAM_BLOCKED:
            zenoh_publish_note(ZENOH_PUBLISH_TRANSPORT, false);
            break;
        case AXOLOTY_STREAM_RETIRED:
            zenoh_publish_note(ZENOH_PUBLISH_TRANSPORT, true);
            break;
        default:
            // Whole batches left and the call still failed, or no watch was free.
            zenoh_publish_note(ZENOH_PUBLISH_UNKNOWN, true);
            break;
    }
    return AXOLOTY_ZENOH_TRANSPORT_ERROR;
}

axoloty_zenoh_result_t axoloty_zenoh_subscribe(const axoloty_zenoh_session_t *session,
                                               const uint8_t *key,
                                               uint32_t key_length,
                                               axoloty_zenoh_subscription_t **out_subscription) {
    if (!out_subscription) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    *out_subscription = NULL;
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    if (session->state != AXOLOTY_ZENOH_SESSION_OPEN) return AXOLOTY_ZENOH_NOT_OPEN;
    if (!key || key_length == 0u || key_length > AXOLOTY_ZENOH_MAX_KEY_BYTES) {
        return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    }
    if (memchr(key, 0, (size_t)key_length)) return AXOLOTY_ZENOH_INVALID_ARGUMENT;

    axoloty_zenoh_subscription_t *handle = NULL;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t reserved = zenoh_pico_subscription_reserve(session, &handle, &record);
    if (reserved != AXOLOTY_ZENOH_OK) return reserved;
    int subscriber_index = (int)record->subscriber_index;

    // A key built on a held declaration makes zenoh-pico use that one.
    const char *text = (const char *)key;
    size_t prefix_length = declared_prefix_length(text, (size_t)key_length);
    ZenohPicoHeldPrefix *prefix = NULL;
    if (prefix_length > 0u) {
        prefix = hold_prefix(session_index, text, prefix_length);
        if (!prefix) {
            zenoh_pico_subscription_release(record);
            return AXOLOTY_ZENOH_TRANSPORT_ERROR;
        }
    }
    z_owned_keyexpr_t zenoh_key;
    int built = prefix ? z_keyexpr_concat(&zenoh_key, z_loan(prefix->declared), text + prefix_length,
                                          (size_t)key_length - prefix_length)
                       : z_keyexpr_from_substr(&zenoh_key, text, (size_t)key_length);
    if (built < 0) {
        zenoh_pico_subscription_release(record);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    z_owned_closure_sample_t closure;
    z_closure(&closure, receive_sample, NULL, handle);
    int declared = z_declare_subscriber(session_loan(session_index),
                                        &zenoh_pico_declared_subscribers[session_index][subscriber_index],
                                        z_loan(zenoh_key), z_move(closure), NULL);
    z_drop(z_move(zenoh_key));
    if (declared < 0) {
        zenoh_pico_subscription_release(record);
        return AXOLOTY_ZENOH_TRANSPORT_ERROR;
    }
    if (prefix) ++prefix->users;
    zenoh_pico_held_prefixes[session_index]->used_by[subscriber_index] = prefix;
    *out_subscription = handle;
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_unsubscribe(const axoloty_zenoh_session_t *session,
                                                 axoloty_zenoh_subscription_t *subscription) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t resolved = zenoh_pico_subscription_resolve(session, subscription, &record);
    if (resolved != AXOLOTY_ZENOH_OK) return resolved;
    return remove_subscription(session, (int)record->subscriber_index);
}

axoloty_zenoh_result_t axoloty_zenoh_poll(const axoloty_zenoh_session_t *session,
                                          const axoloty_zenoh_subscription_t *subscription,
                                          uint8_t *key,
                                          uint32_t key_capacity,
                                          uint32_t *out_key_length,
                                          uint8_t *payload,
                                          uint32_t payload_capacity,
                                          uint32_t *out_payload_length) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t resolved = zenoh_pico_subscription_resolve(session, subscription, &record);
    if (resolved != AXOLOTY_ZENOH_OK) return resolved;
    if (!key || !out_key_length || !payload || !out_payload_length) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    return zenoh_pico_queue_poll(record->queue, key, key_capacity, out_key_length, payload, payload_capacity,
                                 out_payload_length);
}

axoloty_zenoh_result_t axoloty_zenoh_queue_depth(const axoloty_zenoh_session_t *session,
                                                 const axoloty_zenoh_subscription_t *subscription,
                                                 uint32_t *out_depth) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0 || !out_depth) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t resolved = zenoh_pico_subscription_resolve(session, subscription, &record);
    if (resolved != AXOLOTY_ZENOH_OK) return resolved;
    *out_depth = zenoh_pico_queue_depth(record->queue);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_dropped_frame_count(const axoloty_zenoh_session_t *session,
                                                         const axoloty_zenoh_subscription_t *subscription,
                                                         uint32_t *out_count) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0 || !out_count) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t resolved = zenoh_pico_subscription_resolve(session, subscription, &record);
    if (resolved != AXOLOTY_ZENOH_OK) return resolved;
    *out_count = zenoh_pico_queue_dropped(record->queue);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_oversized_frame_count(const axoloty_zenoh_session_t *session,
                                                            const axoloty_zenoh_subscription_t *subscription,
                                                            uint32_t *out_count) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0 || !out_count) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t resolved = zenoh_pico_subscription_resolve(session, subscription, &record);
    if (resolved != AXOLOTY_ZENOH_OK) return resolved;
    *out_count = zenoh_pico_queue_oversized(record->queue);
    return AXOLOTY_ZENOH_OK;
}

axoloty_zenoh_result_t axoloty_zenoh_unsupported_encoding_count(
    const axoloty_zenoh_session_t *session, const axoloty_zenoh_subscription_t *subscription, uint32_t *out_count) {
    int session_index = zenoh_pico_session_index(session);
    if (session_index < 0 || !out_count) return AXOLOTY_ZENOH_INVALID_ARGUMENT;
    struct axoloty_zenoh_subscription *record = NULL;
    axoloty_zenoh_result_t resolved = zenoh_pico_subscription_resolve(session, subscription, &record);
    if (resolved != AXOLOTY_ZENOH_OK) return resolved;
    *out_count = zenoh_pico_queue_unsupported_encodings(record->queue);
    return AXOLOTY_ZENOH_OK;
}
