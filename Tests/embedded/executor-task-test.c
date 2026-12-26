// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
// A deterministic FreeRTOS seam for the zenoh-pico executor task lifetime.
#include <assert.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define configSUPPORT_STATIC_ALLOCATION 1
#define configMAX_PRIORITIES 25
#define pdPASS 1
#define pdFALSE 0
#define portMAX_DELAY UINT32_MAX
#define _Z_RES_OK 0
typedef int z_result_t;
typedef void *SemaphoreHandle_t;
typedef void *EventGroupHandle_t;
typedef void *TaskHandle_t;
typedef struct { void *handle; EventGroupHandle_t join_event; } _z_task_t;
typedef struct {
    const char *name;
    unsigned priority;
    size_t stack_depth;
    bool static_allocation;
    void *stack_buffer;
    void *task_buffer;
} z_task_attr_t;
static int allocations, semaphores, ran, failure, task_handle, semaphore, finished;
static void (*entry)(void *);
static void *parameter;

static void *z_malloc(size_t bytes) {
    if (failure == 1) return NULL;
    ++allocations;
    return malloc(bytes);
}
static void z_free(void *ptr) { assert(ptr && allocations > 0); --allocations; free(ptr); }
static SemaphoreHandle_t xSemaphoreCreateBinary(void) {
    if (failure == 2) return NULL;
    ++semaphores;
    return &semaphore;
}
static void vSemaphoreDelete(SemaphoreHandle_t event) {
    assert(event == &semaphore && semaphores > 0);
    --semaphores;
}
static void xSemaphoreGive(SemaphoreHandle_t event) {
    assert(event == &semaphore && semaphores == 1);
    finished = 1;
}
static void vTaskDelete(void *handle) { assert(handle == NULL && finished); }
static int xTaskCreate(void (*fn)(void *), const char *name, size_t depth, void *arg,
                       unsigned priority, void **handle) {
    assert(name && depth && priority);
    if (failure == 3) return 0;
    *handle = &task_handle;
    parameter = arg;
    entry = fn;
    return pdPASS;
}
static void *xTaskCreateStatic(void (*fn)(void *), const char *name, size_t depth, void *arg,
                                unsigned priority, void *stack, void *buffer) {
    void *result = NULL;
    assert(stack && buffer);
    xTaskCreate(fn, name, depth, arg, priority, &result);
    return result;
}
static int xSemaphoreTake(SemaphoreHandle_t event, unsigned timeout) {
    assert(event == &semaphore && timeout == portMAX_DELAY);
    if (!finished) entry(parameter);
    assert(finished);
    return 1;
}
static void *worker(void *arg) {
    assert(arg == &ran);
    ++ran;
    return NULL;
}
#include "executor_task.c"

int main(void) {
    z_task_attr_t attr = {"static", 1, 5120, true, &task_handle, &semaphore};
    for (int i = 0; i < 100; i++) {
        _z_task_t task = {0};
        finished = 0;
        assert(axoloty_executor_task_init(&task, i % 2 ? &attr : NULL, worker, &ran) == 0);
        assert(task.handle == &task_handle);
        if (i % 3 == 0) entry(parameter);
        _z_task_t copy = task; // _z_background_executor_inner_stop joins a copy.
        assert(axoloty_executor_task_join(&copy) == 0);
        if (allocations || semaphores) {
            fprintf(stderr, "after join %d: %d launch allocations and %d semaphores live\n",
                    i + 1, allocations, semaphores);
            return 1;
        }
    }
    assert(ran == 100);
    for (failure = 1; failure <= 3; ++failure) {
        for (int use_static = 0; use_static < 2; ++use_static) {
            _z_task_t task = {0};
            assert(axoloty_executor_task_init(&task, use_static ? &attr : NULL, worker, &ran) != 0);
            assert(!allocations && !semaphores);
        }
    }
    puts("100 executor joins and all launch failure paths released their resources");
}
