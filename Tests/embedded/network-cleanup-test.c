// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Hardware-free check of the Wi-Fi teardown in network_bootstrap.c (#129).
//
// The stub driver is asynchronous like the real one: disconnect and stop queue
// an event, and a queued event reaches the registered handler only when the
// caller waits on the event group. esp_wifi_deinit fails, as the real driver
// times out, when events are still queued or the driver has not stopped. A
// cleanup that deinitializes right after asking for the stop therefore fails
// here, and one that waits for the driver's reports passes.

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>

#include "esp_stubs.h"
#include "network_bootstrap.h"
#include "network_settings.h"

esp_event_base_t WIFI_EVENT = "WIFI_EVENT";
esp_event_base_t IP_EVENT = "IP_EVENT";

struct EventGroup { EventBits_t bits; };
typedef struct { esp_event_base_t base; int32_t id; } QueuedEvent;

static QueuedEvent queue[16];
static int queued;
static struct { esp_event_handler_t handler; esp_event_base_t base; } handlers[4];
static EventGroupHandle_t group;
static int associated, started, initialized;
static int connect_calls, wait_calls, deinit_pending_at_call = -1, force_deinit_failure;
static int storage_opens = 1, settings_ready = 1;
static int silent_disconnect, silent_stop, ip_never_arrives;
static int64_t now_ms;
static TickType_t waited_ticks;
static char order[1024];
static char warning[160];

static void note(const char *step) {
    if (strlen(order) + strlen(step) + 2 >= sizeof(order)) abort();
    if (order[0] != '\0') strcat(order, ",");
    strcat(order, step);
}
static void post(esp_event_base_t base, int32_t id) {
    if (queued == 16) abort();
    queue[queued++] = (QueuedEvent){ base, id };
}
static void (*retry_callback)(void *);
static uint64_t period_us;
static unsigned refuse_posts;
esp_err_t esp_event_post(esp_event_base_t base, int32_t id, const void *data, size_t size, TickType_t wait) {
    (void)data; (void)size;
    if (wait != 0) abort();
    if (refuse_posts) {
        --refuse_posts;
        return ESP_FAIL;
    }
    post(base, id);
    return ESP_OK;
}
esp_err_t esp_timer_create(const esp_timer_create_args_t *args, esp_timer_handle_t *handle) {
    retry_callback = args->callback;
    *handle = &period_us;
    return ESP_OK;
}
esp_err_t esp_timer_start_periodic(esp_timer_handle_t handle, uint64_t delay) {
    if (period_us || handle != &period_us) abort();
    period_us = delay;
    return ESP_OK;
}
esp_err_t esp_timer_stop(esp_timer_handle_t handle) {
    (void)handle;
    period_us = 0;
    return ESP_OK;
}
esp_err_t esp_timer_delete(esp_timer_handle_t handle) {
    (void)handle;
    retry_callback = NULL;
    return ESP_OK;
}

static void pump(void) {
    while (queued > 0) {
        QueuedEvent event = queue[0];
        memmove(queue, queue + 1, sizeof(queue[0]) * (size_t)(--queued));
        if (event.base == WIFI_EVENT && event.id == WIFI_EVENT_STA_STOP) note("event:stop");
        if (event.base == WIFI_EVENT && event.id == WIFI_EVENT_STA_DISCONNECTED) note("event:disconnected");
        for (int index = 0; index < 4; ++index) {
            if (handlers[index].handler && handlers[index].base == event.base) handlers[index].handler(NULL, event.base, event.id, NULL);
        }
    }
}

int64_t esp_timer_get_time(void) { return now_ms * 1000; }
void vTaskDelay(TickType_t ticks) { (void)ticks; }
void stub_log_warning(const char *tag, const char *format, ...) {
    (void)tag;
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(warning, sizeof(warning), format, arguments);
    va_end(arguments);
}
void esp_log_level_set(const char *tag, int level) { (void)tag; (void)level; }
esp_err_t esp_event_handler_register(esp_event_base_t base, int32_t id, esp_event_handler_t handler, void *arg) {
    (void)id; (void)arg;
    for (int index = 0; index < 4; ++index) if (!handlers[index].handler) { handlers[index].handler = handler; handlers[index].base = base; return ESP_OK; }
    return ESP_FAIL;
}
esp_err_t esp_event_handler_unregister(esp_event_base_t base, int32_t id, esp_event_handler_t handler) {
    (void)id;
    note(base == WIFI_EVENT ? "unregister:wifi" : "unregister:ip");
    for (int index = 0; index < 4; ++index) if (handlers[index].handler == handler) handlers[index].handler = NULL;
    return ESP_OK;
}
esp_err_t esp_event_loop_create_default(void) { return ESP_OK; }
esp_err_t esp_event_loop_delete_default(void) { return ESP_OK; }
esp_err_t esp_netif_init(void) { return ESP_OK; }
esp_netif_t *esp_netif_create_default_wifi_sta(void) { return (esp_netif_t *)&group; }
void esp_netif_destroy_default_wifi(void *netif) { (void)netif; }
esp_err_t esp_wifi_init(const wifi_init_config_t *config) { (void)config; note("init"); initialized = 1; return ESP_OK; }
esp_err_t esp_wifi_deinit(void) {
    note("deinit");
    deinit_pending_at_call = queued;
    if (force_deinit_failure || queued > 0 || started) return ESP_FAIL;
    initialized = 0;
    return ESP_OK;
}
esp_err_t esp_wifi_set_mode(int mode) { (void)mode; return ESP_OK; }
esp_err_t esp_wifi_set_config(int interface, wifi_config_t *config) { (void)interface; (void)config; return ESP_OK; }
esp_err_t esp_wifi_start(void) { started = 1; post(WIFI_EVENT, WIFI_EVENT_STA_START); return ESP_OK; }
esp_err_t esp_wifi_stop(void) {
    note("stop");
    started = 0;
    if (!silent_stop) post(WIFI_EVENT, WIFI_EVENT_STA_STOP);
    return ESP_OK;
}
esp_err_t esp_wifi_connect(void) {
#ifdef AXOLOTY_LOAD_TIMING
    if (axoloty_network_unforced_retries()) now_ms += 2;
#endif
    ++connect_calls;
    associated = 1;
    if (!ip_never_arrives) post(IP_EVENT, IP_EVENT_STA_GOT_IP);
    return ESP_OK;
}
esp_err_t esp_wifi_disconnect(void) {
    note("disconnect");
    if (associated) {
        associated = 0;
        if (!silent_disconnect) post(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED);
    }
    return ESP_OK;
}
esp_err_t esp_wifi_sta_get_ap_info(wifi_ap_record_t *record) { (void)record; return associated ? ESP_OK : ESP_FAIL; }
int axoloty_network_storage_init(void) { return storage_opens; }
int axoloty_network_settings_ready(void) { return settings_ready; }
EventGroupHandle_t xEventGroupCreate(void) { group = calloc(1, sizeof(*group)); return group; }
void vEventGroupDelete(EventGroupHandle_t handle) { free(handle); group = NULL; }
EventBits_t xEventGroupSetBits(EventGroupHandle_t handle, EventBits_t bits) { handle->bits |= bits; return handle->bits; }
EventBits_t xEventGroupClearBits(EventGroupHandle_t handle, EventBits_t bits) { handle->bits &= ~bits; return handle->bits; }
EventBits_t xEventGroupWaitBits(EventGroupHandle_t handle, EventBits_t bits, int clear, int all, TickType_t ticks) {
    (void)all; (void)ticks;
    ++wait_calls;
    pump();
    EventBits_t seen = handle->bits & bits;
    if (seen == 0) {
        // Nothing reported: the caller waits out its whole timeout.
        now_ms += ticks;
        waited_ticks += ticks;
    }
    if (clear) handle->bits &= ~bits;
    return seen;
}

static void fail(const char *message) {
    fprintf(stderr, "network-cleanup-test: %s (order: %s)\n", message, order);
    exit(1);
}
static void reset(void) {
    memset(handlers, 0, sizeof(handlers));
    queued = 0; associated = started = initialized = 0;
    connect_calls = wait_calls = 0; deinit_pending_at_call = -1; force_deinit_failure = 0;
    silent_disconnect = silent_stop = ip_never_arrives = 0;
    now_ms = 1000; waited_ticks = 0;
    order[0] = '\0'; warning[0] = '\0';
}
static void bring_up(void) {
    reset();
    if (axoloty_network_prepare(10000) != 3U) fail("the stub network did not come up");
    order[0] = '\0';
    connect_calls = 0;
    waited_ticks = 0;
}

int main(void) {
    // An associated station: disconnect, wait for the report, stop, wait for the
    // report, and only then take the handler away and deinitialize.
    bring_up();
    if (axoloty_network_cleanup() != 1U) fail("a clean teardown reported failure");
    const char *expected = "disconnect,event:disconnected,stop,event:stop,unregister:wifi,unregister:ip,deinit";
    if (strcmp(order, expected) != 0) { fprintf(stderr, "expected: %s\n", expected); fail("teardown order"); }
    if (deinit_pending_at_call != 0) fail("deinit ran with driver events still queued");
    if (connect_calls != 0) fail("teardown asked the driver to reconnect");
    if (warning[0] != '\0') fail("a clean teardown logged a warning");

    // A station that is not associated has no disconnect to wait for.
    bring_up();
    associated = 0;
    wait_calls = 0;
    if (axoloty_network_cleanup() != 1U) fail("teardown of an unassociated station failed");
    if (wait_calls != 1) fail("teardown waited for a disconnect that was not coming");
    if (strstr(order, "event:disconnected") != NULL) fail("a disconnect event appeared for an unassociated station");

    // A failure of the driver is reported to the caller and on the log.
    bring_up();
    force_deinit_failure = 1;
    if (axoloty_network_cleanup() != 0U) fail("a failed deinit reported success");
    if (strstr(warning, "deinit=-1") == NULL) fail("a failed deinit was not logged");

    // A report that never comes is a failed cleanup, returned and logged, and the
    // driver is still deinitialized. Both waits share one budget.
    bring_up();
    silent_disconnect = 1;
    if (axoloty_network_cleanup() != 0U) fail("a missing disconnect report reported success");
    if (strstr(warning, "disconnect_reported=0") == NULL) fail("a missing disconnect report was not logged");
    if (strstr(order, "deinit") == NULL) fail("a missing report skipped deinit");
    bring_up();
    silent_stop = 1;
    if (axoloty_network_cleanup() != 0U) fail("a missing stop report reported success");
    if (strstr(warning, "stop_reported=0") == NULL) fail("a missing stop report was not logged");
    bring_up();
    silent_disconnect = silent_stop = 1;
    if (axoloty_network_cleanup() != 0U) fail("two missing reports reported success");
    if (waited_ticks != 2000U) { fprintf(stderr, "waited %u ms\n", (unsigned)waited_ticks); fail("the two waits did not share one 2 s budget"); }

    // A session that came up keeps that budget after its overall deadline expired:
    // the deadline bounds bring-up, and on the sensor node it passes long before a
    // session ends. Without the wait the teardown race comes back.
    bring_up();
    now_ms += 60000;
    if (axoloty_network_deadline_remaining_ms() != 0U) fail("the fixture deadline did not expire");
    if (axoloty_network_cleanup() != 1U) fail("a session past its bring-up deadline did not wait for the reports");

    // A bring-up that failed is bounded by what remains of its overall deadline.
    reset();
    ip_never_arrives = 1;
    silent_disconnect = silent_stop = 1;
    if (axoloty_network_prepare(500) != 0U) fail("a bring-up with no address succeeded");
    if (waited_ticks != 500U) { fprintf(stderr, "waited %u ms\n", (unsigned)waited_ticks); fail("a failed bring-up spent time after its overall deadline"); }
    if (strstr(warning, "stop_reported=0") == NULL) fail("a failed bring-up did not log its incomplete cleanup");

    // Reconnection while running is unchanged: a lost association is retried.
    bring_up();
    post(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED);
    pump();
    if (connect_calls != 1) fail("a lost association was not retried");
    axoloty_network_cleanup();

#if AXOLOTY_EXTENDED_WIFI_RETRY
    // Stay offline well past the five immediate attempts. A session can use
    // its remaining budget without blocking either the event or timer task.
    reset();
    if (!axoloty_network_prepare(150000)) fail("prepare failed");
    ip_never_arrives = 1;
    associated = 0;
    for (int i = 0; i < 30; ++i) {
        post(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED);
        pump();
        if (i < 5) {
            if (period_us) fail("delayed an immediate retry");
        } else {
            unsigned delay_ms = i < 8 ? 500U << (i - 5) : 4000U;
            if (period_us != 100000U) fail("missing periodic timer");
            if (i == 29) ip_never_arrives = 0;
            for (unsigned elapsed = 100; elapsed <= delay_ms; elapsed += 100) {
                now_ms += 100;
                retry_callback(NULL);
                pump();
                if (elapsed < delay_ms && !period_us) fail("retry before backoff elapsed");
            }
            if (period_us) fail("retry did not consume its timer");
        }
    }
    if (axoloty_network_ip_acquisitions() != 2 || axoloty_network_unforced_retries() != 30)
        fail("no recovery after a long outage");
#ifdef AXOLOTY_LOAD_TIMING
    AxolotyRetryTiming timing;
    for (unsigned i = 0; i < 30; ++i) {
        if (!axoloty_network_retry_timing(i, &timing) || timing.duration_us != 2000U)
            fail("missing or incorrect driver duration");
    }
    if (axoloty_network_retry_timing(30, &timing)) fail("extra driver duration");
#endif
    if (axoloty_network_cleanup() != 1 || retry_callback) fail("retry timer outlived teardown");

    bring_up();
    ip_never_arrives = 1;
    for (int i = 0; i < 6; ++i) post(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED);
    pump();
    if (!period_us) fail("no timer armed");
    now_ms += 500;
    refuse_posts = 1;
    retry_callback(NULL);
    pump();
    if (!period_us || connect_calls != 5 || refuse_posts) fail("lost retry when event queue was full");
    now_ms += 100;
    retry_callback(NULL);
    retry_callback(NULL); // only one tick can queue for a delayed event loop
    if (queued != 1) fail("queued duplicate retry ticks");
    pump();
    if (period_us || connect_calls != 6) fail("retry not issued exactly once after queue drained");
    post(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED);
    pump();
    if (!period_us) fail("no retry after next disconnect");
    now_ms += 1000;
    refuse_posts = 1;
    retry_callback(NULL);
    now_ms += 10000;
    retry_callback(NULL);
    pump();
    if (connect_calls != 6 || period_us) fail("timer retried after deadline");
    axoloty_network_cleanup();
    if (period_us || retry_callback) fail("pending retry survived cleanup");

#else
    bring_up();
    ip_never_arrives = 1;
    for (int i = 0; i < 8; ++i) post(WIFI_EVENT, WIFI_EVENT_STA_DISCONNECTED);
    pump();
    if (connect_calls != 5 || retry_callback || period_us) fail("default policy exceeded five retries");
    axoloty_network_cleanup();
#endif

    // Unreadable storage and missing settings end the bring-up before the driver
    // starts. Nothing here defines an NVS erase, so a call to one does not link.
    for (int which = 0; which < 2; ++which) {
        reset();
        storage_opens = which != 0;
        settings_ready = which == 0;
        if (axoloty_network_configured() != settings_ready) fail("the configured report does not follow the settings");
        if (axoloty_network_prepare(10000) != 0U) fail("a bring-up without storage or settings succeeded");
        if (order[0] != '\0' || connect_calls != 0) fail("the driver was used without storage or settings");
        if (axoloty_network_is_active()) fail("a refused bring-up left the network active");
    }
    storage_opens = settings_ready = 1;
    if (axoloty_network_configured() != 1) fail("a configured image reported otherwise");
    bring_up();
    if (axoloty_network_cleanup() != 1U) fail("the network did not come up after the failure was repaired");

    puts("network cleanup tests passed");
    return 0;
}
