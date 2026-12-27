// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// ESP32-C6 Wi-Fi, NVS, and IP lifecycle. Carrier mechanics are supplied by the
// selected transport.

#include "esp_event.h"
#include "esp_log.h"
#include "esp_netif.h"
#include "esp_timer.h"
#include "esp_wifi.h"
#include "network_settings.h"
#include "embedded_shared_flags.h"
#include "network_bootstrap.h"
#include "freertos/FreeRTOS.h"
#include "freertos/event_groups.h"
#include "freertos/task.h"
#include <stdint.h>
#include <string.h>

// Optional selected-transport lifecycle hooks preserve transport-owned state
// boundaries without making the platform depend on a particular carrier.
__attribute__((weak)) int axoloty_transport_network_prepare(void) { return 1; }
__attribute__((weak)) void axoloty_transport_network_cleanup(void) {}

#if __has_include("axoloty_network_config.h")
#include "axoloty_network_config.h"
#else
#define AXOLOTY_NETWORK_CONFIGURED 0
#endif

#ifndef AXOLOTY_DEVICE_DISPLAY_NAME
#define AXOLOTY_DEVICE_DISPLAY_NAME "ESP32-C6 A"
#endif

#ifndef AXOLOTY_EXTENDED_WIFI_RETRY
#define AXOLOTY_EXTENDED_WIFI_RETRY 0
#endif

#define WIFI_BIT (1U << 0)
#define IP_BIT (1U << 1)
#define WIFI_FAIL_BIT (1U << 2)
#define WIFI_STOPPED_BIT (1U << 3)

// How long one cleanup may wait, in total, for the Wi-Fi driver to report that it
// disconnected and stopped. esp_wifi_disconnect() and esp_wifi_stop() are requests
// to the driver task; esp_wifi_deinit() waits five seconds for that task and logs
// "wifi:timeout when WiFi un-init" when it is still busy (#129).
#define NETWORK_CLEANUP_BUDGET_MS 2000U

static EventGroupHandle_t network_events;
static esp_netif_t *network_netif;
static AxolotyAtomicUInt network_wifi_retry_count;
static AxolotyAtomicUInt network_ip_count;
static AxolotyAtomicUInt network_retries;
static esp_timer_handle_t retry_timer;
static AxolotyAtomicUInt retry_tick_pending;
// Owned by the event loop. A zero delay means no retry is armed.
static uint32_t retry_start_ms, retry_delay_ms;
static const char retry_event[] = "axoloty_wifi_retry";
static AxolotyAtomicInt network_forced_wifi_disconnect;
static int network_event_loop_ready;
static int network_wifi_initialized;
static int network_wifi_started;
static int network_wifi_handler_registered;
static int network_ip_handler_registered;
static AxolotyAtomicInt network_cleaning_up;
static int network_session_established;
static uint32_t network_overall_start;
static unsigned int network_overall_deadline_ms;

static int network_deadline(uint32_t start, uint32_t timeout) {
    return (uint32_t)(esp_timer_get_time() / 1000ULL) - start < timeout;
}

static TickType_t network_wait_ticks(uint32_t start, uint32_t timeout, uint32_t maximum_wait_ms) {
    uint32_t elapsed = (uint32_t)(esp_timer_get_time() / 1000ULL) - start;
    if (elapsed >= timeout) return 0;
    uint32_t remaining = timeout - elapsed;
    return pdMS_TO_TICKS(remaining < maximum_wait_ms ? remaining : maximum_wait_ms);
}

unsigned int axoloty_network_ip_acquisitions(void) {
    return axoloty_atomic_uint_load(&network_ip_count);
}

unsigned int axoloty_network_unforced_retries(void) {
    return axoloty_atomic_uint_load(&network_retries);
}

#ifdef AXOLOTY_LOAD_TIMING
// The sole event-loop writer publishes immutable entries after the driver
// returns. Never write to the UART or wait for the load task on this path.
static AxolotyRetryTiming retry_timings[AXOLOTY_RETRY_TIMING_LIMIT];
static AxolotyAtomicUInt completed_retries;

int axoloty_network_retry_timing(unsigned index, AxolotyRetryTiming *timing) {
    if (index >= axoloty_atomic_uint_load(&completed_retries)) return 0;
    *timing = retry_timings[index];
    return 1;
}
#endif

static esp_err_t reconnect_wifi(void) {
    axoloty_atomic_uint_fetch_add(&network_retries, 1U);
#ifdef AXOLOTY_LOAD_TIMING
    unsigned start = (unsigned)esp_timer_get_time();
    esp_err_t result = esp_wifi_connect();
    unsigned elapsed = (unsigned)esp_timer_get_time() - start;
    unsigned index = axoloty_atomic_uint_load(&completed_retries);
    if (index < AXOLOTY_RETRY_TIMING_LIMIT) {
        retry_timings[index] = (AxolotyRetryTiming){start, elapsed};
        axoloty_atomic_uint_store(&completed_retries, index + 1U);
    }
    return result;
#else
    return esp_wifi_connect();
#endif
}

// Keep all driver calls on the event loop. The timer never touches the driver
// or the event group, both of which can go away during teardown.
static void retry_tick(void *arg) {
    (void)arg;
    // Never block the shared timer task. If the queue is full, the periodic
    // timer tries again 100 ms later. Only the event loop consumes the retry.
    if (axoloty_atomic_uint_fetch_or(&retry_tick_pending, 1U)) return;
    if (esp_event_post(retry_event, 0, NULL, 0, 0) != ESP_OK) {
        axoloty_atomic_uint_store(&retry_tick_pending, 0U);
    }
}

static void retry_network(void *arg, esp_event_base_t base, int32_t id, void *data) {
    (void)arg; (void)base; (void)id; (void)data;
    axoloty_atomic_uint_store(&retry_tick_pending, 0U);
    if (!retry_delay_ms || network_deadline(retry_start_ms, retry_delay_ms)) return;
    retry_delay_ms = 0;
    (void)esp_timer_stop(retry_timer);
    if (axoloty_atomic_int_load(&network_cleaning_up) ||
        axoloty_atomic_int_load(&network_forced_wifi_disconnect) ||
        axoloty_atomic_uint_load(&network_wifi_retry_count) < 5U) return;
    if (axoloty_network_deadline_remaining_ms()) {
        if (reconnect_wifi() == ESP_OK) return;
    }
    xEventGroupSetBits(network_events, WIFI_FAIL_BIT);
}

// After five immediate attempts on an established link, retry with backoff
// while the application's overall network deadline still has time. Allocate
// only on this path. Cold boot and explicit disconnect retain their own limits.
static int schedule_retry(unsigned attempts) {
    unsigned delay_ms = attempts >= 8U ? 4000U : 500U << (attempts - 5U);
    if (!axoloty_network_ip_acquisitions() || axoloty_network_deadline_remaining_ms() <= delay_ms) return 0;
    if (!retry_timer) {
        axoloty_atomic_uint_store(&retry_tick_pending, 0U);
        const esp_timer_create_args_t timer = { .callback = retry_tick, .name = "wifi_retry" };
        if (esp_timer_create(&timer, &retry_timer) != ESP_OK) return 0;
        if (esp_event_handler_register(retry_event, 0, retry_network, NULL) != ESP_OK) {
            esp_timer_delete(retry_timer);
            retry_timer = NULL;
            return 0;
        }
    }
    if (retry_delay_ms) return 1;
    retry_start_ms = (uint32_t)(esp_timer_get_time() / 1000ULL);
    if (esp_timer_start_periodic(retry_timer, 100000ULL) != ESP_OK) return 0;
    retry_delay_ms = delay_ms;
    axoloty_atomic_uint_fetch_add(&network_wifi_retry_count, 1U);
    return 1;
}

static void network_ip_event(void *arg, esp_event_base_t base, int32_t id, void *data) {
    (void)arg; (void)base; (void)data;
    if (id == IP_EVENT_STA_GOT_IP) {
        axoloty_atomic_uint_store(&network_wifi_retry_count, 0);
        if (retry_timer) {
            retry_delay_ms = 0;
            (void)esp_timer_stop(retry_timer);
        }
        axoloty_atomic_uint_fetch_add(&network_ip_count, 1U);
        if (AXOLOTY_EXTENDED_WIFI_RETRY) xEventGroupClearBits(network_events, WIFI_FAIL_BIT);
        xEventGroupSetBits(network_events, IP_BIT);
    }
}

static void network_wifi_event(void *arg, esp_event_base_t base, int32_t id, void *data) {
    (void)arg; (void)base; (void)data;
    if (id == WIFI_EVENT_STA_STOP) {
        xEventGroupSetBits(network_events, WIFI_STOPPED_BIT);
    } else if (axoloty_atomic_int_load(&network_cleaning_up)) {
        // Teardown asked for this: report the disconnect and never reconnect.
        if (id == WIFI_EVENT_STA_DISCONNECTED) xEventGroupSetBits(network_events, WIFI_FAIL_BIT);
    } else if (id == WIFI_EVENT_STA_START) esp_wifi_connect();
    else if (id == WIFI_EVENT_STA_DISCONNECTED) {
        if (AXOLOTY_EXTENDED_WIFI_RETRY) xEventGroupClearBits(network_events, IP_BIT);
        unsigned attempts = axoloty_atomic_uint_load(&network_wifi_retry_count);
        if (axoloty_atomic_int_load(&network_forced_wifi_disconnect)) {
            xEventGroupSetBits(network_events, WIFI_FAIL_BIT);
        } else if (attempts < 5U) {
            axoloty_atomic_uint_fetch_add(&network_wifi_retry_count, 1U);
            (void)reconnect_wifi();
        } else if (!AXOLOTY_EXTENDED_WIFI_RETRY || !schedule_retry(attempts)) {
            xEventGroupSetBits(network_events, WIFI_FAIL_BIT);
        }
    }
}

unsigned int axoloty_network_prepare(unsigned int overall_deadline_ms) {
#if !AXOLOTY_NETWORK_CONFIGURED
    (void)overall_deadline_ms;
    return 0;
#else
    const uint32_t start = (uint32_t)(esp_timer_get_time() / 1000ULL);
    axoloty_atomic_uint_store(&network_ip_count, 0U);
    axoloty_atomic_uint_store(&network_retries, 0U);
#ifdef AXOLOTY_LOAD_TIMING
    axoloty_atomic_uint_store(&completed_retries, 0U);
#endif
    network_overall_start = start;
    network_overall_deadline_ms = overall_deadline_ms;
    network_event_loop_ready = 0;
    network_wifi_initialized = 0;
    network_wifi_started = 0;
    network_wifi_handler_registered = 0;
    network_ip_handler_registered = 0;
    axoloty_atomic_uint_store(&network_wifi_retry_count, 0);
    axoloty_atomic_int_store(&network_forced_wifi_disconnect, 0);
    axoloty_atomic_int_store(&network_cleaning_up, 0);
    network_session_established = 0;
    if (!axoloty_transport_network_prepare()) return 0;

    // An image that reads its settings from flash never erases NVS: a failure is
    // reported and ends the bring-up. The Wi-Fi driver has not started here, so the
    // data it keeps in NVS stays too. An operator repairs the partition
    // (docs/network-settings.md). An image with compiled settings erases and retries.
    if (!axoloty_network_storage_init() || !axoloty_network_settings_ready()) return 0;
    if (esp_netif_init() != ESP_OK || esp_event_loop_create_default() != ESP_OK) return 0;
    network_event_loop_ready = 1;
    network_events = xEventGroupCreate();
    if (!network_events) goto network_prepare_failed;
    network_netif = esp_netif_create_default_wifi_sta();
    if (!network_netif) goto network_prepare_failed;
    wifi_init_config_t init = WIFI_INIT_CONFIG_DEFAULT();
    // The Wi-Fi driver logs warnings from its own task at arbitrary moments
    // (block-ack negotiation, for one). They share the UART with the
    // structured smoke records, which are written in fragments, so a warning
    // can land inside a record and corrupt it. Keep driver errors, drop the
    // asynchronous warnings and info.
    esp_log_level_set("wifi", ESP_LOG_ERROR);
    if (esp_wifi_init(&init) != ESP_OK) goto network_prepare_failed;
    network_wifi_initialized = 1;
    if (esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, network_wifi_event, NULL) != ESP_OK) {
        goto network_prepare_failed;
    }
    network_wifi_handler_registered = 1;
    if (esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, network_ip_event, NULL) != ESP_OK) {
        goto network_prepare_failed;
    }
    network_ip_handler_registered = 1;
    wifi_config_t wifi = { 0 };
    memcpy(wifi.sta.ssid, axoloty_wifi_ssid, axoloty_wifi_ssid_length);
    memcpy(wifi.sta.password, axoloty_wifi_password, axoloty_wifi_password_length);
    wifi.sta.threshold.authmode = WIFI_AUTH_WPA2_PSK;
    if (esp_wifi_set_mode(WIFI_MODE_STA) != ESP_OK || esp_wifi_set_config(WIFI_IF_STA, &wifi) != ESP_OK ||
        esp_wifi_start() != ESP_OK) goto network_prepare_failed;
    network_wifi_started = 1;
    EventBits_t bits = xEventGroupWaitBits(
        network_events, WIFI_FAIL_BIT | IP_BIT, pdFALSE, pdFALSE,
        network_wait_ticks(start, overall_deadline_ms, 30000));
    if ((bits & IP_BIT) == 0 || !network_deadline(start, overall_deadline_ms)) goto network_prepare_failed;
    network_session_established = 1;
    return 3U;
network_prepare_failed:
    axoloty_network_cleanup();
    return 0;
#endif
}

unsigned int axoloty_network_reconnect_wait(unsigned int deadline_ms) {
#if !AXOLOTY_NETWORK_CONFIGURED
    (void)deadline_ms;
    return 0;
#else
    if (!network_wifi_started || !network_events) return 0;
    uint32_t start = (uint32_t)(esp_timer_get_time() / 1000ULL);
    xEventGroupClearBits(network_events, WIFI_FAIL_BIT | IP_BIT);
    axoloty_atomic_int_store(&network_forced_wifi_disconnect, 1);
    if (esp_wifi_disconnect() != ESP_OK) {
        axoloty_atomic_int_store(&network_forced_wifi_disconnect, 0);
        return 0;
    }
    EventBits_t disconnected = xEventGroupWaitBits(
        network_events, WIFI_FAIL_BIT, pdTRUE, pdFALSE,
        network_wait_ticks(start, deadline_ms, 5000));
    axoloty_atomic_int_store(&network_forced_wifi_disconnect, 0);
    if (!(disconnected & WIFI_FAIL_BIT)) return 0;
    vTaskDelay(pdMS_TO_TICKS(500));
    if (esp_wifi_connect() != ESP_OK) return 0;
    EventBits_t connected = xEventGroupWaitBits(
        network_events, WIFI_FAIL_BIT | IP_BIT, pdFALSE, pdFALSE,
        network_wait_ticks(start, deadline_ms, 30000));
    if (!(connected & IP_BIT) || !network_deadline(start, deadline_ms) ||
        !network_deadline(network_overall_start, network_overall_deadline_ms)) return 0;
    return 3U;
#endif
}

int axoloty_network_is_active(void) {
    return network_events != NULL;
}

unsigned int axoloty_network_deadline_remaining_ms(void) {
    if (!network_events) return 0;
    uint32_t now = (uint32_t)(esp_timer_get_time() / 1000ULL);
    uint32_t elapsed = now - network_overall_start;
    if (elapsed >= network_overall_deadline_ms) return 0;
    return network_overall_deadline_ms - elapsed;
}

// A selected transport may override these optional probe-data operations.
// Profiles without a network probe keep the platform seam linkable.
__attribute__((weak)) int axoloty_network_copy_topic(unsigned char *buffer, int capacity) {
    (void)buffer;
    (void)capacity;
    return 0;
}

__attribute__((weak)) int axoloty_network_copy_payload(unsigned char *buffer, int capacity) {
    (void)buffer;
    (void)capacity;
    return 0;
}

unsigned int axoloty_network_cleanup(void) {
#if !AXOLOTY_NETWORK_CONFIGURED
    return 0;
#else
    // Keep the Wi-Fi event handler registered until the driver has reported that
    // it stopped, and wait for those reports before deinitializing it: the
    // driver finishes a disconnect and a stop asynchronously, and deinitializing
    // while it is busy costs the driver's five-second timeout (#129).
    //
    // A bring-up that failed is still inside its caller's overall deadline, so its
    // teardown waits no longer than what remains of it. A session that came up has
    // met that deadline, which on the sensor node expires long before a session
    // ends; its teardown has the fixed budget, shared by both waits.
    const uint32_t cleanup_start = (uint32_t)(esp_timer_get_time() / 1000ULL);
    uint32_t cleanup_budget = NETWORK_CLEANUP_BUDGET_MS;
    if (!network_session_established) {
        const uint32_t remaining = axoloty_network_deadline_remaining_ms();
        if (remaining < cleanup_budget) cleanup_budget = remaining;
    }
    axoloty_atomic_int_store(&network_cleaning_up, 1);
    if (network_events) xEventGroupClearBits(network_events, WIFI_FAIL_BIT | WIFI_STOPPED_BIT);
    wifi_ap_record_t associated;
    const int was_associated = network_wifi_started && network_events &&
        esp_wifi_sta_get_ap_info(&associated) == ESP_OK;
    esp_err_t disconnect = !network_wifi_started || esp_wifi_disconnect() == ESP_OK ? ESP_OK : ESP_FAIL;
    int disconnect_reported = 1;
    if (was_associated && disconnect == ESP_OK) {
        const EventBits_t seen = xEventGroupWaitBits(network_events, WIFI_FAIL_BIT, pdFALSE, pdFALSE,
                                                     network_wait_ticks(cleanup_start, cleanup_budget, cleanup_budget));
        disconnect_reported = (seen & WIFI_FAIL_BIT) != 0;
    }
    esp_err_t stop = !network_wifi_started || esp_wifi_stop() == ESP_OK ? ESP_OK : ESP_FAIL;
    int stop_reported = 1;
    if (network_wifi_started && network_events && stop == ESP_OK) {
        const EventBits_t seen = xEventGroupWaitBits(network_events, WIFI_STOPPED_BIT, pdFALSE, pdFALSE,
                                                     network_wait_ticks(cleanup_start, cleanup_budget, cleanup_budget));
        stop_reported = (seen & WIFI_STOPPED_BIT) != 0;
    }
    if (network_wifi_handler_registered) {
        esp_event_handler_unregister(WIFI_EVENT, ESP_EVENT_ANY_ID, network_wifi_event);
    }
    if (network_ip_handler_registered) {
        esp_event_handler_unregister(IP_EVENT, IP_EVENT_STA_GOT_IP, network_ip_event);
    }
    if (retry_timer) {
        (void)esp_timer_stop(retry_timer);
        esp_event_handler_unregister(retry_event, 0, retry_network);
        retry_delay_ms = 0;
        esp_timer_delete(retry_timer);
        retry_timer = NULL;
    }
    esp_err_t deinit = !network_wifi_initialized || esp_wifi_deinit() == ESP_OK ? ESP_OK : ESP_FAIL;
    if (network_netif) esp_netif_destroy_default_wifi(network_netif);
    network_netif = NULL;
    if (network_event_loop_ready) esp_event_loop_delete_default();
    if (network_events) vEventGroupDelete(network_events);
    network_events = NULL;
    network_event_loop_ready = 0;
    network_wifi_initialized = 0;
    network_wifi_started = 0;
    network_wifi_handler_registered = 0;
    network_ip_handler_registered = 0;
    axoloty_atomic_uint_store(&network_wifi_retry_count, 0);
    axoloty_atomic_int_store(&network_forced_wifi_disconnect, 0);
    axoloty_atomic_int_store(&network_cleaning_up, 0);
    network_session_established = 0;
    axoloty_transport_network_cleanup();
    const int complete = disconnect == ESP_OK && stop == ESP_OK && deinit == ESP_OK &&
        disconnect_reported && stop_reported;
    if (!complete) {
        // The application ignores this result and starts a new session, which
        // initializes the driver again; a fixed line keeps the failure visible.
        ESP_LOGW("axoloty_network", "cleanup incomplete: disconnect=%d stop=%d deinit=%d disconnect_reported=%d stop_reported=%d",
                 (int)disconnect, (int)stop, (int)deinit, disconnect_reported, stop_reported);
    }
    return complete;
#endif
}

int axoloty_network_configured(void) {
#if AXOLOTY_NETWORK_CONFIGURED
    return axoloty_network_settings_ready();
#else
    return 0;
#endif
}

unsigned int axoloty_network_role(void) {
#if AXOLOTY_NETWORK_CONFIGURED
    return axoloty_device_role;
#else
    return 0;
#endif
}

unsigned int axoloty_network_scenario(void) {
#if AXOLOTY_NETWORK_CONFIGURED
    return axoloty_agent_scenario;
#else
    return 0;
#endif
}

// Copies the operator-configured device display name into caller storage and
// returns its length. The application builds its advertised object from these
// bytes, so a board name never appears in application source.
int axoloty_device_display_name(unsigned char *buffer, int capacity) {
    const char *name = AXOLOTY_DEVICE_DISPLAY_NAME;
    size_t length = strlen(name);
    if (!buffer || capacity <= (int)length) return -1;
    memcpy(buffer, name, length);
    return (int)length;
}
