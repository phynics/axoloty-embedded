// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// TCP redirects for zenoh-pico 1.10.2. The ESP32 implementation ignores
// the socket timeout and blocks the executor that also runs the lease.
#include <errno.h>
#include <netdb.h>
#include <netinet/tcp.h>
#include <sys/poll.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <unistd.h>

#include "zenoh-pico.h"
#include "zenoh-pico/link/transport/socket.h"
#include "zenoh-pico/link/transport/tcp.h"
#include "zenoh-pico/transport/manager.h"
#include "tcp_deadline.h"

__typeof__(_z_new_transport) axoloty_new_transport;

__typeof__(_z_tcp_open) axoloty_tcp_open;
__typeof__(_z_tcp_read_exact) axoloty_tcp_read_exact;

// read_exact receives only a descriptor. Connect and both replies run
// synchronously on one task. Give each concurrent attempt its own clock
// until _z_new_transport returns, including on errors. Only the owning
// task accesses started. Never retain or look up a recycled descriptor.
typedef struct {
    uintptr_t owner;
    z_clock_t started;
} OpenAttempt;
static OpenAttempt attempts[AXOLOTY_TCP_OPEN_SLOTS];

z_result_t axoloty_new_transport(_z_transport_t *transport, const _z_id_t *id, const _z_string_t *locator,
                                 z_whatami_t mode, int op, const _z_config_t *config, _z_runtime_t *runtime) {
    uintptr_t task = (uintptr_t)_z_task_current_id();
    if (!task) return _Z_ERR_TRANSPORT_OPEN_FAILED;
    for (unsigned i = 0; i < AXOLOTY_TCP_OPEN_SLOTS; ++i) {
        uintptr_t idle = 0;
        if (!__atomic_compare_exchange_n(&attempts[i].owner, &idle, task, false,
                                         __ATOMIC_ACQUIRE, __ATOMIC_RELAXED)) continue;
        attempts[i].started = z_clock_now();
        z_result_t result = _z_new_transport(transport, id, locator, mode, op, config, runtime);
        __atomic_store_n(&attempts[i].owner, 0, __ATOMIC_RELEASE);
        return result;
    }
    return _Z_ERR_TRANSPORT_OPEN_FAILED;
}

// Leave one socket interval for scheduler rounding and failure cleanup.
static int remaining_ms(void) {
    const unsigned limit = ZENOH_PICO_OPEN_DEADLINE_MS - Z_CONFIG_SOCKET_TIMEOUT;
    uintptr_t task = (uintptr_t)_z_task_current_id();
    for (unsigned i = 0; i < AXOLOTY_TCP_OPEN_SLOTS; ++i) {
        if (__atomic_load_n(&attempts[i].owner, __ATOMIC_RELAXED) != task) continue;
        unsigned long elapsed = z_clock_elapsed_ms(&attempts[i].started);
        return elapsed < limit ? (int)(limit - elapsed) : 0;
    }
    return 0;
}

static bool connect_within(int fd, const struct addrinfo *address) {
    if (connect(fd, address->ai_addr, address->ai_addrlen) == 0) return true;
    if (errno != EINPROGRESS) return false;
    struct pollfd pending = {.fd = fd, .events = POLLOUT};
    int ready;
    do {
        ready = poll(&pending, 1, remaining_ms());
    } while (ready < 0 && errno == EINTR && remaining_ms());
    int error = 0;
    socklen_t size = sizeof error;
    return ready == 1 && (pending.revents & POLLOUT) &&
           getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 && !error;
}

z_result_t axoloty_tcp_open(_z_sys_net_socket_t *sock, const _z_sys_net_endpoint_t endpoint, uint32_t timeout) {
    // An endpoint override must not disable the timeout or starve the lease.
    if (!timeout || timeout > Z_CONFIG_SOCKET_TIMEOUT) timeout = Z_CONFIG_SOCKET_TIMEOUT;
    struct timeval interval = {.tv_usec = timeout * 1000};
    int on = 1;
    sock->_fd = -1;
    for (const struct addrinfo *it = endpoint._iptcp; it && remaining_ms(); it = it->ai_next) {
        int fd = socket(it->ai_family, it->ai_socktype, it->ai_protocol);
        if (fd < 0) continue;
        sock->_fd = fd;
        if (setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &on, sizeof on) == 0 &&
            setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &on, sizeof on) == 0 &&
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &interval, sizeof interval) == 0 &&
#ifdef AXOLOTY_PROBE_SEND_TIMEOUT
            // Diagnostic only. A short write can leave the stream incomplete.
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &(struct timeval){.tv_usec = 250000},
                       sizeof(struct timeval)) == 0 &&
#endif
            _z_socket_set_blocking(sock, false) == _Z_RES_OK && connect_within(fd, it) &&
            _z_socket_set_blocking(sock, true) == _Z_RES_OK) {
            return _Z_RES_OK;
        }
        close(fd);
        sock->_fd = -1;
    }
    return _Z_ERR_TRANSPORT_OPEN_FAILED;
}

// Only handshake reads use read_exact. Returning SIZE_MAX after a partial
// prefix makes common/rx.c start a NEW prefix. Keep the offset over idle
// intervals instead. Zero ends either read with a retryable RX failure.
size_t axoloty_tcp_read_exact(_z_sys_net_socket_t sock, uint8_t *bytes, size_t length) {
    size_t used = 0;
    while (used < length) {
        if (remaining_ms() < Z_CONFIG_SOCKET_TIMEOUT) return 0;
        ssize_t count = recv(sock._fd, bytes + used, length - used, 0);
        if (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR)) continue;
        if (count <= 0) return 0;
        used += (size_t)count;
    }
    return used;
}
