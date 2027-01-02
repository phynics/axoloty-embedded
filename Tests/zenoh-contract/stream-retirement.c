// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// Stream retirement through the carrier table (#239).
//
// Everything under the table is the production source: the Swift carrier, the
// C table, the facade, the platform's transport lock and stream writer, and the
// pinned zenoh-pico with the firmware's options, against a real router. Only
// `send` is wrapped. It can cut one write of the carrier's publish short, or
// fail it after some bytes left, and it counts every later write on that
// stream. The socket itself stays open and writable, which is the early-resume
// case: the stream looks sound after a partial write, and nothing may use it.
//
// A second session, opened on the facade directly, is the peer. It shows that
// the carrier's subscription works on the new stream and that the
// indeterminate publish is not sent again.
//
// Usage: stream-retirement ROUTER-PORT

#define _GNU_SOURCE
#include <errno.h>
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

#define RECOVERY_LIMIT_MS 20000u
#define TEST_LIMIT_S 120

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

typedef enum { WRITE_WHOLE, WRITE_SHORT, WRITE_ERROR_AFTER_BYTES, WRITE_WOULD_BLOCK } WriteScript;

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
static void retire_and_recover(WriteScript how, const char *lost, const char *after,
                               axoloty_zenoh_session_t *peer, axoloty_zenoh_subscription_t *peer_subscription) {
    int32_t status = 0;
    axoloty_link_state_v1 before = link_state();
    require(before.state == AXOLOTY_LINK_CONNECTED, "the link is not connected before the partial write");

    axoloty_publish_result_v1 result = publish(how, lost, &status);
    uint64_t stream = publish_stream;
    require(status == AXOLOTY_ABI_STATUS_FAILED && result.outcome == AXOLOTY_PUBLISH_INDETERMINATE &&
            result.reason == AXOLOTY_PUBLISH_REASON_TRANSPORT_FAILURE,
            "a partial write reported status %d, outcome %d, reason %u", status, result.outcome, result.reason);
    require(publish_sends == 1 && stream != 0 && stream == atomic_load(&retired_stream),
            "the partial write was not one write on the carrier's stream");
    atomic_store(&writes_on_retired_stream, 0);

    // The socket is open and writable. The carrier must not use it.
    result = publish(WRITE_WHOLE, "must-not-leave", &status);
    require(status == AXOLOTY_ABI_STATUS_FAILED && result.outcome == AXOLOTY_PUBLISH_REFUSED &&
            result.reason == AXOLOTY_PUBLISH_REASON_OFFLINE && publish_sends == 0,
            "a publish on the retired stream reported outcome %d, reason %u after %u writes",
            result.outcome, result.reason, publish_sends);
    require(table->publish(table->context, carrier_key, sizeof(carrier_key) - 1, NULL, 0) == AXOLOTY_ABI_STATUS_FAILED,
            "the v1 publish used the retired stream");
    axoloty_link_state_v1 retired = link_state();
    if (retired.generation == before.generation) {
        // The state query probes a sound link with a keep-alive. Not this one.
        require(retired.state == AXOLOTY_LINK_RECOVERING, "the retired stream reported link state %u", retired.state);
        require(table->wait_for_reconnect(table->context, 0) == AXOLOTY_ABI_STATUS_FAILED,
                "the v1 wait counted a router on the retired stream");
    }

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
    require(argc == 2, "usage: stream-retirement ROUTER-PORT");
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
    retire_and_recover(WRITE_SHORT, "lost-to-a-short-write", "after-short-write", peer, peer_subscription);
    current_case = "error after accepted bytes, early resume";
    retire_and_recover(WRITE_ERROR_AFTER_BYTES, "lost-to-a-late-error", "after-late-error", peer, peer_subscription);

    current_case = "teardown";
    require(table->disconnect(table->context) == AXOLOTY_ABI_STATUS_OK, "the carrier did not disconnect");
    axoloty_link_state_v1 closed = link_state();
    require(closed.state == AXOLOTY_LINK_CLOSED, "after the disconnect the link state is %u", closed.state);
    require(axoloty_zenoh_close(peer) == AXOLOTY_ZENOH_OK, "the peer did not close");
    puts("PASS stream retirement through the carrier table: would-block, short write and late error, "
         "early resume, new stream, replay and no resend");
    return 0;
}
