// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The lock order and the reason for this file are in transport_lock.h.
#include "transport_lock.h"

#include <errno.h>

#include "zenoh-pico/link/link.h"
#include "zenoh-pico/net/session.h"
#include "zenoh-pico/session/utils.h"
#include "zenoh-pico/transport/common/tx.h"

#include "tcp_deadline.h"

#if ZENOH_PICO_MAJOR != 1 || ZENOH_PICO_MINOR != 10 || ZENOH_PICO_PATCH != 2 || \
    Z_FEATURE_MULTI_THREAD != 1 || Z_FEATURE_AUTO_RECONNECT != 1
#error "Review the redirects in transport_lock.cmake for this zenoh-pico version and configuration"
#endif

// zenoh-pico waits this long after an open that failed.
#define REOPEN_RETRY_MS 1000

// The callers see these under zenoh-pico's own names, so hold them to its types.
__typeof__(_z_client_reopen_task_fn) axoloty_transport_reopen;
__typeof__(_z_send_n_msg) axoloty_transport_send;
__typeof__(_z_cache_declaration) axoloty_transport_declaration_done;

bool axoloty_transport_lock_within(const z_loaned_session_t *session, uint32_t wait_ms) {
    _z_mutex_rec_t *mutex = &_Z_RC_IN_VAL(session)->_mutex_transport;
    z_clock_t started = z_clock_now();
    while (_z_mutex_rec_try_lock(mutex) != _Z_RES_OK) {
        if (z_clock_elapsed_ms(&started) >= wait_ms) return false;
        z_sleep_ms(1);
    }
    return true;
}

void axoloty_transport_unlock(const z_loaned_session_t *session) {
    _z_session_transport_mutex_unlock(_Z_RC_IN_VAL(session));
}

static uint32_t reconnects;
static uint32_t reopening;
// The session whose reopen attempts ended without a link, or zero.
static uintptr_t ended;
_Static_assert(__atomic_always_lock_free(sizeof(uintptr_t), 0) && __atomic_always_lock_free(sizeof(uint32_t), 0),
               "the reopen record needs lock-free words");

bool axoloty_transport_reopening(void) {
    return __atomic_load_n(&reopening, __ATOMIC_ACQUIRE) != 0u;
}

bool axoloty_transport_ended(const z_loaned_session_t *session) {
    uintptr_t inner = (uintptr_t)_Z_RC_IN_VAL(session);
    return inner != 0u && __atomic_load_n(&ended, __ATOMIC_ACQUIRE) == inner;
}

void axoloty_transport_forget_end(const z_loaned_session_t *session) {
    uintptr_t inner = (uintptr_t)_Z_RC_IN_VAL(session);
    (void)__atomic_compare_exchange_n(&ended, &inner, 0u, false, __ATOMIC_RELEASE, __ATOMIC_RELAXED);
}

uint32_t axoloty_transport_reconnect_generation(void) {
    return __atomic_load_n(&reconnects, __ATOMIC_ACQUIRE);
}

#ifdef AXOLOTY_BACKGROUND_PUBLISH
static unsigned generation;

unsigned axoloty_transport_generation(void) {
    return __atomic_load_n(&generation, __ATOMIC_ACQUIRE);
}
#endif

// One reopen attempt: the open, the replay and the cleanup after a failed
// replay. zenoh-pico locks the open only, and retries a failed replay at once.
// On a single core that starves every task of lower priority.
_z_fut_fn_result_t axoloty_transport_reopen(void *transport, _z_executor_t *executor) {
    // The task gives up its own reference to the session, and this lock is in it.
    _z_session_rc_t session = _z_session_weak_upgrade(&((_z_transport_common_t *)transport)->_session);
    if (_Z_RC_IS_NULL(&session)) return _z_fut_fn_result_ready();
    // Set before the wait for the lock and cleared after the unlock, so a
    // caller never finds the lock held by this attempt with the count at zero.
    __atomic_fetch_add(&reopening, 1, __ATOMIC_RELEASE);
    _z_session_transport_mutex_lock(_Z_RC_IN_VAL(&session));
    _z_fut_fn_result_t result = _z_client_reopen_task_fn(transport, executor);
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    __atomic_fetch_add(&generation, 1, __ATOMIC_RELEASE);
#endif
    // zenoh-pico returns "ready" with an open transport only after the open and
    // the whole replay. Its other "ready" results leave the transport closed or
    // reconnecting. Count before the unlock, so that a caller that sees the new
    // link also sees the new generation.
    //
    // zenoh-pico asks for another call after every failure that it retries:
    // "wake up after" for a failed open and "continue" for a failed replay.
    // So "ready" without an open transport is the end of its attempts: an open
    // error that it does not retry, or a session without a configuration. No
    // task reopens the link after that. _z_transport_clear also sets the closed
    // state for a moment inside an attempt, so the state alone does not show
    // the end. The result of the attempt does.
    if (result._status == _Z_FUT_STATUS_READY) {
        if (((_z_transport_common_t *)transport)->_state == _Z_TRANSPORT_STATE_OPEN) {
            __atomic_fetch_add(&reconnects, 1, __ATOMIC_RELEASE);
        } else {
            __atomic_store_n(&ended, (uintptr_t)_Z_RC_IN_VAL(&session), __ATOMIC_RELEASE);
        }
    }
    _z_session_transport_mutex_unlock(_Z_RC_IN_VAL(&session));
    __atomic_fetch_sub(&reopening, 1, __ATOMIC_RELEASE);
    _z_session_rc_drop(&session);
    return result._status == _Z_FUT_STATUS_RUNNING ? _z_fut_fn_result_wake_up_after(REOPEN_RETRY_MS) : result;
}

typedef enum { CACHE_KEEP, CACHE_ADD, CACHE_REMOVE } CacheChange;

static CacheChange cache_change(const _z_network_message_t *message) {
    if (message->_tag == _Z_N_INTEREST) {
        return message->_body._interest._interest.flags & _Z_INTEREST_NOT_FINAL_MASK ? CACHE_ADD : CACHE_REMOVE;
    }
    if (message->_tag != _Z_N_DECLARE) return CACHE_KEEP;
    switch (message->_body._declare._decl._tag) {
        case _Z_DECL_KEXPR:
        case _Z_DECL_SUBSCRIBER:
        case _Z_DECL_QUERYABLE:
        case _Z_DECL_TOKEN:
            return CACHE_ADD;
        case _Z_UNDECL_KEXPR:
        case _Z_UNDECL_SUBSCRIBER:
        case _Z_UNDECL_QUERYABLE:
        case _Z_UNDECL_TOKEN:
            return CACHE_REMOVE;
        default:
            return CACHE_KEEP;
    }
}

// Sends an API call's message and updates the declaration cache in one step.
// Between the two, a reopen could replay the cache without a declaration that
// only the lost link carried, or with one that the caller has withdrawn.
z_result_t axoloty_transport_send(_z_session_t *session, const _z_network_message_t *message,
                                  z_reliability_t reliability, z_congestion_control_t congestion, void *peer) {
    _z_session_transport_mutex_lock(session);
    z_result_t result = _z_send_n_msg(session, message, reliability, congestion, peer);
    CacheChange change = cache_change(message);
    if (change == CACHE_ADD && result == _Z_RES_OK) {
        _z_cache_declaration(session, message);
    } else if (change == CACHE_REMOVE && (result == _Z_RES_OK || message->_tag == _Z_N_DECLARE)) {
        // zenoh-pico forgets a declaration even when it cannot tell the router,
        // so the next link must not declare it again.
        _z_prune_declaration(session, message);
    }
    _z_session_transport_mutex_unlock(session);
    return result;
}

// Replaces the cache update that zenoh-pico makes after its send returns.
void axoloty_transport_declaration_done(_z_session_t *session, const _z_network_message_t *message) {
    (void)session;
    (void)message;
}

// --- Stream retirement ---------------------------------------------------------

// One watch for each session, as for the TCP opens: a task watches one call.
// Only the owning task reads or writes the other fields.
typedef struct {
    uintptr_t owner;
    size_t accepted;
    axoloty_stream_write_t result;
} StreamWatch;
static StreamWatch watches[AXOLOTY_TCP_OPEN_SLOTS];

static StreamWatch *current_watch(void) {
    uintptr_t task = (uintptr_t)_z_task_current_id();
    for (unsigned i = 0; task && i < AXOLOTY_TCP_OPEN_SLOTS; ++i) {
        if (__atomic_load_n(&watches[i].owner, __ATOMIC_RELAXED) == task) return &watches[i];
    }
    return NULL;
}

void axoloty_stream_watch(void) {
    uintptr_t task = (uintptr_t)_z_task_current_id();
    if (!task || current_watch()) return;
    for (unsigned i = 0; i < AXOLOTY_TCP_OPEN_SLOTS; ++i) {
        uintptr_t idle = 0;
        if (!__atomic_compare_exchange_n(&watches[i].owner, &idle, task, false,
                                         __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) continue;
        watches[i].accepted = 0;
        watches[i].result = AXOLOTY_STREAM_UNTOUCHED;
        return;
    }
}

axoloty_stream_write_t axoloty_stream_watched(void) {
    StreamWatch *watch = current_watch();
    if (!watch) return AXOLOTY_STREAM_UNWATCHED;
    axoloty_stream_write_t result = watch->result;
    __atomic_store_n(&watch->owner, 0, __ATOMIC_RELEASE);
    return result;
}

static size_t retired_write(const _z_link_t *link, const uint8_t *bytes, size_t length,
                            _z_sys_net_socket_t *socket) {
    (void)link;
    (void)bytes;
    (void)length;
    (void)socket;
    return SIZE_MAX;
}

// Every writer retires a stream under the transport's send lock, which
// serializes the writes of the mark. The application also reads the mark under
// the transport lock alone, so every read and write of the write function in
// this image is one atomic word.
_Static_assert(__atomic_always_lock_free(sizeof(_z_f_link_write), 0), "the retirement mark needs a lock-free word");
bool axoloty_stream_link_retired(const _z_link_t *link) {
    return __atomic_load_n(&link->_write_f, __ATOMIC_ACQUIRE) == retired_write;
}

void axoloty_stream_retire(_z_link_t *link) {
    __atomic_store_n(&link->_write_f, retired_write, __ATOMIC_RELEASE);
}

bool axoloty_stream_retired(const z_loaned_session_t *session) {
    const _z_session_t *inner = _Z_RC_IN_VAL(session);
    if (inner->_tp._type != _Z_TRANSPORT_UNICAST_TYPE) return false;
    const _z_link_t *link = inner->_tp._transport._unicast._common._link;
    return link && axoloty_stream_link_retired(link);
}

bool axoloty_stream_usable(const z_loaned_session_t *session) {
    const _z_session_t *inner = _Z_RC_IN_VAL(session);
    if (inner->_tp._type != _Z_TRANSPORT_UNICAST_TYPE) return false;
    const _z_transport_common_t *common = &inner->_tp._transport._unicast._common;
    return common->_state == _Z_TRANSPORT_STATE_OPEN && common->_link &&
           !axoloty_stream_link_retired(common->_link);
}

// Replaces zenoh-pico's writer of one encoded batch, which transport_lock.cmake
// renames in link.c. Every message of an established transport and every
// handshake message goes through it, under the transport's send lock. The
// datagram part is zenoh-pico's own.
z_result_t _z_link_send_wbuf(const _z_link_t *link, const _z_wbuf_t *buffer, _z_sys_net_socket_t *socket) {
    bool streamed = link->_cap._flow == Z_LINK_CAP_FLOW_STREAM;
    StreamWatch *watch = streamed ? current_watch() : NULL;
    _z_f_link_write write = __atomic_load_n(&link->_write_f, __ATOMIC_ACQUIRE);
    if (write == retired_write) {
        if (watch && watch->result != AXOLOTY_STREAM_RETIRED) {
            watch->result = watch->accepted ? AXOLOTY_STREAM_RETIRED : AXOLOTY_STREAM_UNTOUCHED;
        }
        return _Z_ERR_TRANSPORT_TX_FAILED;
    }
    size_t accepted = 0;
    for (size_t i = 0; i < _z_wbuf_len_iosli(buffer); ++i) {
        _z_slice_t bytes = _z_iosli_to_bytes(_z_wbuf_get_iosli(buffer, i));
        size_t left = bytes.len;
        while (left > 0) {
            errno = 0;
            size_t written = write(link, bytes.start + (bytes.len - left), left, socket);
            bool failed = written == SIZE_MAX || written > left;
            if (!failed) accepted += written;
            if (!failed && (written == left || !streamed)) {
                left -= written;
                continue;
            }
            if (!streamed) return _Z_ERR_TRANSPORT_TX_FAILED;
            bool would_block = failed && (errno == EAGAIN || errno == EWOULDBLOCK);
            bool earlier = accepted > 0 || (watch && watch->accepted > 0);
            if (would_block && !earlier) {
                if (watch) watch->result = AXOLOTY_STREAM_BLOCKED;
            } else {
                axoloty_stream_retire((_z_link_t *)link);
                if (watch) watch->result = AXOLOTY_STREAM_RETIRED;
            }
            return _Z_ERR_TRANSPORT_TX_FAILED;
        }
    }
    if (watch) {
        watch->accepted += accepted;
        watch->result = AXOLOTY_STREAM_WRITTEN;
    }
    return _Z_RES_OK;
}
