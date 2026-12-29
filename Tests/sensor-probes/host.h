// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#pragma once

#include <stdint.h>
#include <stddef.h>
#define CONFIG_FREERTOS_UNICORE 1
#define CONFIG_FREERTOS_GENERATE_RUN_TIME_STATS 1
#define CONFIG_FREERTOS_RUN_TIME_STATS_USING_ESP_TIMER 1
#define CONFIG_FREERTOS_RUN_TIME_COUNTER_TYPE_U64 1
#define IRAM_ATTR
typedef void *TaskHandle_t;
typedef enum { eReady, eRunning } eTaskState;
typedef struct {
    uint64_t ulRunTimeCounter;
    uint32_t xTaskNumber;
    uint32_t usStackHighWaterMark;
} TaskStatus_t;
TaskHandle_t xTaskGetCurrentTaskHandle(void);
void vTaskSuspendAll(void);
int xTaskResumeAll(void);
void vTaskGetInfo(TaskHandle_t task, TaskStatus_t *out, int stack, eTaskState state);
uint32_t uxTaskGetStackHighWaterMark(TaskHandle_t task);
