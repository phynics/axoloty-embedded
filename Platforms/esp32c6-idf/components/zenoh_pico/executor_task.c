// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// ESP-IDF adapter for zenoh-pico 1.10.2's background executor (#168).
// It joins a copy of the inline task and never calls _z_task_free. The
// worker owns the launch data, and the one joining caller owns the semaphore.
// The public zenoh-pico task API has different ownership and stays untouched.
#include "zenoh-pico/system/platform.h"
#include "freertos/semphr.h"

typedef struct {
    void *(*run)(void *);
    void *argument;
    SemaphoreHandle_t done;
} ExecutorStart;

static void run_executor(void *context) {
    ExecutorStart start = *(ExecutorStart *)context;
    z_free(context);
    start.run(start.argument);
    xSemaphoreGive(start.done);
    vTaskDelete(NULL);
}

z_result_t axoloty_executor_task_init(_z_task_t *task, z_task_attr_t *attr,
                                      void *(*run)(void *), void *argument) {
    // Match zenoh-pico's ESP-IDF defaults when the caller supplies no attributes.
    const z_task_attr_t defaults = {
        .name = "", .priority = configMAX_PRIORITIES / 2, .stack_depth = 5120
    };
    const z_task_attr_t *config = attr ? attr : &defaults;
    ExecutorStart *start = z_malloc(sizeof *start);
    if (!start) return -1;
    // IDF 5.4 reads the event bits after waking the waiter. An event group
    // could therefore be freed by a higher-priority joiner before the setter
    // returns. A binary semaphore needs no read of the object after wakeup.
    SemaphoreHandle_t done = xSemaphoreCreateBinary();
    if (!done) {
        z_free(start);
        return -1;
    }
    // Only these two adapter functions access the opaque join handle.
    task->join_event = (EventGroupHandle_t)done;
    *start = (ExecutorStart){run, argument, done};
#if configSUPPORT_STATIC_ALLOCATION == 1
    if (config->static_allocation) {
        task->handle = xTaskCreateStatic(run_executor, config->name, config->stack_depth, start,
                                         config->priority, config->stack_buffer, config->task_buffer);
        if (task->handle) return 0;
    } else
#endif
    {
        if (xTaskCreate(run_executor, config->name, config->stack_depth, start,
                        config->priority, &task->handle) == pdPASS) return 0;
    }
    vSemaphoreDelete(done);
    task->join_event = NULL;
    z_free(start);
    return -1;
}

z_result_t axoloty_executor_task_join(_z_task_t *task) {
    SemaphoreHandle_t done = (SemaphoreHandle_t)task->join_event;
    if (xSemaphoreTake(done, portMAX_DELAY) != pdPASS) return -1;
    vSemaphoreDelete(done);
    task->join_event = NULL;
    return 0;
}
