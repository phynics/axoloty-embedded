// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Opt-in transport experiment for zenoh-pico 1.10.2 only. Both
// hooks are needed. The facade and z_put retain their ownership rules.
#include <errno.h>
#include <string.h>
#include <sys/select.h>
#include <sys/socket.h>
#include "zenoh-pico.h"
#include "zenoh-pico/protocol/codec/transport.h"
#include "zenoh-pico/session/utils.h"
#include "zenoh-pico/transport/common/tx.h"
#include "zenoh-pico/transport/utils.h"
#include "zenoh_publish.h"
#include "transport_lock.h"
#include "zenoh_carrier_bounds.h"

#if ZENOH_PICO_MAJOR != 1 || ZENOH_PICO_MINOR != 10 || ZENOH_PICO_PATCH != 2 || \
    !Z_FEATURE_MULTI_THREAD || !Z_FEATURE_AUTO_RECONNECT || !Z_FEATURE_BATCHING || \
    Z_FEATURE_BATCH_TX_MUTEX || Z_FEATURE_LOCAL_SUBSCRIBER
#error "Review the try-publish hooks for this zenoh-pico configuration"
#endif

extern __typeof__(_z_send_n_msg) __real__z_send_n_msg;
extern __typeof__(_z_link_send_wbuf) __real__z_link_send_wbuf;
extern int32_t axoloty_zenoh_v1_publish(void *, const uint8_t *, uint32_t, const uint8_t *, uint32_t);
extern int32_t axoloty_zenoh_v1_poll(void *, uint8_t *, uint32_t, uint32_t *, uint8_t *, uint32_t, uint32_t *);

// The Swift carrier still validates the subscription and concrete key. A
// synchronous request scope reaches the C backend without changing Core's ABI.
typedef struct {
    int32_t result;
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    bool defer;
    unsigned generation;
#endif
} Offer;
// At most one attempt in this image. Only the named task can dereference
// the stack-scoped pointers. Executor traffic always uses the ordinary path.
_Static_assert(__atomic_always_lock_free(sizeof(uintptr_t), 0) &&
               __atomic_always_lock_free(sizeof(unsigned), 0), "publish needs lock-free task and slot state");
static uintptr_t owner_task;
static Offer *current;

static bool enter_offer(Offer *request) {
    uintptr_t idle = 0;
    uintptr_t task = zenoh_publish_task_id();
    if (!task || !__atomic_compare_exchange_n(&owner_task, &idle, task, false,
                                              __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return false;
    current = request;
    return true;
}

bool zenoh_publish_owns_offer(void) {
    uintptr_t owner = __atomic_load_n(&owner_task, __ATOMIC_ACQUIRE);
    return owner && owner == zenoh_publish_task_id();
}

static void leave_offer(void) {
    current = NULL;
    __atomic_store_n(&owner_task, 0, __ATOMIC_RELEASE);
}

#ifdef AXOLOTY_BACKGROUND_PUBLISH
// One application owner, one worker. Completion occupies the slot until
// consumed. Release/acquire publishes the copied bytes, then the outcome.
enum { EMPTY, QUEUED, SENDING, COMPLETE };
static struct {
    unsigned state;
    const axoloty_zenoh_session_t *session;
    uint32_t key_length, payload_length;
    uint8_t key[AXOLOTY_CARRIER_MAX_TOPIC_BYTES];
    uint8_t payload[AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES];
    Offer attempt;
} slot;

bool zenoh_publish_pending(void) {
    return __atomic_load_n(&slot.state, __ATOMIC_ACQUIRE) != EMPTY;
}

bool zenoh_publish_deferred(const axoloty_zenoh_session_t *session, const uint8_t *key, uint32_t key_length,
                            const uint8_t *payload, uint32_t payload_length, axoloty_zenoh_result_t *result) {
    if (!zenoh_publish_owns_offer() || !current->defer) return false;
    if (zenoh_publish_pending() || key_length > sizeof(slot.key) || payload_length > sizeof(slot.payload)) {
        *result = AXOLOTY_ZENOH_TRANSPORT_ERROR;
        return true;
    }
    slot.attempt = (Offer){ .result = AXOLOTY_PUBLISH_REFUSED, .generation = current->generation };
    slot.session = session;
    slot.key_length = key_length;
    slot.payload_length = payload_length;
    memcpy(slot.key, key, key_length);
    if (payload_length) memcpy(slot.payload, payload, payload_length);
    __atomic_store_n(&slot.state, QUEUED, __ATOMIC_RELEASE);
    current->result = AXOLOTY_PUBLISH_QUEUED;
    *result = AXOLOTY_ZENOH_OK;
    return true;
}

void zenoh_publish_worker_step(void) {
    unsigned queued = QUEUED;
    if (!__atomic_compare_exchange_n(&slot.state, &queued, SENDING, false,
                                     __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) return;
    // No Swift global or borrowed caller storage is accessed on this task.
    if (enter_offer(&slot.attempt)) {
        axoloty_zenoh_result_t status = axoloty_zenoh_publish(slot.session, slot.key, slot.key_length,
                                                            slot.payload, slot.payload_length);
        leave_offer();
        if ((status != AXOLOTY_ZENOH_OK && slot.attempt.result == AXOLOTY_PUBLISH_ACCEPTED) ||
            (status == AXOLOTY_ZENOH_OK && slot.attempt.result == AXOLOTY_PUBLISH_REFUSED))
            slot.attempt.result = AXOLOTY_PUBLISH_INDETERMINATE;
    }
    slot.session = NULL;
    __atomic_store_n(&slot.state, COMPLETE, __ATOMIC_RELEASE);
}

static int32_t take_completion(void *context) {
    (void)context;
    if (__atomic_load_n(&slot.state, __ATOMIC_ACQUIRE) != COMPLETE) return AXOLOTY_ABI_STATUS_NO_EVENT;
    int32_t status = slot.attempt.result;
    __atomic_store_n(&slot.state, EMPTY, __ATOMIC_RELEASE);
    return status;
}
#endif

static int32_t offer(void *context, const uint8_t *key, uint32_t n, const uint8_t *payload, uint32_t len,
                     bool background) {
    if (!key || !n || n > AXOLOTY_CARRIER_MAX_TOPIC_BYTES || len > AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES ||
        (len && !payload)) return AXOLOTY_ABI_STATUS_INVALID_ARGUMENT;
    Offer request = { .result = AXOLOTY_PUBLISH_REFUSED };
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    if (zenoh_publish_pending()) return AXOLOTY_PUBLISH_REFUSED;
    request.defer = background;
    request.generation = axoloty_transport_generation();
#else
    (void)background;
#endif
    if (!enter_offer(&request)) return AXOLOTY_PUBLISH_REFUSED;
    int32_t status = axoloty_zenoh_v1_publish(context, key, n, payload, len);
    leave_offer();
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    if (request.result == AXOLOTY_PUBLISH_QUEUED) {
        zenoh_publish_worker_signal();
        return AXOLOTY_PUBLISH_QUEUED;
    }
#endif
    if (status == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT || status == AXOLOTY_ABI_STATUS_CLOSED) return status;
    if (status == AXOLOTY_ABI_STATUS_OK && request.result == AXOLOTY_PUBLISH_REFUSED)
        return AXOLOTY_PUBLISH_INDETERMINATE;
    if (status != AXOLOTY_ABI_STATUS_OK && request.result == AXOLOTY_PUBLISH_ACCEPTED)
        return AXOLOTY_PUBLISH_INDETERMINATE;
    return request.result;
}

static int32_t direct(void *context, const uint8_t *key, uint32_t n, const uint8_t *payload, uint32_t len) {
    return offer(context, key, n, payload, len, false);
}

#ifdef AXOLOTY_BACKGROUND_PUBLISH
static int32_t background(void *context, const uint8_t *key, uint32_t n, const uint8_t *payload, uint32_t len) {
    return offer(context, key, n, payload, len, true);
}
#endif

const axoloty_publisher_v1 zenoh_publisher = {
    .direct = direct,
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    .background = background,
    .take_completion = take_completion,
#endif
};

// The transport a send may use without waiting, or NULL. The caller holds the
// session's transport lock.
static _z_transport_common_t *open_tcp(_z_session_t *session) {
    if (session->_mode != Z_WHATAMI_CLIENT || session->_tp._type != _Z_TRANSPORT_UNICAST_TYPE) return NULL;
    _z_transport_common_t *tx = &session->_tp._transport._unicast._common;
    return tx->_state == _Z_TRANSPORT_STATE_OPEN && tx->_batch_state == _Z_BATCHING_IDLE &&
           tx->_link && tx->_link->_type == _Z_LINK_TYPE_TCP ? tx : NULL;
}

// Synchronous call scope only. A keep-alive on the executor must never
// inherit the caller's send policy. No descriptor or borrowed bytes escape.
typedef struct {
    _z_transport_common_t *tx;
    z_reliability_t reliability;
    bool started;
} Publish;
static Publish *active;

z_result_t __wrap__z_send_n_msg(_z_session_t *session, const _z_network_message_t *msg,
                                z_reliability_t reliability, z_congestion_control_t control, void *peer) {
    if (!zenoh_publish_owns_offer() || msg->_tag != _Z_N_PUSH)
        return __real__z_send_n_msg(session, msg, reliability, control, peer);
    // The facade owns the transport lock through z_put.
    if (active || peer) return _Z_ERR_TRANSPORT_TX_FAILED;

    z_result_t result = _Z_ERR_TRANSPORT_TX_FAILED;
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    if (current->generation != axoloty_transport_generation()) return result;
#endif
    _z_transport_common_t *tx = open_tcp(session);
    if (tx) {
        Publish attempt = { .tx = tx, .reliability = reliability };
        active = &attempt;
        // _z_write has already encoded the requested QoS. DROP here
        // only selects trylock on _mutex_tx. Busy returns an error.
        result = __real__z_send_n_msg(session, msg, reliability, Z_CONGESTION_CONTROL_DROP, NULL);
        active = NULL;
        if (!attempt.started) result = _Z_ERR_TRANSPORT_TX_FAILED;
        if (result == _Z_RES_OK) current->result = AXOLOTY_PUBLISH_ACCEPTED;
        else if (attempt.started) current->result = AXOLOTY_PUBLISH_INDETERMINATE;
    }
    return result;
}

static size_t reject_write(const _z_link_t *link, const uint8_t *bytes, size_t length, _z_sys_net_socket_t *peer) {
    (void)link;
    (void)bytes;
    (void)length;
    (void)peer;
    return SIZE_MAX;
}

static bool writable(int fd) {
    if (fd < 0 || fd >= FD_SETSIZE) return false;
    fd_set ready;
    FD_ZERO(&ready);
    FD_SET(fd, &ready);
    struct timeval now = {0};
    return select(fd + 1, NULL, &ready, NULL, &now) == 1 && FD_ISSET(fd, &ready);
}

typedef enum { SEND_DONE, SEND_BLOCKED, SEND_UNCERTAIN } SendResult;

// One attempt at a whole encoded batch. The caller holds _mutex_tx.
static SendResult try_send(const _z_link_t *link, const _z_wbuf_t *buffer) {
    _z_slice_t bytes = _z_iosli_to_bytes(_z_wbuf_get_iosli(buffer, 0));
    int fd = link->_socket._tcp._sock._fd;
    if (!bytes.len || !writable(fd)) return SEND_BLOCKED;
    int flags = MSG_DONTWAIT;
#ifdef MSG_NOSIGNAL
    flags |= MSG_NOSIGNAL;
#endif
    ssize_t sent = send(fd, bytes.start, bytes.len, flags);
    if (sent > 0 && (size_t)sent == bytes.len) return SEND_DONE;
    // lwIP can report ERR_RTE from tcp_output after tcp_write copied
    // bytes. Only would-block is safe to retry.
    return sent < 0 && (errno == EAGAIN || errno == EWOULDBLOCK) ? SEND_BLOCKED : SEND_UNCERTAIN;
}

// tx.c holds _mutex_tx for every batch of a push, including all fragments.
// The fixed unicast wbuf has one contiguous slice. Readiness reduces the
// chance of a short write. MSG_DONTWAIT is required even after readiness.
z_result_t __wrap__z_link_send_wbuf(const _z_link_t *link, const _z_wbuf_t *buffer, _z_sys_net_socket_t *peer) {
    if (!zenoh_publish_owns_offer() || !active) return __real__z_link_send_wbuf(link, buffer, peer);
    _z_transport_common_t *tx = active->tx;
    if (peer || link != tx->_link || link->_write_f == reject_write || _z_wbuf_len_iosli(buffer) != 1)
        return _Z_ERR_TRANSPORT_TX_FAILED;

    SendResult sent = try_send(link, buffer);
    if (sent == SEND_DONE) {
        active->started = true;
        return _Z_RES_OK;
    }
    if (sent == SEND_UNCERTAIN || active->started) {
        current->result = AXOLOTY_PUBLISH_INDETERMINATE;
        // Never append a new frame to a truncated stream. Fail *all*
        // writes on this link until the ordinary keep-alive failure path
        // replaces it. Shutdown/close could itself block the caller.
        tx->_link->_write_f = reject_write;
    } else {
        // tx.c reserved one SN for this first, completely unsent batch.
        // Long runs of refusals must not exhaust the peer's sequence window.
        _z_zint_t *next = active->reliability == Z_RELIABILITY_RELIABLE
            ? &tx->_sn_tx_reliable : &tx->_sn_tx_best_effort;
        *next = _z_sn_decrement(tx->_sn_res, *next);
    }
    return _Z_ERR_TRANSPORT_TX_FAILED;
}

// Only the application task polls, and the executor never enters the facade.
static bool polling;

bool zenoh_publish_polling(void) {
    return polling;
}

int32_t zenoh_publish_poll(void *context, uint8_t *key, uint32_t key_capacity, uint32_t *key_length,
                           uint8_t *payload, uint32_t payload_capacity, uint32_t *payload_length) {
    polling = true;
    int32_t status = axoloty_zenoh_v1_poll(context, key, key_capacity, key_length,
                                           payload, payload_capacity, payload_length);
    polling = false;
    return status;
}

// The Swift carrier counts routers every three seconds to keep the session
// alive (#112). Ordinarily that waits for _mutex_tx and for socket space, so
// a stalled peer would stop the application here instead of in publish.
// Skipping is safe when either is busy: bytes are already waiting to go out.
void zenoh_publish_keep_alive(void *context, uint32_t *routers) {
    _z_session_t *session = context;
    _z_transport_common_t *tx = open_tcp(session);
    if (tx && tx->_link->_write_f != reject_write) {
        *routers = 1;
        if (_z_transport_tx_mutex_lock(tx, false) == _Z_RES_OK) {
            _z_transport_message_t message = _z_t_msg_make_keep_alive();
            __unsafe_z_prepare_wbuf(&tx->_wbuf, tx->_link->_cap._flow);
            if (_z_transport_message_encode(&tx->_wbuf, &message) == _Z_RES_OK) {
                __unsafe_z_finalize_wbuf(&tx->_wbuf, tx->_link->_cap._flow);
                SendResult sent = try_send(tx->_link, &tx->_wbuf);
                if (sent == SEND_DONE) tx->_transmitted = true;
                if (sent == SEND_UNCERTAIN) {
                    tx->_link->_write_f = reject_write;
                    *routers = 0;
                }
            }
            _z_transport_tx_mutex_unlock(tx);
        }
    }
}
