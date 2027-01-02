// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// Stream retirement through the carrier table (#239).
//
// Everything under the table is the production source: the Swift carrier, the
// C table, the facade, the platform's transport lock and stream writer, and the
// pinned zenoh-pico with the firmware's options, against a real router. Only
// `send`, zenoh-pico's allocator, and the open, the close and the forgetting
// of a session's end are wrapped. The last three only record their order. The
// allocator can fail one
// allocation of a publish, or every allocation of a reopen attempt. `send` can cut one write of the carrier's publish short, or
// fail it after some bytes left, and it counts every later write on that
// stream. The socket itself stays open and writable, which is the early-resume
// case: the stream looks sound after a partial write, and nothing may use it.
//
// A second session, opened on the facade directly, is the peer. It shows that
// the carrier's subscription works on the new stream and that the
// indeterminate publish is not sent again.
//
// Usage: stream-retirement ROUTER-PORT ROUTER-PID

#define _GNU_SOURCE
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdarg.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#include "axoloty_carrier_v1.h"
#include "axoloty_zenoh.h"
#include "transport_lock.h"

#define RECOVERY_LIMIT_MS 20000u
#define TEST_LIMIT_S 240

static const char *current_case = "setup";

__attribute__((format(printf, 2, 3)))
static void require(bool holds, const char *format, ...) {
    if (holds) return;
    va_list arguments;
    va_start(arguments, format);
    fprintf(stderr, "FAIL stream retirement, %s: ", current_case);
    vfprintf(stderr, format, arguments);
    fputc('\n', stderr);
    va_end(arguments);
    _exit(1);
}

// --- What the Swift carrier takes from its platform ---------------------------

static char endpoint[64];

int axoloty_zenoh_copy_endpoint(unsigned char *buffer, int capacity) {
    int length = (int)strlen(endpoint);
    if (length > capacity) return -1;
    memcpy(buffer, endpoint, (size_t)length);
    return length;
}

int64_t esp_timer_get_time(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

uint32_t host_zenoh_scheduler_hz(void) { return 1000; }

void vTaskDelay(uint32_t ticks) {
    struct timespec pause = { ticks / 1000, (long)(ticks % 1000) * 1000000 };
    nanosleep(&pause, NULL);
}

int axoloty_network_copy_topic(unsigned char *buffer, int capacity) {
    (void)buffer;
    (void)capacity;
    abort();
}

int axoloty_network_copy_payload(unsigned char *buffer, int capacity) {
    (void)buffer;
    (void)capacity;
    abort();
}

// Embedded Swift seeds its hashing with this, and glibc before 2.36 lacks it.
__attribute__((weak)) void arc4random_buf(void *buffer, size_t length) {
    for (uint8_t *next = buffer; length > 0;) {
        size_t chunk = length < 256 ? length : 256;
        if (getentropy(next, chunk) != 0) abort();
        next += chunk;
        length -= chunk;
    }
}

// --- The scripted write ---------------------------------------------------------

typedef enum {
    WRITE_WHOLE,
    WRITE_SHORT,
    WRITE_ERROR_AFTER_BYTES,
    WRITE_WOULD_BLOCK,
    // The first batch of a fragmented publication leaves whole. The second
    // would block with no byte of its own accepted.
    WRITE_SECOND_WOULD_BLOCK
} WriteScript;

// Only the thread that publishes through the table sets these.
static _Thread_local bool publishing;
static _Thread_local WriteScript script;
static _Thread_local unsigned publish_sends;
static _Thread_local uint64_t publish_stream;
static _Thread_local int publish_errno;

// The stream that took a partial write, and the writes seen on it afterwards.
static atomic_ullong retired_stream;
static atomic_uint writes_on_retired_stream;

// A reopened link can reuse the descriptor number. The cookie is the stream.
static uint64_t stream_of(int fd) {
    uint64_t value = 0;
    socklen_t length = sizeof(value);
    return getsockopt(fd, SOL_SOCKET, SO_COOKIE, &value, &length) == 0 ? value : 0;
}

ssize_t __real_send(int fd, const void *data, size_t length, int flags);
ssize_t __wrap_send(int fd, const void *data, size_t length, int flags) {
    uint64_t stream = stream_of(fd);
    if (stream != 0 && stream == atomic_load(&retired_stream)) {
        atomic_fetch_add(&writes_on_retired_stream, 1);
    }
    if (!publishing) return __real_send(fd, data, length, flags);
    ++publish_sends;
    publish_stream = stream;
    WriteScript now = script;
    if (now == WRITE_SECOND_WOULD_BLOCK) {
        if (publish_sends == 1) {
            ssize_t sent = __real_send(fd, data, length, flags);
            require(sent == (ssize_t)length, "the first batch did not leave whole");
            return sent;
        }
        // The peer of this stream holds the first fragment of a message.
        script = WRITE_WHOLE;
        atomic_store(&retired_stream, stream);
        errno = EAGAIN;
        return -1;
    }
    script = WRITE_WHOLE;
    if (now == WRITE_WHOLE) {
        ssize_t sent = __real_send(fd, data, length, flags);
        if (sent < 0) publish_errno = errno;
        return sent;
    }
    if (now == WRITE_WOULD_BLOCK) {
        errno = EAGAIN;
        return -1;
    }
    // The peer of this stream now holds the start of a length-prefixed batch.
    size_t part = length / 3;
    require(part > 0 && __real_send(fd, data, part, flags) == (ssize_t)part, "the partial write itself failed");
    atomic_store(&retired_stream, stream);
    if (now == WRITE_SHORT) return (ssize_t)part;
    errno = EHOSTUNREACH;
    return -1;
}

// --- The scripted allocation ----------------------------------------------------

// The publishing thread fails its allocation number `fail_allocation_at`.
static _Thread_local unsigned fail_allocation_at;
static _Thread_local unsigned publish_allocations;
static _Thread_local bool allocation_failed;
// Every allocation of a reopen attempt fails while this is set.
static atomic_bool fail_reopen_allocations;
static pthread_t main_thread;
static pid_t router;

void *__real_z_malloc(size_t size);
void *__wrap_z_malloc(size_t size) {
    if (publishing && fail_allocation_at != 0 && ++publish_allocations == fail_allocation_at) {
        allocation_failed = true;
        return NULL;
    }
    if (atomic_load(&fail_reopen_allocations) && !pthread_equal(pthread_self(), main_thread) &&
        axoloty_transport_reopening()) return NULL;
    return __real_z_malloc(size);
}

// --- The end record across a close and an open ----------------------------------

// A reopen attempt can end while the close waits for the executor, and a later
// session can have the address of this one. So the backend must forget the end
// after the close has returned and again after an open, and the record must be
// clear each time. The order is checked here, on the calls themselves.
typedef enum { SESSION_OTHER, SESSION_IN_CLOSE, SESSION_CLOSED, SESSION_OPENED } SessionStep;
static SessionStep session_step;
static unsigned forgets_after_close, forgets_after_open, forgets_elsewhere;
static unsigned closes_of_an_ended_session;

z_result_t __real_z_open(z_owned_session_t *session, z_moved_config_t *config, const z_open_options_t *options);
z_result_t __wrap_z_open(z_owned_session_t *session, z_moved_config_t *config, const z_open_options_t *options) {
    z_result_t result = __real_z_open(session, config, options);
    session_step = result == 0 ? SESSION_OPENED : SESSION_OTHER;
    return result;
}

z_result_t __real_z_close(z_loaned_session_t *session, const z_close_options_t *options);
z_result_t __wrap_z_close(z_loaned_session_t *session, const z_close_options_t *options) {
    // An end that the session brings into its close is still recorded here.
    if (axoloty_transport_ended(session)) ++closes_of_an_ended_session;
    session_step = SESSION_IN_CLOSE;
    z_result_t result = __real_z_close(session, options);
    session_step = SESSION_CLOSED;
    return result;
}

void __real_axoloty_transport_forget_end(const z_loaned_session_t *session);
void __wrap_axoloty_transport_forget_end(const z_loaned_session_t *session) {
    __real_axoloty_transport_forget_end(session);
    require(!axoloty_transport_ended(session), "the end of a session is still recorded after it was forgotten");
    if (session_step == SESSION_CLOSED) ++forgets_after_close;
    else if (session_step == SESSION_OPENED) ++forgets_after_open;
    else ++forgets_elsewhere;
    session_step = SESSION_OTHER;
}

// --- The table --------------------------------------------------------------------

static const axoloty_carrier_v1 *table;
static const uint8_t carrier_key[] = "test/retirement/from-carrier";
static const uint8_t peer_key[] = "test/retirement/to-carrier";

static axoloty_publish_result_v1 publish(WriteScript how, const char *text, int32_t *status) {
    axoloty_publish_result_v1 result = { -1, 99 };
    script = how;
    publish_sends = 0;
    publish_stream = 0;
    publish_errno = 0;
    publish_allocations = 0;
    allocation_failed = false;
    publishing = true;
    *status = axoloty_carrier_publisher_v2(table)->publish(
        table->context, carrier_key, sizeof(carrier_key) - 1, (const uint8_t *)text, (uint32_t)strlen(text), &result);
    publishing = false;
    return result;
}

static axoloty_link_state_v1 link_state(void) {
    axoloty_link_state_v1 state = { 0, 0 };
    // Another task can hold the lock for a moment. That is no observation.
    for (int attempt = 0; attempt < 100; ++attempt) {
        if (axoloty_carrier_link_state_v1(table)(table->context, &state) == AXOLOTY_ABI_STATUS_OK) return state;
        vTaskDelay(20);
    }
    require(false, "the link state was never observed");
    return state;
}

// Polls one queue for up to `limit_ms` until a frame with `text` arrives, and
// fails on any frame that carries `never`.
static bool frame_arrives(bool from_table, axoloty_zenoh_session_t *peer, axoloty_zenoh_subscription_t *subscription,
                          const char *text, const char *never, unsigned limit_ms) {
    uint8_t key[256], payload[2048];
    for (unsigned waited = 0; waited <= limit_ms;) {
        uint32_t key_length = 0, payload_length = 0;
        bool frame = from_table
            ? table->poll_one_event(table->context, key, sizeof(key), &key_length, payload, sizeof(payload),
                                    &payload_length) == AXOLOTY_ABI_STATUS_OK
            : axoloty_zenoh_poll(peer, subscription, key, sizeof(key), &key_length, payload, sizeof(payload),
                                 &payload_length) == AXOLOTY_ZENOH_OK;
        if (!frame) {
            vTaskDelay(10);
            waited += 10;
            continue;
        }
        require(!never || payload_length != strlen(never) || memcmp(payload, never, payload_length) != 0,
                "the indeterminate publish \"%s\" was delivered", never);
        if (payload_length == strlen(text) && memcmp(payload, text, payload_length) == 0) return true;
    }
    return false;
}

// After a partial write: nothing may use the stream, however sound it looks.
// Then a new stream, a new generation, the replayed subscription, and no
// second copy of the indeterminate publish.
static void retire_and_recover(WriteScript how, unsigned sends, const char *lost, const char *after,
                               axoloty_zenoh_session_t *peer, axoloty_zenoh_subscription_t *peer_subscription) {
    int32_t status = 0;
    axoloty_link_state_v1 before = link_state();
    require(before.state == AXOLOTY_LINK_CONNECTED, "the link is not connected before the partial write");

    // The router stops answering until the checks on the retired stream are
    // done. No reopen can complete meanwhile, so each of them always runs.
    require(kill(router, SIGSTOP) == 0, "the router could not be stopped");
    axoloty_publish_result_v1 result = publish(how, lost, &status);
    uint64_t stream = publish_stream;
    require(status == AXOLOTY_ABI_STATUS_FAILED && result.outcome == AXOLOTY_PUBLISH_INDETERMINATE &&
            result.reason == AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE,
            "a partial write reported status %d, outcome %d, reason %u", status, result.outcome, result.reason);
    require(publish_sends == sends && stream != 0 && stream == atomic_load(&retired_stream),
            "the failed publish made %u writes on the carrier's stream, not %u", publish_sends, sends);
    atomic_store(&writes_on_retired_stream, 0);

    // The socket is open and writable. The carrier must not use it.
    result = publish(WRITE_WHOLE, "must-not-leave", &status);
    require(status == AXOLOTY_ABI_STATUS_FAILED && result.outcome == AXOLOTY_PUBLISH_REFUSED &&
            result.reason == AXOLOTY_PUBLISH_REASON_OFFLINE && publish_sends == 0,
            "a publish on the retired stream reported outcome %d, reason %u after %u writes",
            result.outcome, result.reason, publish_sends);
    require(table->publish(table->context, carrier_key, sizeof(carrier_key) - 1, NULL, 0) == AXOLOTY_ABI_STATUS_FAILED,
            "the v1 publish used the retired stream");
    // The state query and the v1 wait probe a sound link with a keep-alive.
    // Not this one.
    axoloty_link_state_v1 retired = link_state();
    require(retired.state == AXOLOTY_LINK_RECOVERING && retired.generation == before.generation,
            "the retired stream reported link state %u", retired.state);
    require(table->wait_for_reconnect(table->context, 0) == AXOLOTY_ABI_STATUS_FAILED,
            "the v1 wait counted a router on the retired stream");
    require(atomic_load(&writes_on_retired_stream) == 0, "a probe reached the retired stream");
    require(kill(router, SIGCONT) == 0, "the router could not be resumed");

    // The executor's keep-alive fails on the retired stream, frees the link and
    // reopens. Only the end of the replay changes the generation.
    //
    // zenohd can attach the new stream to the old transport while it closes
    // that transport, and then closes the new stream with it. That is a real
    // failure of a new stream. The carrier reports it, retires that stream too
    // when a write fails on it, and the next reconnect follows. An accepted
    // publish on such a stream can be lost, because accepted is a local
    // outcome. So the check follows the generations until one stream carries
    // traffic both ways. The carrier never returns to an earlier stream.
    uint32_t observed = before.generation;
    for (int round = 0;; ++round) {
        require(round < 5, "no stream carried traffic after five reconnects");
        uint32_t generation = observed;
        require(axoloty_carrier_wait_for_next_reconnect_v1(table)(table->context, observed, RECOVERY_LIMIT_MS,
                                                                  &generation) == AXOLOTY_ABI_STATUS_OK &&
                generation != observed, "no reconnect completed after the retirement");
        observed = generation;
        require(atomic_load(&writes_on_retired_stream) == 0,
                "%u writes reached the retired stream: a keep-alive, a close message or a publish",
                atomic_load(&writes_on_retired_stream));
        result = publish(WRITE_WHOLE, after, &status);
        require(publish_sends == 0 || (publish_stream != 0 && publish_stream != stream),
                "the publish after the reconnect used the old stream");
        if (status != AXOLOTY_ABI_STATUS_OK) {
            require(result.outcome == AXOLOTY_PUBLISH_INDETERMINATE || result.outcome == AXOLOTY_PUBLISH_REFUSED,
                    "a failed publish after the reconnect reported outcome %d", result.outcome);
            require(publish_sends == 0 || publish_errno == EPIPE || publish_errno == ECONNRESET,
                    "the publish after the reconnect failed on a stream that the router had not closed: "
                    "outcome %d, reason %u, errno %d", result.outcome, result.reason, publish_errno);
            continue;
        }
        require(result.outcome == AXOLOTY_PUBLISH_ACCEPTED && result.reason == AXOLOTY_PUBLISH_REASON_NONE,
                "an accepted publish reported outcome %d, reason %u", result.outcome, result.reason);
        // The peer gets the new publish and never the indeterminate one.
        if (!frame_arrives(false, peer, peer_subscription, after, lost, 1000)) continue;
        // The carrier's subscription was replayed on the new stream.
        require(axoloty_zenoh_publish(peer, peer_key, sizeof(peer_key) - 1, (const uint8_t *)after,
                                      (uint32_t)strlen(after)) == AXOLOTY_ZENOH_OK, "the peer could not publish");
        if (frame_arrives(true, NULL, NULL, after, NULL, 1000)) break;
    }
    axoloty_link_state_v1 recovered = link_state();
    require(recovered.state == AXOLOTY_LINK_CONNECTED && recovered.generation == observed &&
            recovered.generation != before.generation,
            "after the reconnect the link state is %u", recovered.state);
    require(atomic_load(&writes_on_retired_stream) == 0, "a late write reached the retired stream");
}

static void out_of_time(int signal) {
    (void)signal;
    static const char message[] = "FAIL stream retirement: no result within the time limit, in case: ";
    (void)!write(STDERR_FILENO, message, sizeof(message) - 1);
    (void)!write(STDERR_FILENO, current_case, strlen(current_case));
    (void)!write(STDERR_FILENO, "\n", 1);
    _exit(1);
}

int main(int argc, char **argv) {
    require(argc == 3, "usage: stream-retirement ROUTER-PORT ROUTER-PID");
    router = (pid_t)atoi(argv[2]);
    require(router > 1, "the router process is not named");
    main_thread = pthread_self();
    signal(SIGALRM, out_of_time);
    alarm(TEST_LIMIT_S);
    snprintf(endpoint, sizeof(endpoint), "tcp/127.0.0.1:%s", argv[1]);

    table = axoloty_carrier_get_v1();
    require(table && axoloty_carrier_publisher_v2(table) && axoloty_carrier_link_state_v1(table) &&
            axoloty_carrier_wait_for_next_reconnect_v1(table), "the table lacks the optional tail");
    require(table->connect(table->context, 5000) == AXOLOTY_ABI_STATUS_OK, "the carrier did not connect");
    require(table->subscribe(table->context, peer_key, sizeof(peer_key) - 1, 1000) == AXOLOTY_ABI_STATUS_OK,
            "the carrier did not subscribe");

    axoloty_zenoh_config_t config = {
        .mode = AXOLOTY_ZENOH_MODE_CLIENT, .connect_endpoint = (const uint8_t *)endpoint,
        .connect_endpoint_length = (uint32_t)strlen(endpoint)
    };
    axoloty_zenoh_session_t *peer = NULL;
    axoloty_zenoh_subscription_t *peer_subscription = NULL;
    require(axoloty_zenoh_open(&config, &peer) == AXOLOTY_ZENOH_OK, "the peer did not connect");
    require(axoloty_zenoh_subscribe(peer, carrier_key, sizeof(carrier_key) - 1, &peer_subscription) ==
            AXOLOTY_ZENOH_OK, "the peer did not subscribe");

    current_case = "sound link";
    int32_t status = 0;
    axoloty_link_state_v1 first = link_state();
    require(first.state == AXOLOTY_LINK_CONNECTED, "the first link state is %u", first.state);
    uint32_t generation = 0;
    require(axoloty_carrier_wait_for_next_reconnect_v1(table)(table->context, first.generation, 300, &generation) ==
            AXOLOTY_ABI_STATUS_NO_EVENT, "a sound link satisfied the wait for the next reconnect");
    // The router needs a moment to route the peer's subscription.
    for (int attempt = 0;; ++attempt) {
        axoloty_publish_result_v1 result = publish(WRITE_WHOLE, "before", &status);
        require(status == AXOLOTY_ABI_STATUS_OK && result.outcome == AXOLOTY_PUBLISH_ACCEPTED && publish_sends == 1,
                "a publish on the sound link was not accepted");
        uint8_t key[256], payload[2048];
        uint32_t key_length = 0, payload_length = 0;
        vTaskDelay(50);
        if (axoloty_zenoh_poll(peer, peer_subscription, key, sizeof(key), &key_length, payload, sizeof(payload),
                               &payload_length) == AXOLOTY_ZENOH_OK) break;
        require(attempt < 100, "the peer never received a publish");
    }

    // A write that would block with no byte accepted submits nothing. The
    // stream is whole, so it stays in use and no generation passes.
    current_case = "would-block";
    uint64_t sound_stream = publish_stream;
    axoloty_publish_result_v1 blocked = publish(WRITE_WOULD_BLOCK, "blocked", &status);
    require(status == AXOLOTY_ABI_STATUS_FAILED && blocked.outcome == AXOLOTY_PUBLISH_REFUSED &&
            blocked.reason == AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE && publish_sends == 1,
            "a write that would block reported outcome %d, reason %u", blocked.outcome, blocked.reason);
    axoloty_link_state_v1 whole = link_state();
    require(whole.state == AXOLOTY_LINK_CONNECTED && whole.generation == first.generation,
            "a refused write changed the link state to %u", whole.state);
    axoloty_publish_result_v1 next = publish(WRITE_WHOLE, "after-blocked", &status);
    require(status == AXOLOTY_ABI_STATUS_OK && next.outcome == AXOLOTY_PUBLISH_ACCEPTED &&
            publish_stream == sound_stream, "the stream was not reused after a write that accepted no byte");

    current_case = "short write, early resume";
    retire_and_recover(WRITE_SHORT, 1, "lost-to-a-short-write", "after-short-write", peer, peer_subscription);
    current_case = "error after accepted bytes, early resume";
    retire_and_recover(WRITE_ERROR_AFTER_BYTES, 1, "lost-to-a-late-error", "after-late-error", peer, peer_subscription);

    // A publication of two batches. The first leaves whole and the second
    // would block. Would-block alone is a refusal, but not after an earlier
    // batch of the same publication: the router holds an unfinished message.
    current_case = "would-block after a whole batch of the same publication";
    static char fragmented[1801];
    memset(fragmented, 'f', sizeof(fragmented) - 1);
    retire_and_recover(WRITE_SECOND_WOULD_BLOCK, 2, fragmented, "after-fragment", peer, peer_subscription);

    // A failure inside zenoh-pico before any write, on a sound link, is not
    // "offline". Each allocation of one publish fails in turn.
    current_case = "allocation failure before any write";
    axoloty_link_state_v1 sound = link_state();
    require(sound.state == AXOLOTY_LINK_CONNECTED, "the link is not connected before the allocation failures");
    unsigned failures = 0;
    for (unsigned at = 1;; ++at) {
        require(at < 200, "a publish still allocated after 200 failed allocations");
        fail_allocation_at = at;
        axoloty_publish_result_v1 starved = publish(WRITE_WHOLE, "starved", &status);
        fail_allocation_at = 0;
        if (!allocation_failed) {
            require(status == AXOLOTY_ABI_STATUS_OK, "a publish without a failed allocation was not accepted");
            break;
        }
        ++failures;
        if (status == AXOLOTY_ABI_STATUS_OK) continue;
        require(publish_sends == 0, "allocation %u failed after %u writes", at, publish_sends);
        require(starved.outcome == AXOLOTY_PUBLISH_REFUSED &&
                (starved.reason == AXOLOTY_PUBLISH_REASON_RESOURCE_EXHAUSTION ||
                 starved.reason == AXOLOTY_PUBLISH_REASON_UNKNOWN),
                "failed allocation %u before any write reported outcome %d, reason %u", at, starved.outcome,
                starved.reason);
    }
    require(failures > 0, "the publish made no allocation that could fail");
    axoloty_link_state_v1 still = link_state();
    require(still.state == AXOLOTY_LINK_CONNECTED && still.generation == sound.generation,
            "allocation failures changed the link state to %u", still.state);

    require(axoloty_zenoh_close(peer) == AXOLOTY_ZENOH_OK, "the peer did not close");

    // The router stops answering, so a reopen attempt holds the transport lock
    // for its whole handshake. A state query that finds the lock busy then
    // reports recovering from the attempt itself, without a probe.
    current_case = "state query during a reopen attempt";
    axoloty_link_state_v1 before = link_state();
    require(before.state == AXOLOTY_LINK_CONNECTED, "the link is not connected before the router stops");
    require(kill(router, SIGSTOP) == 0, "the router could not be stopped");
    axoloty_publish_result_v1 cut = publish(WRITE_SHORT, "lost-before-the-stop", &status);
    require(cut.outcome == AXOLOTY_PUBLISH_INDETERMINATE, "the short write reported outcome %d", cut.outcome);
    bool during = false;
    for (int attempt = 0; attempt < 3000 && !during; ++attempt) {
        if (!axoloty_transport_reopening()) {
            vTaskDelay(5);
            continue;
        }
        axoloty_link_state_v1 state = { 0, 0 };
        int32_t observed = axoloty_carrier_link_state_v1(table)(table->context, &state);
        // The answer counts only if the attempt held the lock for the whole query.
        if (!axoloty_transport_reopening()) continue;
        require(observed == AXOLOTY_ABI_STATUS_OK && state.state == AXOLOTY_LINK_RECOVERING &&
                state.generation == before.generation,
                "during a reopen attempt the state query returned status %d, state %u", observed, state.state);
        during = true;
    }
    require(during, "no state query ran during a reopen attempt");
    uint32_t unchanged = 0;
    require(axoloty_carrier_wait_for_next_reconnect_v1(table)(table->context, before.generation, 200, &unchanged) ==
            AXOLOTY_ABI_STATUS_NO_EVENT, "a reopen attempt without a router satisfied the wait");
    require(kill(router, SIGCONT) == 0, "the router could not be resumed");
    for (int attempt = 0;; ++attempt) {
        require(attempt < 1500, "the link did not return after the router resumed");
        axoloty_link_state_v1 state = link_state();
        if (state.state == AXOLOTY_LINK_CONNECTED && state.generation != before.generation) break;
        vTaskDelay(20);
    }

    // zenoh-pico ends its reopen attempts after an open error that it does not
    // retry. Every allocation of the attempt fails here. No reconnect can
    // follow, so the carrier reports closed and not recovering.
    current_case = "reopen attempts ended";
    // The router can drop the stream that followed its stop, as after any
    // reconnect. Then a reopen attempt is already due and the publish is
    // refused. Either way the next attempt finds no memory.
    atomic_store(&fail_reopen_allocations, true);
    before = link_state();
    require(before.state != AXOLOTY_LINK_CLOSED, "the link is closed before the last retirement");
    cut = publish(WRITE_SHORT, "lost-before-the-end", &status);
    require(cut.outcome == AXOLOTY_PUBLISH_INDETERMINATE || cut.outcome == AXOLOTY_PUBLISH_REFUSED,
            "the last publish reported outcome %d", cut.outcome);
    for (int attempt = 0;; ++attempt) {
        require(attempt < 1500, "the carrier never reported closed after its reopen attempts ended");
        axoloty_link_state_v1 state = link_state();
        require(state.generation == before.generation, "a reopen without memory completed");
        if (state.state == AXOLOTY_LINK_CLOSED) break;
        require(state.state == AXOLOTY_LINK_RECOVERING, "the ended link reported state %u", state.state);
        vTaskDelay(20);
    }
    struct timespec asked, answered;
    clock_gettime(CLOCK_MONOTONIC, &asked);
    require(axoloty_carrier_wait_for_next_reconnect_v1(table)(table->context, before.generation, RECOVERY_LIMIT_MS,
                                                              &unchanged) == AXOLOTY_ABI_STATUS_CLOSED,
            "the wait for the next reconnect did not report closed");
    clock_gettime(CLOCK_MONOTONIC, &answered);
    require(answered.tv_sec - asked.tv_sec < 2, "the wait for a reconnect that cannot follow used its deadline");
    cut = publish(WRITE_WHOLE, "after-the-end", &status);
    require(status == AXOLOTY_ABI_STATUS_FAILED && cut.outcome == AXOLOTY_PUBLISH_REFUSED && publish_sends == 0,
            "a publish after the end reported outcome %d, reason %u after %u writes", cut.outcome, cut.reason,
            publish_sends);
    atomic_store(&fail_reopen_allocations, false);
    vTaskDelay(2500);
    require(link_state().state == AXOLOTY_LINK_CLOSED, "the ended link reopened by itself");

    // The application disconnects and connects again. The new session does not
    // inherit the end of the old one.
    current_case = "new session after the end";
    unsigned ended_closes = closes_of_an_ended_session, after_close = forgets_after_close;
    unsigned after_open = forgets_after_open;
    (void)table->disconnect(table->context);
    require(closes_of_an_ended_session == ended_closes + 1, "the ended session did not bring its end into the close");
    require(forgets_after_close == after_close + 1, "the end was not forgotten after the close returned");
    require(link_state().state == AXOLOTY_LINK_CLOSED, "after the disconnect the link is not closed");
    require(table->connect(table->context, 5000) == AXOLOTY_ABI_STATUS_OK, "the carrier did not connect again");
    require(forgets_after_open == after_open + 1, "the end was not forgotten after the open returned");
    require(forgets_elsewhere == 0, "the end was forgotten before a close returned: %u times", forgets_elsewhere);
    require(link_state().state == AXOLOTY_LINK_CONNECTED, "the new session is not connected");
    require(table->subscribe(table->context, peer_key, sizeof(peer_key) - 1, 1000) == AXOLOTY_ABI_STATUS_OK,
            "the carrier did not subscribe again");
    cut = publish(WRITE_WHOLE, "new-session", &status);
    require(status == AXOLOTY_ABI_STATUS_OK && cut.outcome == AXOLOTY_PUBLISH_ACCEPTED,
            "the new session did not accept a publish");

    current_case = "teardown";
    require(table->disconnect(table->context) == AXOLOTY_ABI_STATUS_OK, "the carrier did not disconnect");
    axoloty_link_state_v1 closed = link_state();
    require(closed.state == AXOLOTY_LINK_CLOSED, "after the disconnect the link state is %u", closed.state);
    puts("PASS stream retirement through the carrier table: would-block, short write, late error and "
         "fragments, early resume, new stream, replay, no resend, allocation failure, reopen attempt and its end");
    return 0;
}
