// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#pragma once

// Hooks of the AXOLOTY_SENSOR_PROBES engineering image. Every caller compiles
// its call under that definition, so no other image references this header.
#include <stdint.h>

void sensor_probe_begin(uint32_t session);
void sensor_probe_serving(void);
void sensor_probe_poll(void);
void sensor_probe_delay_return(void);
void sensor_probe_sample(uint32_t readings, uint32_t free_heap, uint32_t minimum_heap,
                         uint32_t largest_block, uint32_t stack_remaining);
void sensor_probe_exit(void);
void sensor_probe_end(uint32_t readings);

void sensor_probe_worker(void);
void sensor_probe_spin(void);
void sensor_probe_watch_queue(void *queue);
// The kernel send hook of the MQTT receive queue. It runs under the queue lock.
void sensor_probe_admit(uint32_t depth);
void sensor_probe_drop(void);

void sensor_probe_boot(const void *agent, const void *object, const uint8_t *core_type,
                       const uint8_t *object_type, const uint8_t *channel);
void sensor_probe_sync(void);
void sensor_probe_publish_begin(uint32_t key, uint32_t payload);
void sensor_probe_publish_end(uint32_t sent);
void sensor_probe_reading_begin(void);
void sensor_probe_reading_end(uint32_t sequence, uint32_t value, uint64_t start, uint32_t sent);
// The Zenoh receive queue. The queue stays lock-free: these calls follow the
// claim and the release, and lock only the probe's own counters. `depth` is
// the occupancy that decided the claim, an upper bound of the occupancy at it.
void sensor_probe_gap(void);
void sensor_probe_reserve(uint32_t key, uint32_t payload, uint32_t depth);
void sensor_probe_consume(uint32_t key, uint32_t payload);
void sensor_probe_release(void);
