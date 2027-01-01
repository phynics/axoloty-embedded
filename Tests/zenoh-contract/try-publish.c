// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Exercise the facade, z_put, pinned encoder and both locks. Script the last
// syscall after a real writable poll, and a separate failed replay.
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>
#include "zenoh_pico_facade.c"
#include "zenoh-pico/net/config.h"
#include "zenoh-pico/session/utils.h"
#include "zenoh-pico/transport/manager.h"
#include "zenoh-pico/transport/unicast/lease.h"
#include "zenoh-pico/transport/unicast/transport.h"

extern __typeof__(_z_client_reopen_task_fn) axoloty_transport_reopen;
extern __typeof__(axoloty_transport_lock_within) __real_axoloty_transport_lock_within;

// A bounded wait would pass the contention tests but stall the application.
static uint32_t expected_wait_ms;
bool __wrap_axoloty_transport_lock_within(const z_loaned_session_t *session, uint32_t wait_ms) {
    assert(wait_ms == expected_wait_ms);
    return __real_axoloty_transport_lock_within(session, wait_ms);
}

static _z_session_t client;
static axoloty_zenoh_session_t *session;
static int sockets[2];
static unsigned calls, block_at, short_at, route_error_at, controls;
static _z_session_t *reopening;
static bool checked_clear, check_copy;
static unsigned signals, disconnects;
static const uint8_t key[] = "test/publish";

static bool contains(const uint8_t *bytes, size_t length, const uint8_t *pattern, size_t count) {
    for (size_t i = 0; i + count <= length; ++i)
        if (memcmp(bytes + i, pattern, count) == 0) return true;
    return false;
}

ssize_t __real_send(int, const void *, size_t, int);
ssize_t __wrap_send(int fd, const void *bytes, size_t length, int flags) {
    assert(fd == sockets[0] && (flags & MSG_DONTWAIT));
    if (check_copy) {
        static const uint8_t binary[] = { 0, 91, 0, 42, 13 };
        assert(contains(bytes, length, binary, sizeof(binary)));
        assert(contains(bytes, length, key, sizeof(key) - 1));
        check_copy = false;
    }
    ++calls;
    if (calls == route_error_at) {
        assert(__real_send(fd, bytes, 1, flags) == 1);
        errno = EHOSTUNREACH;
        return -1;
    }
    if (calls == block_at) {
        errno = EAGAIN;
        return -1;
    }
    return __real_send(fd, bytes, calls == short_at ? 1 : length, flags);
}

static size_t control_write(const _z_link_t *link, const uint8_t *bytes, size_t length,
                            _z_sys_net_socket_t *peer) {
    assert(link && bytes && !peer);
    ++controls;
    return reopening ? SIZE_MAX : length;
}

// Fail replay of a cached declaration after successful synthetic open.
// Probe from another thread while the *real* clear frees the link. At this
// point the transmit mutex has already been destroyed.
static void *check_lifetime(void *arg) {
    (void)arg;
    assert(_z_mutex_rec_try_lock(&reopening->_mutex_transport) != _Z_RES_OK);
    return NULL;
}

static void inspect_clear(_z_link_t *link) {
    (void)link;
    pthread_t observer;
    assert(!pthread_create(&observer, NULL, check_lifetime, NULL));
    assert(!pthread_join(observer, NULL));
    checked_clear = true;
}

z_result_t __wrap__z_new_transport(_z_transport_t *transport, const _z_id_t *zid, const _z_string_t *locator,
                                   z_whatami_t mode, int op, const _z_config_t *config, _z_runtime_t *runtime) {
    (void)zid; (void)locator; (void)mode; (void)op; (void)config; (void)runtime;
    assert(transport == &reopening->_tp);
    _z_link_t *link = calloc(1, sizeof(*link));
    assert(link);
    link->_write_f = control_write;
    link->_close_f = inspect_clear;
    link->_mtu = Z_BATCH_UNICAST_SIZE;
    link->_cap._flow = Z_LINK_CAP_FLOW_STREAM;
    _z_transport_unicast_establish_param_t params = { ._batch_size = Z_BATCH_UNICAST_SIZE };
    return _z_unicast_transport_create(transport, link, &params);
}

static void failed_replay(void) {
    reopening = calloc(1, sizeof(*reopening));
    _z_id_t zid = {0};
    assert(reopening && !_z_session_init(reopening, &zid));
    assert(!_z_config_client(&reopening->_config, "tcp/127.0.0.1:7447"));
    _z_session_rc_t owner = _z_session_rc_new(reopening);
    assert(!_Z_RC_IS_NULL(&owner));
    _z_transport_common_t *tx = &reopening->_tp._transport._unicast._common;
    tx->_session = _z_session_rc_clone_as_weak(&owner);
    _z_network_message_t declaration;
    _z_n_msg_make_declare(&declaration, _z_make_decl_final(), _z_optional_id_make_none());
    _z_cache_declaration(reopening, &declaration);
    _z_n_msg_clear(&declaration);
    (void)axoloty_transport_reopen(tx, NULL);
    assert(controls == 2 && checked_clear && tx->_state == _Z_TRANSPORT_STATE_RECONNECTING);
    _z_client_reopen_task_drop(tx);
    _z_session_rc_drop(&owner);
}

// Stand in for the Swift v1 adapters. The actual C table, validated facade,
// pinned encoder, locks and worker handoff are used below.
uintptr_t zenoh_publish_task_id(void) { return (uintptr_t)pthread_self(); }
void zenoh_publish_worker_signal(void) { ++signals; }
bool zenoh_publish_worker_start(void) { return true; }
int32_t axoloty_zenoh_v1_publish(void *ctx, const uint8_t *topic, uint32_t n,
                                const uint8_t *payload, uint32_t len) {
    (void)ctx;
    return axoloty_zenoh_publish(session, topic, n, payload, len) == AXOLOTY_ZENOH_OK
        ? AXOLOTY_ABI_STATUS_OK : AXOLOTY_ABI_STATUS_FAILED;
}
int32_t axoloty_zenoh_v1_disconnect(void *ctx) {
    (void)ctx;
    ++disconnects;
    return AXOLOTY_ABI_STATUS_OK;
}
int32_t axoloty_zenoh_v1_connect(void *c, uint32_t ms) { (void)c; (void)ms; abort(); }
int32_t axoloty_zenoh_v1_reconnect(void *c, uint32_t ms) { (void)c; (void)ms; abort(); }
int32_t axoloty_zenoh_v1_supports_last_will(void *c, uint32_t *out) { (void)c; (void)out; abort(); }
int32_t axoloty_zenoh_v1_configure_last_will(void *c, const uint8_t *k, uint32_t n, const uint8_t *p, uint32_t l) {
    (void)c; (void)k; (void)n; (void)p; (void)l; abort();
}
int32_t axoloty_zenoh_v1_subscribe(void *c, const uint8_t *k, uint32_t n, uint32_t ms) {
    (void)c; (void)k; (void)n; (void)ms; abort();
}
int32_t axoloty_zenoh_v1_unsubscribe(void *c, const uint8_t *k, uint32_t n, uint32_t ms) {
    (void)c; (void)k; (void)n; (void)ms; abort();
}
// The Swift poll drives its keep-alive through the router count.
int32_t axoloty_zenoh_v1_poll(void *c, uint8_t *k, uint32_t n, uint32_t *a, uint8_t *p, uint32_t m, uint32_t *b) {
    (void)c; (void)k; (void)n; (void)p; (void)m; (void)b;
    return axoloty_zenoh_connected_router_count(session, a) == AXOLOTY_ZENOH_OK
        ? AXOLOTY_ABI_STATUS_NO_EVENT : AXOLOTY_ABI_STATUS_FAILED;
}
int axoloty_network_copy_topic(unsigned char *p, int n) { (void)p; (void)n; abort(); }
int axoloty_network_copy_payload(unsigned char *p, int n) { (void)p; (void)n; abort(); }

static int32_t publish(size_t length) {
    static const uint8_t payload[AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES] = {1};
    return zenoh_publisher.direct(NULL, key, sizeof(key) - 1, payload, length);
}

static void *worker(void *argument) {
    (void)argument;
    zenoh_publish_worker_step();
    zenoh_publish_worker_step(); // A stale wakeup cannot send the slot twice.
    return NULL;
}

static void background_tests(void) {
    const axoloty_carrier_v1 *table = axoloty_carrier_get_v1();
    const axoloty_publisher_v1 *ops = axoloty_carrier_publisher_v1(table);
    assert(ops == &zenoh_publisher);
    assert(ops->take_completion(NULL) == AXOLOTY_ABI_STATUS_NO_EVENT);
    uint8_t topic[] = "test/publish";
    uint8_t payload[] = { 0, 91, 0, 42, 13 };
    unsigned before = calls;
    assert(ops->background(NULL, topic, sizeof(topic) - 1, NULL, 1) == AXOLOTY_ABI_STATUS_INVALID_ARGUMENT);
    assert(ops->background(NULL, topic, sizeof(topic) - 1, payload, sizeof(payload)) == AXOLOTY_PUBLISH_QUEUED);
    memset(topic, 'x', sizeof(topic));
    memset(payload, 0, sizeof(payload));
    assert(calls == before && signals == 1);
    assert(ops->take_completion(NULL) == AXOLOTY_ABI_STATUS_NO_EVENT);
    assert(ops->background(NULL, key, sizeof(key) - 1, NULL, 0) == AXOLOTY_PUBLISH_REFUSED);
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED);
    assert(table->disconnect(NULL) == AXOLOTY_ABI_STATUS_FAILED);
    assert(table->connect(NULL, 1) == AXOLOTY_ABI_STATUS_FAILED);
    assert(table->wait_for_reconnect(NULL, 1) == AXOLOTY_ABI_STATUS_FAILED);
    assert(table->subscribe(NULL, key, sizeof(key) - 1, 1) == AXOLOTY_ABI_STATUS_FAILED);
    assert(table->unsubscribe(NULL, key, sizeof(key) - 1, 1) == AXOLOTY_ABI_STATUS_FAILED);
    assert(table->publish(NULL, key, sizeof(key) - 1, NULL, 0) == AXOLOTY_ABI_STATUS_FAILED);
    pthread_t sender;
    check_copy = true;
    assert(!pthread_create(&sender, NULL, worker, NULL));
    assert(!pthread_join(sender, NULL));
    assert(!check_copy && calls == before + 1 && signals == 1);
    assert(table->disconnect(NULL) == AXOLOTY_ABI_STATUS_FAILED && !disconnects);
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED);
    assert(ops->take_completion(NULL) == AXOLOTY_PUBLISH_ACCEPTED);
    assert(ops->take_completion(NULL) == AXOLOTY_ABI_STATUS_NO_EVENT);
    block_at = calls + 1;
    assert(ops->background(NULL, key, sizeof(key) - 1, NULL, 0) == AXOLOTY_PUBLISH_QUEUED);
    zenoh_publish_worker_step();
    assert(calls == block_at && ops->take_completion(NULL) == AXOLOTY_PUBLISH_REFUSED);
    assert(ops->background(NULL, key, sizeof(key) - 1, NULL, 0) == AXOLOTY_PUBLISH_QUEUED);
    failed_replay();
    reopening = NULL;
    zenoh_publish_worker_step();
    assert(calls == block_at && ops->take_completion(NULL) == AXOLOTY_PUBLISH_REFUSED);
    expected_wait_ms = ZENOH_PICO_TRANSPORT_WAIT_MS;
    assert(table->publish(NULL, key, sizeof(key) - 1, NULL, 0) == AXOLOTY_ABI_STATUS_OK && controls == 3);
    expected_wait_ms = 0;
    assert(table->disconnect(NULL) == AXOLOTY_ABI_STATUS_OK && disconnects == 1);
}

static void *contended(void *arg) {
    (void)arg;
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED);
    return NULL;
}

static uint32_t poll_routers(void) {
    uint32_t routers = 99;
    assert(axoloty_carrier_get_v1()->poll_one_event(NULL, NULL, 0, &routers, NULL, 0, NULL) ==
           AXOLOTY_ABI_STATUS_NO_EVENT);
    return routers;
}

static void *contended_poll(void *expected) {
    assert(poll_routers() == *(uint32_t *)expected);
    return NULL;
}

// The poll's keep-alive returns at once for each lock another task can hold.
static void check_busy_poll(pthread_mutex_t *mutex, uint32_t expected) {
    pthread_t caller;
    unsigned before = calls;
    assert(!pthread_mutex_lock(mutex));
    assert(!pthread_create(&caller, NULL, contended_poll, &expected));
    assert(!pthread_join(caller, NULL));
    assert(!pthread_mutex_unlock(mutex));
    assert(calls == before);
}

static void check_poll_keep_alive(_z_transport_common_t *tx) {
    unsigned ordinary = controls, before = calls;
    _z_zint_t reliable = tx->_sn_tx_reliable, best_effort = tx->_sn_tx_best_effort;
    tx->_transmitted = false;
    assert(poll_routers() == 1 && calls == before + 1 && tx->_transmitted);
    check_busy_poll(&tx->_mutex_tx, 1);
    check_busy_poll(&client._mutex_transport, 0);
    // A full socket already holds bytes for the router. Nothing is broken.
    tx->_transmitted = false;
    block_at = calls + 1;
    assert(poll_routers() == 1 && calls == block_at && !tx->_transmitted);
    assert(poll_routers() == 1 && tx->_transmitted);
    tx->_state = _Z_TRANSPORT_STATE_RECONNECTING;
    before = calls;
    assert(poll_routers() == 0 && calls == before);
    tx->_state = _Z_TRANSPORT_STATE_OPEN;
    // It takes no sequence number and never uses the writer that can wait.
    assert(controls == ordinary && tx->_sn_tx_reliable == reliable && tx->_sn_tx_best_effort == best_effort);
}

static void check_busy(pthread_mutex_t *mutex) {
    pthread_t caller;
    assert(!pthread_mutex_lock(mutex));
    assert(!pthread_create(&caller, NULL, contended, NULL));
    assert(!pthread_join(caller, NULL));
    assert(!pthread_mutex_unlock(mutex));
}

int main(void) {
    alarm(5); // A blocking lock or send is a test failure.
    session = zenoh_pico_session_reserve();
    assert(session);
    zenoh_pico_open_sessions[zenoh_pico_session_index(session)]._rc._val = &client;
    client._mode = Z_WHATAMI_CLIENT;
    client._tp._type = _Z_TRANSPORT_UNICAST_TYPE;
    _z_transport_unicast_t *unicast = &client._tp._transport._unicast;
    _z_transport_common_t *tx = &unicast->_common;
    assert(!_z_mutex_rec_init(&client._mutex_transport));
    assert(!_z_mutex_init(&tx->_mutex_tx));
    tx->_sn_res = 0xffff;
    tx->_wbuf = _z_wbuf_make(Z_BATCH_UNICAST_SIZE, false);
    tx->_state = _Z_TRANSPORT_STATE_OPEN;
    tx->_batch_state = _Z_BATCHING_IDLE;
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, sockets));
    _z_link_t link = { ._type = _Z_LINK_TYPE_TCP, ._write_f = control_write };
    link._cap._flow = Z_LINK_CAP_FLOW_STREAM;
    link._socket._tcp._sock._fd = sockets[0];
    tx->_link = &link;

    // Writable at the probe, blocked at the syscall. Do not consume
    // sequence space or suppress the next scheduled keep-alive.
    block_at = 1;
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED);
    assert(calls == 1 && !tx->_transmitted && !tx->_sn_tx_reliable && !tx->_sn_tx_best_effort);
    assert(!_zp_unicast_send_keep_alive(unicast) && controls == 1);
    check_busy(&tx->_mutex_tx);
    check_busy(&client._mutex_transport);
    tx->_state = _Z_TRANSPORT_STATE_RECONNECTING;
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED && calls == 1);
    tx->_state = _Z_TRANSPORT_STATE_OPEN;
    assert(publish(13) == AXOLOTY_PUBLISH_ACCEPTED && calls == 2);
    assert(publish(AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES) == AXOLOTY_PUBLISH_ACCEPTED && calls >= 5);

    check_poll_keep_alive(tx);
    assert(publish(13) == AXOLOTY_PUBLISH_ACCEPTED);

    // A positive short write leaves an incomplete length-prefixed batch.
    // No subsequent traffic, even control traffic, can append to it.
    short_at = calls + 1;
    assert(publish(13) == AXOLOTY_PUBLISH_INDETERMINATE && calls == short_at);
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED && calls == short_at);
    assert(_zp_unicast_send_keep_alive(unicast) < 0 && controls == 1);
    assert(poll_routers() == 0 && calls == short_at);

    // A replacement link may use the identical descriptor number. Also
    // exercise refusal after a whole fragment of a larger publication.
    close(sockets[0]);
    close(sockets[1]);
    assert(!socketpair(AF_UNIX, SOCK_STREAM, 0, sockets));
    assert(sockets[0] == link._socket._tcp._sock._fd);
    _z_link_t replacement = link;
    replacement._write_f = control_write;
    tx->_link = &replacement;
    assert(publish(13) == AXOLOTY_PUBLISH_ACCEPTED);
    block_at = calls + 2;
    assert(publish(AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES) == AXOLOTY_PUBLISH_INDETERMINATE);
    assert(calls == block_at && _zp_unicast_send_keep_alive(unicast) < 0 && controls == 1);
    // lwIP may report a route error after accepting a prefix.
    replacement._write_f = control_write;
    route_error_at = calls + 1;
    assert(publish(13) == AXOLOTY_PUBLISH_INDETERMINATE && calls == route_error_at);
    assert(_zp_unicast_send_keep_alive(unicast) < 0 && controls == 1);
    // A keep-alive can be cut short as well, and must stop the stream too.
    replacement._write_f = control_write;
    short_at = calls + 1;
    assert(poll_routers() == 0 && calls == short_at);
    assert(publish(13) == AXOLOTY_PUBLISH_REFUSED && calls == short_at);
    replacement._write_f = control_write;
    background_tests();
    close(sockets[0]);
    close(sockets[1]);
    _z_wbuf_clear(&tx->_wbuf);
    _z_mutex_drop(&tx->_mutex_tx);
    _z_mutex_rec_drop(&client._mutex_transport);
    zenoh_pico_session_release(session);
    puts("PASS direct publish, backpressure, fragments, poll keep-alive, worker ownership, completion and replay cleanup");
}
