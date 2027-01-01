// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The lock order and the reason for this file are in transport_lock.h.
#include "transport_lock.h"

#include "zenoh-pico/net/session.h"
#include "zenoh-pico/session/utils.h"
#include "zenoh-pico/transport/common/tx.h"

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
    _z_session_transport_mutex_lock(_Z_RC_IN_VAL(&session));
    _z_fut_fn_result_t result = _z_client_reopen_task_fn(transport, executor);
#ifdef AXOLOTY_BACKGROUND_PUBLISH
    __atomic_fetch_add(&generation, 1, __ATOMIC_RELEASE);
#endif
    _z_session_transport_mutex_unlock(_Z_RC_IN_VAL(&session));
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
