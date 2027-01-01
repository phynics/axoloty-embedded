// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The task lives for the image. Only the application owner starts it, before
// the first connection. ESP-IDF expresses the task stack size in bytes.
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#include "zenoh_publish.h"

uintptr_t zenoh_publish_task_id(void) {
    return (uintptr_t)xTaskGetCurrentTaskHandle();
}

#ifdef AXOLOTY_BACKGROUND_PUBLISH
static StaticTask_t control;
static StackType_t stack[8192 / sizeof(StackType_t)];
static TaskHandle_t worker;

static void publish_loop(void *argument) {
    (void)argument;
    for (;;) {
        ulTaskNotifyTake(pdTRUE, portMAX_DELAY);
        zenoh_publish_worker_step();
    }
}

bool zenoh_publish_worker_start(void) {
    if (!worker)
        worker = xTaskCreateStatic(publish_loop, "axo-tx", sizeof(stack), NULL,
                                   tskIDLE_PRIORITY + 1, stack, &control);
    return worker != NULL;
}

void zenoh_publish_worker_signal(void) {
    xTaskNotifyGive(worker);
}
#endif
