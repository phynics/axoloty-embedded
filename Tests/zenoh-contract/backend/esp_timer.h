// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_EMBEDDED_CONTRACT_ESP_TIMER_H
#define AXOLOTY_EMBEDDED_CONTRACT_ESP_TIMER_H

#include <stdint.h>
#include <time.h>

/// Host stand-in for the one SDK call the zenoh-pico backend makes.
static inline int64_t esp_timer_get_time(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (int64_t)now.tv_sec * 1000000 + now.tv_nsec / 1000;
}

#endif
