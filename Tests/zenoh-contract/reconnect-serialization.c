// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The facade against zenoh-pico's reconnect (#218).
//
// The backend connects to a real router through a relay in this program, which
// can cut the connection or accept a new one and stay silent. Linker wraps stop
// zenoh-pico's executor inside a reconnect: before the first replayed
// declaration, before a failed replay frees the transport, or before the lease
// or keep-alive task frees a lost one. While it is stopped, no application call
// may reach the transport. A second session goes straight to the router and
// publishes what the first one must receive.
//
// The wraps are for this test only. Every wait has a limit, so a deadlock fails.
//
// Usage: reconnect-serialization ROUTER-PORT

#include <arpa/inet.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "axoloty_zenoh.h"
#include "zenoh-pico.h"
#include "zenoh-pico/net/session.h"
#include "zenoh-pico/transport/common/tx.h"
#include "zenoh-pico/transport/unicast.h"

// A publish and a router count wait 50 ms for the lock. This leaves room for a
// loaded machine and is half of the 1,000 ms report gap limit.
#define PROMPT_MS 500.0
#define STEP_LIMIT_MS 15000.0
#define TEST_LIMIT_S 180

static const char *current_case = "setup";
static atomic_int failures;

static double now_ms(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec * 1e3 + (double)now.tv_nsec / 1e6;
}

static void sleep_ms(long ms) {
    struct timespec pause = {ms / 1000, (ms % 1000) * 1000000};
    nanosleep(&pause, NULL);
}

// A failed expectation is reported and the test goes on.
__attribute__((format(printf, 2, 3)))
static bool expect(bool holds, const char *format, ...) {
    if (holds) return true;
    atomic_fetch_add(&failures, 1);
    va_list arguments;
    va_start(arguments, format);
    fprintf(stderr, "FAIL %s: ", current_case);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
    return false;
}

// Nothing after a missed step means anything, and a task may still be blocked.
static void require(bool holds, const char *what) {
    if (expect(holds, "%s", what)) return;
    _exit(1);
}

// Simulate a pending TCP connect before any handshake. Do not interfere
// with the relay or executor on other threads.
static _Thread_local bool stall_connect;
static _Thread_local int pending_fd = -1;
static _Thread_local int poll_budget_ms;
int __real_connect(int, const struct sockaddr *, socklen_t);
int __real_poll(struct pollfd *, nfds_t, int);

int __wrap_connect(int fd, const struct sockaddr *addr, socklen_t len) {
    if (!stall_connect) return __real_connect(fd, addr, len);
    int flags = fcntl(fd, F_GETFL);
    require(flags >= 0 && (flags & O_NONBLOCK), "TCP connect could block");
    pending_fd = fd;
    errno = EINPROGRESS;
    return -1;
}

int __wrap_poll(struct pollfd *fds, nfds_t n, int timeout) {
    if (!stall_connect || n != 1 || fds[0].fd != pending_fd) return __real_poll(fds, n, timeout);
    require(fds[0].events & POLLOUT, "connect must wait for writability");
    poll_budget_ms = timeout;
    fds[0].revents = 0;
    return 0;
}

static void out_of_time(int signal) {
    (void)signal;
    static const char message[] = "FAIL reconnect serialization: no result within the time limit, in case: ";
    (void)!write(STDERR_FILENO, message, sizeof(message) - 1);
    (void)!write(STDERR_FILENO, current_case, strlen(current_case));
    (void)!write(STDERR_FILENO, "\n", 1);
    _exit(1);
}

#define WAIT_FOR(condition, what)                                \
    do {                                                         \
        double wait_end = now_ms() + STEP_LIMIT_MS;              \
        while (!(condition) && now_ms() < wait_end) sleep_ms(5); \
        require((condition), "timed out waiting for " what);     \
    } while (0)

// --- The relay ----------------------------------------------------------------

typedef enum { RELAY_FORWARD, RELAY_SILENT, RELAY_DISCARD, RELAY_SPLIT } RelayMode;
static atomic_int relay_mode = RELAY_FORWARD;
static atomic_bool relay_cut;
static atomic_int relay_accepted;
static int relay_listener;
static uint16_t router_port;

static int close_socket(int fd, bool reset) {
    // A reset makes the backend's next send fail, as on a link that is gone.
    struct linger now = {1, 0};
    if (reset) setsockopt(fd, SOL_SOCKET, SO_LINGER, &now, sizeof now);
    if (fd >= 0) close(fd);
    return -1;
}

static struct sockaddr_in local_address(uint16_t port) {
    struct sockaddr_in address = {.sin_family = AF_INET, .sin_port = htons(port)};
    address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    return address;
}

// Split one server batch inside its length and inside its body. Both
// pauses exceed SO_RCVTIMEO. This can be an ACK or a subscribed sample.
static bool pump(int from, int to, bool split) {
    char bytes[4096];
    ssize_t count = recv(from, bytes, sizeof bytes, 0);
    if (to < 0) return count > 0; // Discard without closing the client's stream.
    static unsigned offset;
    for (ssize_t sent = 0; sent < count;) {
        ssize_t part = send(to, bytes + sent, split ? 1 : (size_t)(count - sent), MSG_NOSIGNAL);
        if (part <= 0) return false;
        sent += part;
        if (split) {
            ++offset;
            if (offset == 1 || offset == 3) sleep_ms(180);
            if (offset == 3) {
                offset = 0;
                split = false;
                atomic_store(&relay_mode, RELAY_FORWARD);
            }
        }
    }
    return count > 0;
}

static void *run_relay(void *unused) {
    (void)unused;
    int client = -1, router = -1;
    for (;;) {
        if (atomic_exchange(&relay_cut, false)) {
            client = close_socket(client, true);
            router = close_socket(router, false);
        }
        RelayMode mode = atomic_load(&relay_mode);
        bool forward = mode == RELAY_FORWARD || mode == RELAY_SPLIT;
        if (mode == RELAY_DISCARD && router >= 0) router = close_socket(router, false);
        if (client >= 0 && router < 0 && forward) {
            struct sockaddr_in address = local_address(router_port);
            router = socket(AF_INET, SOCK_STREAM, 0);
            require(connect(router, (struct sockaddr *)&address, sizeof address) == 0, "the relay cannot reach the router");
        }
        // poll() ignores a negative descriptor.
        struct pollfd ready[3] = {{client < 0 ? relay_listener : -1, POLLIN, 0},
                                  {mode == RELAY_SILENT ? -1 : client, POLLIN, 0},
                                  {router, POLLIN, 0}};
        poll(ready, 3, 5);
        if (ready[0].revents) {
            client = accept(relay_listener, NULL, NULL);
            atomic_fetch_add(&relay_accepted, 1);
        }
        if ((ready[1].revents && !pump(client, router, false)) ||
            (ready[2].revents && !pump(router, client, atomic_load(&relay_mode) == RELAY_SPLIT))) {
            client = close_socket(client, true);
            router = close_socket(router, false);
        }
    }
    return NULL;
}

static uint16_t start_relay(void) {
    struct sockaddr_in address = local_address(0);
    socklen_t length = sizeof address;
    relay_listener = socket(AF_INET, SOCK_STREAM, 0);
    require(bind(relay_listener, (struct sockaddr *)&address, length) == 0 && listen(relay_listener, 4) == 0 &&
                getsockname(relay_listener, (struct sockaddr *)&address, &length) == 0,
            "the relay cannot listen");
    pthread_t thread;
    require(pthread_create(&thread, NULL, run_relay, NULL) == 0, "the relay did not start");
    return ntohs(address.sin_port);
}

static void cut_link(void) { atomic_store(&relay_cut, true); }

// --- The hooks in zenoh-pico --------------------------------------------------

typedef enum { STOP_NOWHERE, STOP_IN_REPLAY, STOP_IN_REPLAY_CLEANUP, STOP_IN_TEARDOWN } StopPoint;

static _Thread_local bool is_application;  // Else zenoh-pico's executor.
static _Thread_local bool in_reopen;
static _Atomic(_z_session_t *) subject;  // The session behind the relay.
static atomic_bool learn_subject;

static atomic_int stop_at;
static atomic_bool stopped, resume;
static atomic_int overlaps;  // Application calls that reached the transport meanwhile.

static atomic_int replays_to_fail;
static atomic_int reopens;                  // Attempts that have started.
static atomic_int replayed_subscribers;     // In the attempt that started last.
static _Atomic double reopen_started, reopen_ended;

static void stop_here(StopPoint point) {
    if (is_application) return;
    int armed = (int)point;
    if (!atomic_compare_exchange_strong(&stop_at, &armed, STOP_NOWHERE)) return;
    atomic_store(&resume, false);
    atomic_store(&stopped, true);
    WAIT_FOR(atomic_load(&resume), "the test to resume the executor");
    atomic_store(&stopped, false);
}

static void note_transport_use(void) {
    if (is_application && atomic_load(&stopped)) atomic_fetch_add(&overlaps, 1);
}

__typeof__(_z_client_reopen_task_fn) __real__z_client_reopen_task_fn, __wrap__z_client_reopen_task_fn;
_z_fut_fn_result_t __wrap__z_client_reopen_task_fn(void *transport, _z_executor_t *executor) {
    in_reopen = true;
    atomic_store(&replayed_subscribers, 0);
    atomic_store(&reopen_started, now_ms());
    atomic_fetch_add(&reopens, 1);
    _z_fut_fn_result_t result = __real__z_client_reopen_task_fn(transport, executor);
    atomic_store(&reopen_ended, now_ms());
    in_reopen = false;
    return result;
}

__typeof__(_z_send_n_msg) __real__z_send_n_msg, __wrap__z_send_n_msg;
z_result_t __wrap__z_send_n_msg(_z_session_t *session, const _z_network_message_t *message,
                                z_reliability_t reliability, z_congestion_control_t congestion, void *peer) {
    if (is_application && atomic_exchange(&learn_subject, false)) atomic_store(&subject, session);
    if (session == atomic_load(&subject)) note_transport_use();
    if (in_reopen) {
        stop_here(STOP_IN_REPLAY);
        if (atomic_load(&replays_to_fail) > 0) {
            atomic_fetch_sub(&replays_to_fail, 1);
            return _Z_ERR_TRANSPORT_TX_FAILED;
        }
        if (message->_tag == _Z_N_DECLARE && message->_body._declare._decl._tag == _Z_DECL_SUBSCRIBER) {
            atomic_fetch_add(&replayed_subscribers, 1);
        }
    }
    return __real__z_send_n_msg(session, message, reliability, congestion, peer);
}

__typeof__(_z_transport_clear) __real__z_transport_clear, __wrap__z_transport_clear;
void __wrap__z_transport_clear(_z_transport_t *transport) {
    _z_session_t *session = atomic_load(&subject);
    if (session && transport == &session->_tp) stop_here(in_reopen ? STOP_IN_REPLAY_CLEANUP : STOP_IN_TEARDOWN);
    __real__z_transport_clear(transport);
}

// A router count starts here.
__typeof__(_zp_unicast_fetch_zid) __real__zp_unicast_fetch_zid, __wrap__zp_unicast_fetch_zid;
void __wrap__zp_unicast_fetch_zid(const _z_transport_t *transport, _z_closure_zid_t *callback) {
    _z_session_t *session = atomic_load(&subject);
    if (session && transport == &session->_tp) note_transport_use();
    __real__zp_unicast_fetch_zid(transport, callback);
}

// --- Application calls --------------------------------------------------------

static axoloty_zenoh_session_t *session, *publisher;

static axoloty_zenoh_result_t try_open(uint16_t port, axoloty_zenoh_session_t **opened) {
    char endpoint[32];
    int length = snprintf(endpoint, sizeof endpoint, "tcp/127.0.0.1:%u", port);
    axoloty_zenoh_config_t config = {.mode = AXOLOTY_ZENOH_MODE_CLIENT,
                                     .connect_endpoint = (const uint8_t *)endpoint,
                                     .connect_endpoint_length = (uint32_t)length};
    return axoloty_zenoh_open(&config, opened);
}

static axoloty_zenoh_session_t *open_session(uint16_t port) {
    axoloty_zenoh_session_t *opened = NULL;
    require(try_open(port, &opened) == AXOLOTY_ZENOH_OK, "the session did not open");
    return opened;
}

static axoloty_zenoh_result_t publish(axoloty_zenoh_session_t *from, const char *key) {
    static const uint8_t payload[] = {0xa0};
    return axoloty_zenoh_publish(from, (const uint8_t *)key, (uint32_t)strlen(key), payload, sizeof payload);
}

static axoloty_zenoh_subscription_t *subscribe(const char *key) {
    axoloty_zenoh_subscription_t *subscription = NULL;
    require(axoloty_zenoh_subscribe(session, (const uint8_t *)key, (uint32_t)strlen(key), &subscription) ==
                AXOLOTY_ZENOH_OK,
            "subscribe failed");
    return subscription;
}

static bool connected(void) {
    uint32_t count = 0;
    return axoloty_zenoh_connected_router_count(session, &count) == AXOLOTY_ZENOH_OK && count == 1;
}

// The router may still be learning the subscription, so publish repeatedly.
static void expect_delivery(axoloty_zenoh_subscription_t *subscription, const char *key) {
    static uint8_t received[AXOLOTY_ZENOH_MAX_KEY_BYTES], payload[AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES];
    double end = now_ms() + STEP_LIMIT_MS;
    while (now_ms() < end) {
        uint32_t key_length = 0, payload_length = 0;
        if (axoloty_zenoh_poll(session, subscription, received, sizeof received, &key_length, payload, sizeof payload,
                               &payload_length) == AXOLOTY_ZENOH_OK) {
            expect(key_length == strlen(key) && memcmp(received, key, key_length) == 0, "received another key");
            return;
        }
        // A split takes 360 ms. Avoid filling the queue with duplicate
        // deliveries while the relay holds part of the sample.
        bool splitting = atomic_load(&relay_mode) == RELAY_SPLIT;
        publish(publisher, key);
        sleep_ms(splitting ? 450 : 20);
    }
    expect(false, "no frame for %s arrived", key);
}

static void expect_recovery(axoloty_zenoh_subscription_t *subscription, const char *key) {
    WAIT_FOR(connected(), "the reconnect");
    expect_delivery(subscription, key);
}

// The link is down or not ready, so both calls say so, and neither waits it out.
static void expect_prompt_calls(void) {
    uint32_t count = 7;
    double started = now_ms();
    axoloty_zenoh_result_t result = axoloty_zenoh_connected_router_count(session, &count);
    double took = now_ms() - started;
    expect(result == AXOLOTY_ZENOH_OK && count == 0, "the router count returned %d with %u routers", (int)result, count);
    expect(took < PROMPT_MS, "the router count took %.0f ms", took);
    started = now_ms();
    result = publish(session, "a/one");
    took = now_ms() - started;
    expect(result == AXOLOTY_ZENOH_TRANSPORT_ERROR, "publish returned %d", (int)result);
    expect(took < PROMPT_MS, "publish took %.0f ms", took);
}

static void stop_executor(StopPoint point) {
    atomic_store(&overlaps, 0);
    atomic_store(&stop_at, point);
    cut_link();
    WAIT_FOR(atomic_load(&stopped), "the reconnect to reach the stop point");
}

static void resume_executor(void) {
    int reached = atomic_load(&overlaps);
    expect(reached == 0, "%d application calls reached the transport during the reconnect", reached);
    atomic_store(&resume, true);
    WAIT_FOR(!atomic_load(&stopped), "the executor to resume");
}

// One application call on another thread, for calls that are allowed to wait.
typedef struct {
    pthread_t thread;
    enum { CALL_SUBSCRIBE, CALL_UNSUBSCRIBE, CALL_CLOSE } kind;
    axoloty_zenoh_subscription_t *subscription;
    axoloty_zenoh_result_t result;
    atomic_bool returned;
} Call;

static void *run_call(void *context) {
    Call *call = context;
    is_application = true;
    switch (call->kind) {
        case CALL_SUBSCRIBE:
            call->result = axoloty_zenoh_subscribe(session, (const uint8_t *)"b/*", 3, &call->subscription);
            break;
        case CALL_UNSUBSCRIBE:
            call->result = axoloty_zenoh_unsubscribe(session, call->subscription);
            break;
        case CALL_CLOSE:
            call->result = axoloty_zenoh_close(session);
            break;
    }
    atomic_store(&call->returned, true);
    return NULL;
}

// Starts a call while the executor is stopped and checks that it waits.
static void start_waiting_call(Call *call) {
    require(pthread_create(&call->thread, NULL, run_call, call) == 0, "the call did not start");
    sleep_ms(200);
    bool returned = atomic_load(&call->returned);
    expect(!returned, "a call that must not lose work returned %d early", returned ? (int)call->result : 0);
}

static void finish_call(Call *call, axoloty_zenoh_result_t expected) {
    WAIT_FOR(atomic_load(&call->returned), "a waiting call to return");
    pthread_join(call->thread, NULL);
    expect(call->result == expected, "the call returned %d, expected %d", (int)call->result, (int)expected);
}

// Reconnects once more and counts the subscribers that the replay declares.
static void expect_replayed_subscribers(int expected) {
    int before = atomic_load(&reopens);
    cut_link();
    WAIT_FOR(atomic_load(&reopens) > before, "another reconnect");
    WAIT_FOR(connected(), "the reconnect");
    int replayed = atomic_load(&replayed_subscribers);
    expect(replayed == expected, "the replay declared %d subscribers, expected %d", replayed, expected);
}

static axoloty_zenoh_subscription_t *start_session(uint16_t relay_port) {
    session = open_session(relay_port);
    atomic_store(&learn_subject, true);
    axoloty_zenoh_subscription_t *subscription = subscribe("a/*");
    expect_delivery(subscription, "a/one");
    return subscription;
}

static void begin(const char *name) {
    current_case = name;
    printf("reconnect serialization: %s\n", name);
    fflush(stdout);
}

int main(int argc, char **argv) {
    if (argc != 2) return 64;
    router_port = (uint16_t)atoi(argv[1]);
    is_application = true;
    signal(SIGALRM, out_of_time);
    alarm(TEST_LIMIT_S);
    uint16_t relay_port = start_relay();
    begin("timeout waiting for a nonblocking TCP connect");
    stall_connect = true;
    axoloty_zenoh_result_t result = try_open(relay_port, &session);
    stall_connect = false;
    require(result == AXOLOTY_ZENOH_TRANSPORT_ERROR && !session, "timed-out connect returned a session");
    require(poll_budget_ms > 0 && poll_budget_ms <= 4900, "connect poll exceeded its socket budget");
    require(atomic_load(&relay_accepted) == 0, "unexpected handshake after connect timeout");

    begin("silent initial handshake");
    atomic_store(&relay_mode, RELAY_DISCARD);
    double started = now_ms();
    expect(try_open(relay_port, &session) == AXOLOTY_ZENOH_TRANSPORT_ERROR && !session,
           "a silent open must fail without a session");
    double elapsed = now_ms() - started;
    printf("silent open %.0f ms\n", elapsed);
    expect(elapsed > 4500 && elapsed <= 5000, "silent open took %.0f ms", elapsed);
    require(atomic_load(&relay_accepted) == 1, "relay did not accept the silent open");

    begin("split handshake and established batch across receive timeouts");
    publisher = open_session(router_port);
    atomic_store(&relay_mode, RELAY_SPLIT);
    session = open_session(relay_port);
    require(atomic_load(&relay_mode) == RELAY_FORWARD, "no split handshake");
    atomic_store(&learn_subject, true);
    axoloty_zenoh_subscription_t *first = subscribe("a/*");
    atomic_store(&relay_mode, RELAY_SPLIT);
    expect_delivery(first, "a/one");
    require(atomic_load(&relay_mode) == RELAY_FORWARD, "no split batch");

    begin("healthy idle across two negotiated leases without application probes");
    sleep_ms(5000);
    expect(atomic_load(&relay_accepted) == 2 && connected(), "idle session expired or reconnected");

    begin("silent established session and silent reopen");
    int previous = atomic_load(&reopens);
    started = now_ms();
    atomic_store(&relay_mode, RELAY_DISCARD);
    // The relay still ACKs all TCP data. Successful sends cannot renew the RX lease.
    while (atomic_load(&reopens) == previous && now_ms() - started < 5000) {
        publish(session, "outbound");
        sleep_ms(50);
    }
    require(atomic_load(&reopens) > previous, "two 2 s leases plus scheduling margin passed without a reopen");
    WAIT_FOR(atomic_load(&relay_accepted) > 2, "the silent reopen");
    expect_prompt_calls();
    WAIT_FOR(atomic_load(&reopen_ended) > atomic_load(&reopen_started), "the silent reopen deadline");
    elapsed = atomic_load(&reopen_ended) - atomic_load(&reopen_started);
    printf("lease detection %.0f ms, silent reopen %.0f ms\n", atomic_load(&reopen_started) - started, elapsed);
    expect(elapsed > 4500 && elapsed <= 5000, "silent reopen took %.0f ms", elapsed);
    atomic_store(&relay_mode, RELAY_FORWARD);
    expect_recovery(first, "a/recovered");

    begin("successful replay");
    stop_executor(STOP_IN_REPLAY);
    expect_prompt_calls();
    resume_executor();
    expect_recovery(first, "a/one");

    begin("lost transport teardown");
    stop_executor(STOP_IN_TEARDOWN);
    expect_prompt_calls();
    resume_executor();
    expect_recovery(first, "a/one");

    begin("failed replay and its cleanup");
    atomic_store(&replays_to_fail, 1);
    stop_executor(STOP_IN_REPLAY_CLEANUP);
    expect_prompt_calls();
    int attempts = atomic_load(&reopens);
    resume_executor();
    WAIT_FOR(atomic_load(&reopen_ended) > atomic_load(&reopen_started), "the failed attempt to end");
    double failed_at = atomic_load(&reopen_ended);
    WAIT_FOR(atomic_load(&reopens) > attempts, "the next attempt");
    double delay = atomic_load(&reopen_started) - failed_at;
    expect(delay > 900.0 && delay < 5000.0, "the next attempt came after %.0f ms, expected about 1000", delay);
    expect_recovery(first, "a/one");

    begin("subscribe during a replay");
    Call call = {.kind = CALL_SUBSCRIBE};
    stop_executor(STOP_IN_REPLAY);
    start_waiting_call(&call);
    resume_executor();
    finish_call(&call, AXOLOTY_ZENOH_OK);
    axoloty_zenoh_subscription_t *second = call.subscription;
    expect_recovery(second, "b/one");
    expect_replayed_subscribers(2);
    expect_delivery(second, "b/one");

    begin("unsubscribe during a replay");
    call = (Call){.kind = CALL_UNSUBSCRIBE, .subscription = second};
    stop_executor(STOP_IN_REPLAY);
    start_waiting_call(&call);
    resume_executor();
    finish_call(&call, AXOLOTY_ZENOH_OK);
    expect_recovery(first, "a/one");
    expect_replayed_subscribers(1);

    // There is no link to send the undeclare on, so the call reports that, as it
    // does in every outage. The next link must not bring the subscription back.
    begin("unsubscribe during a failed replay");
    call = (Call){.kind = CALL_UNSUBSCRIBE, .subscription = subscribe("b/*")};
    atomic_store(&replays_to_fail, 1);
    stop_executor(STOP_IN_REPLAY_CLEANUP);
    start_waiting_call(&call);
    resume_executor();
    finish_call(&call, AXOLOTY_ZENOH_TRANSPORT_ERROR);
    expect_recovery(first, "a/one");
    expect_replayed_subscribers(1);

    begin("slow connect");
    atomic_store(&relay_mode, RELAY_SILENT);
    int accepted = atomic_load(&relay_accepted);
    cut_link();
    WAIT_FOR(atomic_load(&relay_accepted) > accepted, "a connection that gets no answer");
    sleep_ms(100);
    expect_prompt_calls();
    atomic_store(&relay_mode, RELAY_FORWARD);
    expect_recovery(first, "a/one");

    begin("close during a replay");
    call = (Call){.kind = CALL_CLOSE};
    stop_executor(STOP_IN_REPLAY);
    start_waiting_call(&call);
    resume_executor();
    // The unsubscribe that failed above used its handle up, so close skips it.
    finish_call(&call, AXOLOTY_ZENOH_OK);
    atomic_store(&subject, NULL);
    first = start_session(relay_port);

    begin("close during a failed replay");
    call = (Call){.kind = CALL_CLOSE};
    atomic_store(&replays_to_fail, 1);
    stop_executor(STOP_IN_REPLAY_CLEANUP);
    start_waiting_call(&call);
    resume_executor();
    finish_call(&call, AXOLOTY_ZENOH_TRANSPORT_ERROR);
    atomic_store(&subject, NULL);
    first = start_session(relay_port);

    begin("close during a slow connect");
    atomic_store(&relay_mode, RELAY_SILENT);
    accepted = atomic_load(&relay_accepted);
    call = (Call){.kind = CALL_CLOSE};
    cut_link();
    WAIT_FOR(atomic_load(&relay_accepted) > accepted, "a connection that gets no answer");
    sleep_ms(100);
    start_waiting_call(&call);
    cut_link();
    finish_call(&call, AXOLOTY_ZENOH_TRANSPORT_ERROR);
    atomic_store(&relay_mode, RELAY_FORWARD);
    atomic_store(&subject, NULL);
    first = start_session(relay_port);

    begin("normal close");
    expect(axoloty_zenoh_close(session) == AXOLOTY_ZENOH_OK, "the last session did not close cleanly");
    expect(axoloty_zenoh_close(publisher) == AXOLOTY_ZENOH_OK, "the publisher did not close cleanly");
    int failed = atomic_load(&failures);
    if (failed) fprintf(stderr, "reconnect serialization: %d failed expectations\n", failed);
    else puts("reconnect serialization passed");
    return failed ? 1 : 0;
}
