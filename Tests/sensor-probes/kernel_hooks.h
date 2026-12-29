// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#pragma once

// Forced into IDF 5.4's FreeRTOS C target only. Compare handles in RAM.
// No clock reads, allocation, stack scans or logging in scheduler context.
#include <stdint.h>

extern void *volatile sensor_main_task;
extern void *volatile sensor_worker_task;
extern void *volatile sensor_receive_queue;
extern volatile uint32_t sensor_main_ready;
extern volatile uint32_t sensor_worker_ready;
void sensor_probe_admit(uint32_t depth);

#define traceMOVED_TASK_TO_READY_STATE(task) do {                         \
    if ((task) == sensor_main_task && sensor_main_ready < UINT32_MAX)     \
        ++sensor_main_ready;                                             \
    if ((task) == sensor_worker_task && sensor_worker_ready < UINT32_MAX) \
        ++sensor_worker_ready;                                           \
} while (0)

#define traceTASK_DELETE(task) do {                       \
    if ((task) == sensor_worker_task) sensor_worker_task = 0; \
} while (0)

// xQueueGenericSend has found space and holds the queue lock. Only this
// static queue uses the probe. Its nonblocking sends never overwrite.
#define traceQUEUE_SEND(queue) do {                                    \
    if ((queue) == sensor_receive_queue)                               \
        sensor_probe_admit((uint32_t)(queue)->uxMessagesWaiting + 1u); \
} while (0)
