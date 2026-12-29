// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#pragma once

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
void sensor_probe_admit(uint32_t depth);
void sensor_probe_drop(void);
