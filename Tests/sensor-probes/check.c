// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include <assert.h>
#include <stdarg.h>
#include <stdio.h>

#include "kernel_hooks.h"
#include "sensor_probes.h"
#include "freertos/FreeRTOS.h"
#include "esp_timer.h"
#include "esp_rom_sys.h"
#include "esp_heap_caps.h"

static int application, worker, unrelated;
static TaskHandle_t current = &application;
static int suspended;
static int64_t stamp = 4294967000;

TaskHandle_t xTaskGetCurrentTaskHandle(void) { return current; }
void vTaskSuspendAll(void) { assert(!suspended); suspended = 1; }
int xTaskResumeAll(void) { assert(suspended); suspended = 0; return 0; }
void vTaskGetInfo(TaskHandle_t task, TaskStatus_t *out, int stack, eTaskState state) {
    assert(suspended);
    assert(task ? task == &worker && stack && state == eReady : !stack && state == eRunning);
    *out = (TaskStatus_t){task ? 410 : 5000000000ULL, task ? 9 : 1, task ? 820 : 10000};
}
uint32_t uxTaskGetStackHighWaterMark(TaskHandle_t task) { assert(!task); return 10000; }
// The MQTT fixture drives its own clock through timestamp limits and timeouts.
// Keep those reads independent of the scripted poll and teardown timestamps.
static int64_t (*traffic_clock)(void);
int64_t esp_timer_get_time(void) { return traffic_clock ? traffic_clock() : stamp; }
size_t heap_caps_get_free_size(int caps) { (void)caps; return 280000; }
size_t heap_caps_get_minimum_free_size(int caps) { (void)caps; return 265000; }
size_t heap_caps_get_largest_free_block(int caps) { (void)caps; return 90000; }
// The clock challenge and the boot record are exercised by serial-fixture.c.
int usb_serial_jtag_ll_read_rxfifo(uint8_t *buffer, uint32_t length) { (void)buffer; (void)length; return 0; }
int esp_reset_reason(void) { return 1; }
uint32_t esp_random(void) { return 7; }
int esp_rom_printf(const char *format, ...) {
    assert(!suspended);
    va_list args;
    va_start(args, format);
    int result = vprintf(format, args);
    va_end(args);
    return result;
}

#ifdef TEST_ZENOH
#include "zenoh_pico_queue.h"
#include "carrier_diagnostics.h"

static ZenohPicoQueue queue;
static int fill_after_claim, claim_before_accounting;
static void after_claim(void);
static void before_accounting(void);
// The queue has no lock to interleave at. Its two probe calls mark the same
// points: after a claim and before publication, and after a release and
// before its accounting.
#define sensor_probe_reserve(key, payload, depth) (sensor_probe_reserve(key, payload, depth), after_claim())
#define sensor_probe_consume(key, payload) (before_accounting(), sensor_probe_consume(key, payload))
#include "zenoh_pico_queue.c"
#undef sensor_probe_reserve
#undef sensor_probe_consume

static int admit(void) {
    return zenoh_pico_queue_admit(&queue, "k", 1, "p", 1);
}

static void poll(void) {
    uint32_t k, p;
    uint8_t key, payload;
    assert(zenoh_pico_queue_poll(&queue, &key, 1, &k, &payload, 1, &p) == AXOLOTY_ZENOH_OK);
}

static void after_claim(void) {
    if (!fill_after_claim) return;
    fill_after_claim = 0;
    for (int i = 0; i < 3; ++i) assert(admit());
    assert(!admit() && !admit());
    assert(zenoh_pico_queue_depth(&queue) == 0);
    // Observe the peak before the first producer can publish. A depth
    // sample taken after all the producers return would also read four.
    sensor_probe_sample(1, 280000, 265000, 90000, 10000);
}

static void before_accounting(void) {
    if (!claim_before_accounting) return;
    claim_before_accounting = 0;
    // The position is free, so this claim is real and its depth is four. The
    // released frame is not yet subtracted: the byte counters read five frames.
    assert(admit());
}

static void traffic(void) {
    sensor_probe_worker();
    sensor_probe_spin();
    // Wrap the positions. Sequential use is exact.
    queue.read_index = 0x7ffffffe;
    queue.write_state = queue.read_index << 1;
    assert(admit());
    poll();
    assert(admit());
    sensor_probe_sample(0, 280000, 265000, 90000, 10000);
    poll();
    // The oldest copy is paused while three producers publish behind it and
    // two more drops share a gap.
    fill_after_claim = 1;
    assert(admit());
    assert(zenoh_pico_queue_depth(&queue) == 4);
    claim_before_accounting = 1;
    poll();
    assert(zenoh_pico_queue_depth(&queue) == 4);
    // The gap is reported once, at its place: after the frames that preceded
    // the refusals and before the frame that followed them.
    poll();
    poll();
    poll();
    uint32_t k, p;
    uint8_t key, payload;
    assert(zenoh_pico_queue_poll(&queue, &key, 1, &k, &payload, 1, &p) == AXOLOTY_ZENOH_QUEUE_FULL);
    assert(zenoh_pico_queue_depth(&queue) == 1);
    zenoh_pico_queue_note_oversized(&queue);
    assert(carrier_diagnostics_add(CARRIER_METRIC_CONVERSION_FAILURES, 2));
}
#else
// Reuse the real callback test and mirror the IDF send hook just before
// the host queue copies a frame. The fixture also drains after overflow.
#define main run_mqtt_test
#define xQueueSend host_send
#define esp_timer_get_time host_time
#include "mqtt-carrier-host-test.c"
#undef esp_timer_get_time
#undef xQueueSend
#undef main
#define uxMessagesWaiting count
BaseType_t xQueueSend(QueueHandle_t queue, const void *item, TickType_t ticks) {
    if (queue->count < queue->length) traceQUEUE_SEND(queue);
    return host_send(queue, item, ticks);
}
static void traffic(void) {
    traffic_clock = host_time;
    assert(run_mqtt_test() == 0);
    traffic_clock = NULL;
    StaticQueue_t other = { .count = 77 };
    traceQUEUE_SEND(&other);
}
#endif

int main(void) {
    sensor_probe_begin(0);
    sensor_probe_serving();
    current = &worker;
    traffic();
    current = &application;
    traceMOVED_TASK_TO_READY_STATE(&application);
    traceMOVED_TASK_TO_READY_STATE(&worker);
    traceMOVED_TASK_TO_READY_STATE(&worker);
    traceMOVED_TASK_TO_READY_STATE(&unrelated);
    sensor_probe_poll();
    stamp += 1200001; // A blocked call spans the 32-bit microsecond wrap.
    sensor_probe_delay_return();
    sensor_probe_poll();
    sensor_probe_sample(5, 280000, 265000, 90000, 10000);
    stamp += 17000;
    sensor_probe_poll();
    stamp += 3000001;
    sensor_probe_exit();
#ifdef TEST_ZENOH
    sensor_probe_release();
#endif
    traceTASK_DELETE(&worker);
    assert(sensor_worker_task == NULL);
    stamp += 90000;
    sensor_probe_end(6);
    stamp += 5000000000LL; // The reconnect cannot become a poll interval.
    sensor_probe_begin(1);
    sensor_probe_serving();
    sensor_probe_poll();
    sensor_probe_sample(10, 280000, 265000, 90000, 10000);
    sensor_probe_begin(2);
    sensor_probe_exit();
    sensor_probe_end(10);
    return 0;
}
