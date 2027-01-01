// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// Linux diagnostic only. Keep the facade, encoding, transport and executor
// intact. Constrain the sender so a loopback TCP window fills in nine seconds.
#include <assert.h>
#include <errno.h>
#include <stdio.h>
#include <sys/socket.h>
#include <unistd.h>
#include "zenoh_pico_facade.c"

static _Thread_local bool publishing;
static _Thread_local int send_error;
static _Thread_local size_t sent, requested;

ssize_t __real_send(int fd, const void *data, size_t length, int flags);
ssize_t __wrap_send(int fd, const void *data, size_t length, int flags) {
    ssize_t n = __real_send(fd, data, length, flags);
    if (publishing) {
        requested = length;
        if (n < 0) send_error = errno;
        else sent = (size_t)n;
    }
    return n;
}

// A reopened link can reuse the same descriptor number.
static uint64_t cookie(int fd) {
    uint64_t value;
    socklen_t len = sizeof(value);
    assert(!getsockopt(fd, SOL_SOCKET, SO_COOKIE, &value, &len));
    return value;
}

static axoloty_zenoh_result_t publish(axoloty_zenoh_session_t *session) {
    static const uint8_t data[512] = {1};
    static const uint8_t key[] = "test/pressure";
    sent = requested = 0;
    send_error = 0;
    publishing = true;
    axoloty_zenoh_result_t result = axoloty_zenoh_publish(session, key, sizeof(key) - 1, data, sizeof(data));
    publishing = false;
    return result;
}

int main(int argc, char **argv) {
    assert(argc == 3);
    alarm(25);
    axoloty_zenoh_config_t config = {
        .mode = AXOLOTY_ZENOH_MODE_CLIENT, .connect_endpoint = (const uint8_t *)argv[1],
        .connect_endpoint_length = strlen(argv[1])
    };
    axoloty_zenoh_session_t *session = NULL;
    assert(axoloty_zenoh_open(&config, &session) == AXOLOTY_ZENOH_OK);
    const z_loaned_session_t *loan = session_loan(zenoh_pico_session_index(session));
    assert(axoloty_transport_lock_within(loan, 50));
    _z_transport_common_t *tx = &_Z_RC_IN_VAL(loan)->_tp._transport._unicast._common;
    int fd = tx->_link->_socket._tcp._sock._fd;
    uint64_t original = cookie(fd);
    int size = 2048;
    socklen_t len = sizeof(size);
    assert(!setsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, len));
    assert(!getsockopt(fd, SOL_SOCKET, SO_SNDBUF, &size, &len));
    struct timeval timeout;
    len = sizeof(timeout);
    assert(!getsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, &len));
    assert(timeout.tv_sec == 0 && timeout.tv_usec == (strcmp(argv[2], "control") ? 250000 : 0));
    axoloty_transport_unlock(loan);
    assert(publish(session) == AXOLOTY_ZENOH_OK);
    puts("ready");
    fflush(stdout);
    assert(getchar() == 'p');
    int64_t start = esp_timer_get_time(), longest = 0;
    unsigned attempts = 0;
    axoloty_zenoh_result_t result;
    do {
        int64_t before = esp_timer_get_time();
        result = publish(session);
        int64_t elapsed = esp_timer_get_time() - before;
        if (elapsed > longest) longest = elapsed;
        ++attempts;
        if (result != AXOLOTY_ZENOH_OK) break;
        usleep(66667);
    } while (esp_timer_get_time() - start < 9000000);
    assert(axoloty_transport_lock_within(loan, 50));
    bool open = tx->_state == _Z_TRANSPORT_STATE_OPEN && cookie(tx->_link->_socket._tcp._sock._fd) == original;
    axoloty_transport_unlock(loan);
    printf("%s sndbuf=%d attempts=%u max_us=%lld result=%d errno=%d bytes=%zu/%zu open=%d\n",
           argv[2], size, attempts, (long long)longest, result, send_error, sent, requested, open);
    fflush(stdout);
    assert(getchar() == 'u');
    if (!strcmp(argv[2], "control")) assert(result == AXOLOTY_ZENOH_OK && longest > 1000000);
    else {
        assert(result == AXOLOTY_ZENOH_TRANSPORT_ERROR && sent < requested);
        assert(sent > 0 || send_error == EAGAIN);
    }
    // Hold the recursive transport lock across both probes so neither can
    // move to a replacement between checking the cookie and sending.
    usleep(500000);
    assert(axoloty_transport_lock_within(loan, 50));
    bool same = tx->_state == _Z_TRANSPORT_STATE_OPEN && cookie(tx->_link->_socket._tcp._sock._fd) == original;
    uint32_t routers = 0;
    axoloty_zenoh_result_t probe = axoloty_zenoh_connected_router_count(session, &routers);
    result = publish(session);
    axoloty_transport_unlock(loan);
    printf("after resume same_stream=%d probe=%d routers=%u publish=%d bytes=%zu/%zu\n",
           same, probe, routers, result, sent, requested);
    axoloty_zenoh_close(session);
}
