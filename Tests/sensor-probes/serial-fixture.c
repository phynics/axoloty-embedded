// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Prints the serial stream of one probed session from the real probe source.
// check.sh compares it with the fixture that the serial adapter test of the
// trial rig reads, so the adapter cannot drift from the firmware's records.

#include <assert.h>
#include <stdarg.h>
#include <stdio.h>

#include "kernel_hooks.h"
#include "sensor_probes.h"
#include "freertos/FreeRTOS.h"
#include "esp_timer.h"
#include "esp_rom_sys.h"
#include "esp_heap_caps.h"

static int application, worker;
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
int esp_rom_printf(const char *format, ...) {
    assert(!suspended);
    va_list args;
    va_start(args, format);
    int result = vprintf(format, args);
    va_end(args);
    return result;
}

#include "carrier_diagnostics.h"
#include <string.h>
static const char *input = "";
int usb_serial_jtag_ll_read_rxfifo(uint8_t *buf, uint32_t n) {
    assert(n == 1);
    if (!*input) return 0;
    *buf = *input++;
    return 1;
}
int esp_reset_reason(void) { return 1; }
uint32_t esp_random(void) { static uint32_t i = 0xfffffffd; return ++i; }
int main(void) {
    uint8_t a[16] = {0x32,0x40,0,0,0,0,0x40,0,0x80,0,0,0,0,0,1,1};
    uint8_t o[16];
    memcpy(o, a, sizeof o);
    ++o[15];
    sensor_probe_boot(a, o, (uint8_t *)"CoatyObject", (uint8_t *)"axoloty.sensor.Node",
                      (uint8_t *)"sensor-readings");
    sensor_probe_begin(0);
    stamp += 100000;
    sensor_probe_publish_begin(111, 90);
    stamp += 10;
    sensor_probe_publish_end(1);
    sensor_probe_serving();
    input = "??deadbeefx\n?1a2b";
    sensor_probe_sync();
    input = "3c4d\n?01234567\n";
    sensor_probe_sync();
    sensor_probe_reading_begin();
    uint64_t start = stamp;
    stamp += 500;
    sensor_probe_publish_begin(108, 128);
    stamp += 900;
    sensor_probe_publish_end(1);
    sensor_probe_reading_end(1, 1, start, 1);
    stamp += 500000;
    sensor_probe_sync();
    sensor_probe_reserve(100, 50, 1);
    sensor_probe_reserve(120, 64, 2);
    sensor_probe_consume(100, 50);
    carrier_diagnostics_add(CARRIER_METRIC_CONVERSION_FAILURES, 1);
    sensor_probe_sample(1, 280000, 265000, 90000, 10000);
    puts("{\"event\":\"sensor-node-metrics\",\"sessions\":0,\"readings\":1,\"freeHeap\":280000,\"minimumFreeHeap\":265000,\"stackRemaining\":10000,\"framesDropped\":0,\"framesOversized\":0}");
    sensor_probe_reading_begin();
    start = stamp;
    stamp += 500;
    sensor_probe_publish_begin(108, 130);
    stamp += 3000001;
    sensor_probe_publish_end(0);
    sensor_probe_reading_end(2, 2, start, 0);
    sensor_probe_exit();
    sensor_probe_release();
    sensor_probe_end(2);
    puts("{\"event\":\"sensor-node-session-ended\",\"stage\":\"serving\"}");
}
