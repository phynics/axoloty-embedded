// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Single-core engineering image. One application task, one carrier worker
// and one receive queue per session. Never log from a worker or a poll.
#include "sensor_probes.h"

#include "esp_attr.h"
#include "esp_random.h"
#include "esp_system.h"
#include "hal/usb_serial_jtag_ll.h"
#include "esp_heap_caps.h"
#include "esp_rom_sys.h"
#include "esp_timer.h"
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"

#if __has_include("carrier_diagnostics.h")
#include "carrier_diagnostics.h"
#else
#include "mqtt_carrier.h"
#endif

#if !CONFIG_FREERTOS_UNICORE || !CONFIG_FREERTOS_GENERATE_RUN_TIME_STATS || \
    !CONFIG_FREERTOS_RUN_TIME_STATS_USING_ESP_TIMER || !CONFIG_FREERTOS_RUN_TIME_COUNTER_TYPE_U64
#error "sensor probes require the single-core target and sdkconfig.probes"
#endif

// Ready-list insertions and enqueue decisions run inside the kernel lock.
// The only writers outside the kernel are the registered worker and the
// application at session boundaries, after the previous worker has joined.
void *volatile sensor_main_task;
void *volatile sensor_worker_task;
void *volatile sensor_receive_queue;
volatile uint32_t sensor_main_ready, sensor_worker_ready;
static volatile uint32_t spins, admitted, peak, window_peak, drops;
static portMUX_TYPE sample_mux = portMUX_INITIALIZER_UNLOCKED;

// One Zenoh subscription. The queue itself stays lock-free, exactly as in the
// release image: the producer calls `reserve` after its claim, and the
// consumer calls `consume` after its release. The lock below protects only
// these counters, which two tasks update.
//
// The counters are therefore upper bounds, not exact values. `depth` comes
// from the snapshot that decided the claim, and a poll can complete between
// that snapshot and the claim. A claim can also be counted between a release
// and its `consume`. Each error is at most one frame per poll in that gap, and
// no value exceeds the queue capacity. A frame is counted before it is
// published, so a count never goes below zero.
typedef struct {
    uint32_t count, keys, bytes, max_keys, max_bytes, max_key, max_payload, abandoned;
} Occupancy;
static volatile Occupancy occupancy;
static unsigned gaps;

// Only the consumer task reports a gap, and only that task prints them.
void sensor_probe_gap(void) { ++gaps; }

void sensor_probe_reserve(uint32_t key, uint32_t payload, uint32_t depth) {
    taskENTER_CRITICAL(&sample_mux);
    ++occupancy.count;
    occupancy.keys += key;
    occupancy.bytes += key + payload;
    if (occupancy.keys > occupancy.max_keys) occupancy.max_keys = occupancy.keys;
    if (occupancy.bytes > occupancy.max_bytes) occupancy.max_bytes = occupancy.bytes;
    if (key > occupancy.max_key) occupancy.max_key = key;
    if (payload > occupancy.max_payload) occupancy.max_payload = payload;
    sensor_probe_admit(depth);
    taskEXIT_CRITICAL(&sample_mux);
}

void sensor_probe_consume(uint32_t key, uint32_t payload) {
    taskENTER_CRITICAL(&sample_mux);
    --occupancy.count;
    occupancy.keys -= key;
    occupancy.bytes -= key + payload;
    taskEXIT_CRITICAL(&sample_mux);
}

void sensor_probe_release(void) {
    taskENTER_CRITICAL(&sample_mux);
    occupancy.abandoned += occupancy.count;
    occupancy.count = occupancy.keys = occupancy.bytes = 0;
    taskEXIT_CRITICAL(&sample_mux);
}

static struct {
    uint32_t session, polls, delays;
    uint64_t begin, serving, first, last, exit;
    uint64_t max_gap, max_at, window_gap, window_at;
    uint64_t sample_at, main_run, worker_run;
    uint32_t worker_id, worker_stack, main_stack;
    uint32_t free_heap, minimum_heap, largest_block;
    uint32_t main_ready, worker_ready, worker_spins;
} state;

static uint64_t now(void) {
    return (uint64_t)esp_timer_get_time();
}

void sensor_probe_begin(uint32_t session) {
    occupancy = (Occupancy){0};
    state = (typeof(state)){.session = session, .begin = now()};
    sensor_main_task = xTaskGetCurrentTaskHandle();
    sensor_worker_task = NULL;
    sensor_main_ready = sensor_worker_ready = 0;
    peak = window_peak = spins = 0;
}

// The carrier worker registers itself: the MQTT event task at each connection
// and the Zenoh executor at each spin. The store repeats the same handle.
void sensor_probe_worker(void) {
    sensor_worker_task = xTaskGetCurrentTaskHandle();
}

void sensor_probe_spin(void) {
    if (spins < UINT32_MAX) ++spins;
}

void sensor_probe_watch_queue(void *queue) {
    sensor_receive_queue = queue;
}

// Both callers exclude preemption on the C6: the kernel queue lock for MQTT
// and the probe lock in `sensor_probe_reserve` for Zenoh. A successful Zenoh
// reservation counts immediately, even if none of the slots is published.
void IRAM_ATTR sensor_probe_admit(uint32_t depth) {
    if (depth > peak) peak = depth;
    if (depth > window_peak) window_peak = depth;
    if (admitted < UINT32_MAX) ++admitted;
}

void sensor_probe_drop(void) {
    if (drops < UINT32_MAX) ++drops;
}

static void number(const char *key, uint64_t value);

void sensor_probe_serving(void) {
    state.serving = now();
    esp_rom_printf("{\"event\":\"sensor-node-advertised\"");
    number("sessions", state.session);
    number("servingUs", state.serving);
    esp_rom_printf("}\n");
}

void sensor_probe_poll(void) {
    uint64_t entry = now();
    if (!state.polls) {
        state.first = entry;
    } else {
        uint64_t gap = entry - state.last;
        if (gap > state.max_gap) {
            state.max_gap = gap;
            state.max_at = entry;
        }
        if (gap > state.window_gap) {
            state.window_gap = gap;
            state.window_at = entry;
        }
    }
    state.last = entry;
    if (state.polls < UINT32_MAX) ++state.polls;
}

void sensor_probe_delay_return(void) {
    if (state.delays < UINT32_MAX) ++state.delays;
}

// Only run at the normal metrics cadence and once before disconnect. The
// scheduler suspension keeps the worker alive while reading its TCB. The
// delete hook clears the handle if it has already exited. No task names,
// borrowed pointers or long-lived TCB references escape this snapshot.
static void snapshot(uint32_t free_heap, uint32_t minimum_heap, uint32_t largest_block,
                     uint32_t stack_remaining) {
    state.free_heap = free_heap;
    state.minimum_heap = minimum_heap;
    state.largest_block = largest_block;
    state.main_stack = stack_remaining;
    TaskStatus_t task;
    vTaskSuspendAll();
    state.sample_at = now();
    state.main_ready = sensor_main_ready;
    state.worker_ready = sensor_worker_ready;
    state.worker_spins = spins;
    vTaskGetInfo(NULL, &task, pdFALSE, eRunning);
    state.main_run = task.ulRunTimeCounter;
    TaskHandle_t worker = sensor_worker_task;
    state.worker_id = 0;
    if (worker) {
        vTaskGetInfo(worker, &task, pdTRUE, eReady);
        state.worker_id = task.xTaskNumber;
        state.worker_stack = task.usStackHighWaterMark;
        state.worker_run = task.ulRunTimeCounter;
    }
    (void)xTaskResumeAll();
}

// ROM printf lacks long long. Keep timestamps exact across the 32-bit
// microsecond wrap, including the entire 100-cycle trial.
static char *decimal(char digits[21], uint64_t value) {
    char *p = digits + 21;
    *--p = 0;
    do {
        *--p = (char)('0' + value % 10);
        value /= 10;
    } while (value);
    return p;
}

static void number(const char *key, uint64_t value) {
    char digits[21];
    char *p = decimal(digits, value);
    esp_rom_printf(",\"%s\":%s", key, p);
}

static void report(uint32_t readings, uint64_t end, uint64_t report_start) {
    taskENTER_CRITICAL(&sample_mux);
    uint64_t queue_at = now();
    uint32_t high = peak, interval = window_peak, count = admitted;
    window_peak = 0;
#ifdef AXOLOTY_CARRIER_DIAGNOSTICS_H
    Occupancy q = occupancy;
    CarrierDiagnostics d = carrier_diagnostics_get();
    uint32_t dropped = carrier_diagnostics_get_metric(CARRIER_METRIC_FRAMES_DROPPED);
    uint32_t oversized = carrier_diagnostics_get_metric(CARRIER_METRIC_FRAMES_OVERSIZED);
    uint32_t conversion = carrier_diagnostics_get_metric(CARRIER_METRIC_CONVERSION_FAILURES);
#else
    uint32_t dropped = drops;
    uint32_t oversized = axoloty_mqtt_oversized_frame_count();
#endif
    taskEXIT_CRITICAL(&sample_mux);

    esp_rom_printf("{\"event\":\"sensor-node-probe\",\"phase\":\"%s\"", end ? "end" : "sample");
    number("sessions", state.session);
    number("readings", readings);
    number("atUs", state.sample_at);
    number("beginUs", state.begin);
    number("servingUs", state.serving);
    number("polls", state.polls);
    number("firstPollUs", state.first);
    number("lastPollUs", state.last);
    number("maxGapUs", state.max_gap);
    number("maxGapEndUs", state.max_at);
    number("windowGapUs", state.window_gap);
    number("windowGapEndUs", state.window_at);
    state.window_gap = state.window_at = 0;
    if (end) {
        number("exitUs", state.exit);
        number("endUs", end);
        if (state.polls) number("lastPollToExitUs", state.exit - state.last);
    }
    number("queueAtUs", queue_at);
    number("queuePeak", high);
#ifdef AXOLOTY_CARRIER_DIAGNOSTICS_H
    number("queueDepth", q.count);
    number("queueKeyBytes", q.keys);
    number("queueBytes", q.bytes);
    number("queueKeyBytesPeak", q.max_keys);
    number("queueBytesPeak", q.max_bytes);
    number("keyPeak", q.max_key);
    number("payloadPeak", q.max_payload);
    number("abandoned", q.abandoned);
    number("publishAttempts", d.publish_attempts);
    number("publishFailures", d.publish_failures);
    number("framesReceived", d.frames_received);
    number("pollErrors", d.poll_errors);
    number("sessionFailures", d.session_failures);
    number("activeSubscriptions", d.active_subscriptions);
    number("subscriptionsPeak", d.active_subscriptions_peak);
#endif
    number("windowQueuePeak", interval);
    number("framesAdmitted", count);
    number("framesDropped", dropped);
    number("framesOversized", oversized);
#ifdef AXOLOTY_CARRIER_DIAGNOSTICS_H
    number("conversionFailures", conversion);
    number("executorSpins", state.worker_spins);
#endif
    number("freeHeap", state.free_heap);
    number("minimumFreeHeap", state.minimum_heap);
    number("largestBlock", state.largest_block);
    number("stackRemaining", state.main_stack);
    number("delayReturns", state.delays);
    number("mainReady", state.main_ready);
    number("mainRunUs", state.main_run);
    if (state.worker_id) {
        number("workerId", state.worker_id);
        number("workerReady", state.worker_ready);
        number("workerRunUs", state.worker_run);
        number("workerStackRemaining", state.worker_stack);
    } else {
        esp_rom_printf(",\"workerId\":null");
    }
    number("reportUs", now() - report_start);
    esp_rom_printf("}\n");
}

void sensor_probe_sample(uint32_t readings, uint32_t free_heap, uint32_t minimum_heap,
                         uint32_t largest_block, uint32_t stack_remaining) {
    uint64_t start = now();
    snapshot(free_heap, minimum_heap, largest_block, stack_remaining);
    report(readings, 0, start);
}

static void report_gaps(void);

void sensor_probe_exit(void) {
    state.exit = now();
    report_gaps();
    snapshot(heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
             heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
             heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL),
             uxTaskGetStackHighWaterMark(NULL));
}

void sensor_probe_end(uint32_t readings) {
    uint64_t end = now();
    report(readings, end, end);
}

// Engineering image only. The boot nonce is a correlation tag. The hardware
// reset reason and independent operator evidence still identify a power cut.
static uint32_t boot_hi, boot_lo;
static void tag(void) {
    number("bootHi", boot_hi);
    number("bootLo", boot_lo);
}

static void uuid(const char *key, const uint8_t *bytes) {
    const char *hex = "0123456789abcdef";
    char text[37], *p = text;
    for (int i = 0; i < 16; i++) {
        if (i == 4 || i == 6 || i == 8 || i == 10) *p++ = '-';
        *p++ = hex[bytes[i] >> 4];
        *p++ = hex[bytes[i] & 15];
    }
    *p = 0;
    esp_rom_printf(",\"%s\":\"%s\"", key, text);
}

void sensor_probe_boot(const void *agent, const void *object, const uint8_t *core_type,
                       const uint8_t *object_type, const uint8_t *channel) {
    boot_hi = esp_random();
    boot_lo = esp_random();
    esp_rom_printf("{\"event\":\"sensor-node-boot\"");
    tag();
    number("resetReason", esp_reset_reason());
    number("atUs", now());
    uuid("source", agent);
    uuid("objectId", object);
    esp_rom_printf(",\"coreType\":\"%s\",\"objectType\":\"%s\",\"channel\":\"%s\"}\n",
                   (const char *)core_type, (const char *)object_type, (const char *)channel);
}

// The secondary USB console has no stdin binding. Read EP1 without installing
// a driver or waiting for the host. Handle fragmented and coalesced packets.
// The timestamp is after receipt of the entire token and before any echo.
static void report_gaps(void) {
    while (gaps) {
        --gaps;
        esp_rom_printf("{\"event\":\"sensor-node-queue-full\"}\n");
    }
}

void sensor_probe_sync(void) {
    report_gaps();
    static char token[9];
    static unsigned used;
    uint8_t c;
    for (int i = 0; i < 64 && usb_serial_jtag_ll_read_rxfifo(&c, 1); ++i) {
        if (c == '?') {
            used = 1;
        } else if (used && used <= 8 && ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f'))) {
            token[used++ - 1] = (char)c;
        } else {
            if (used == 9 && c == '\n') {
                used = 0;
                uint64_t stamp = now();
                char digits[21];
                esp_rom_printf("!%s,%s\n", token, decimal(digits, stamp));
                return;
            }
            used = 0;
        }
    }
}

// A reading has exactly one synchronous carrier call unless it failed before
// reaching the carrier. Count calls so an unexpected path cannot look normal.
static struct {
    uint64_t begin, end;
    uint32_t key, payload, calls, accepted;
    bool reading;
} tx;

static void timing(void) {
    number("sessions", state.session);
    number("calls", tx.calls);
    if (tx.calls) {
        number("sendUs", tx.begin);
        number("returnUs", tx.end);
        number("keyBytes", tx.key);
        number("payloadBytes", tx.payload);
        number("accepted", tx.accepted);
    }
}

void sensor_probe_reading_begin(void) {
    tx = (typeof(tx)){.reading = true};
}

void sensor_probe_publish_begin(uint32_t key, uint32_t payload) {
    if (!tx.reading) tx = (typeof(tx)){0};
    ++tx.calls;
    tx.key = key;
    tx.payload = payload;
    tx.begin = now();
}

void sensor_probe_publish_end(uint32_t sent) {
    tx.end = now();
    tx.accepted = sent;
    if (!tx.reading) {
        esp_rom_printf("{\"event\":\"sensor-node-publish\",\"operation\":\"%s\"",
                       state.serving ? "resolve" : "advertise");
        timing();
        esp_rom_printf("}\n");
    }
}

void sensor_probe_reading_end(uint32_t sequence, uint32_t value, uint64_t start, uint32_t sent) {
    tx.reading = false;
    esp_rom_printf("{\"event\":\"sensor-node-reading\",\"status\":\"%s\"", sent ? "sent" : "failed");
    tag();
    number("sequence", sequence);
    number("value", value);
    number("readingStartUs", start);
    timing();
    esp_rom_printf("}\n");
}
