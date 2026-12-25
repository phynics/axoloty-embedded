// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Hardware-free check of the settings a production image reads from flash (#167).
//
// It compiles the real loader, the real staged configuration header and the real
// Zenoh endpoint against an in-memory NVS. Settings that are missing, incomplete,
// truncated, too long or of another version must read as "not configured", with a
// reason on the log and no value in it.

#include <stdarg.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "axoloty_network_config.h"
#include "nvs.h"
#include "zenoh_endpoint.h"

typedef enum { ABSENT, U8, U16, STR } Type;
typedef struct { const char *key; Type type; unsigned number; char bytes[128]; size_t size; } Entry;

static Entry entries[5];
static int namespace_exists, open_handles, opened_for_writing;
static esp_err_t init_result;
static char log_text[256];

void stub_log_error(const char *tag, const char *format, ...) {
    (void)tag;
    va_list arguments;
    va_start(arguments, format);
    vsnprintf(log_text, sizeof(log_text), format, arguments);
    va_end(arguments);
}
esp_err_t nvs_flash_init(void) { return init_result; }
esp_err_t nvs_open(const char *name, nvs_open_mode_t mode, nvs_handle_t *handle) {
    if (mode != NVS_READONLY) opened_for_writing = 1;
    if (!namespace_exists || strcmp(name, "axoloty_net") != 0) return ESP_ERR_NVS_NOT_FOUND;
    ++open_handles;
    *handle = 1;
    return ESP_OK;
}
void nvs_close(nvs_handle_t handle) { (void)handle; --open_handles; }
static Entry *entry(const char *key) {
    for (int index = 0; index < 5; ++index) if (strcmp(entries[index].key, key) == 0) return &entries[index];
    abort();
}
static esp_err_t find(const char *key, Type type, Entry **found) {
    *found = entry(key);
    if ((*found)->type == ABSENT) return ESP_ERR_NVS_NOT_FOUND;
    return (*found)->type == type ? ESP_OK : ESP_ERR_NVS_TYPE_MISMATCH;
}
esp_err_t nvs_get_u8(nvs_handle_t handle, const char *key, uint8_t *value) {
    (void)handle;
    Entry *found;
    const esp_err_t error = find(key, U8, &found);
    if (error == ESP_OK) *value = (uint8_t)found->number;
    return error;
}
esp_err_t nvs_get_u16(nvs_handle_t handle, const char *key, uint16_t *value) {
    (void)handle;
    Entry *found;
    const esp_err_t error = find(key, U16, &found);
    if (error == ESP_OK) *value = (uint16_t)found->number;
    return error;
}
esp_err_t nvs_get_str(nvs_handle_t handle, const char *key, char *value, size_t *length) {
    (void)handle;
    Entry *found;
    const esp_err_t error = find(key, STR, &found);
    if (error != ESP_OK) return error;
    const size_t capacity = *length;
    *length = found->size;
    if (found->size > capacity) return ESP_ERR_NVS_INVALID_LENGTH;
    memcpy(value, found->bytes, found->size);
    return ESP_OK;
}

static const char *current = "";
static void fail(const char *message) {
    fprintf(stderr, "network-settings-test: %s: %s (log: %s)\n", current, message, log_text);
    exit(1);
}
static void set_string(const char *key, const char *value) {
    Entry *target = entry(key);
    target->type = STR;
    target->size = strlen(value) + 1;
    memcpy(target->bytes, value, target->size);
}
static void set_filled(const char *key, size_t length) {
    char value[128];
    memset(value, 'x', length);
    value[length] = '\0';
    set_string(key, value);
}
static void store_valid(const char *name) {
    current = name;
    static const char *const keys[] = { "schema", "ssid", "password", "host", "port" };
    memset(entries, 0, sizeof(entries));
    for (int index = 0; index < 5; ++index) entries[index].key = keys[index];
    entry("schema")->type = U8;
    entry("schema")->number = 1;
    set_string("ssid", "made-up-network");
    set_string("password", "made-up-secret");
    set_string("host", "192.0.2.7");
    entry("port")->type = U16;
    entry("port")->number = 7447;
    namespace_exists = 1;
    init_result = ESP_OK;
    log_text[0] = '\0';
}
static void expect_refused(const char *reason) {
    static const AxolotyNetworkSettings empty;
    if (axoloty_network_settings_ready() != 0) fail("the settings were accepted");
    if (strstr(log_text, reason) == NULL) { fprintf(stderr, "expected: %s\n", reason); fail("the reason is missing"); }
    if (strstr(log_text, "made-up") || strstr(log_text, "192.0") || strstr(log_text, "xxx")) fail("the log holds a setting");
    if (memcmp(&axoloty_network_settings, &empty, sizeof(empty)) != 0) fail("refused settings stayed in memory");
    if (open_handles != 0) fail("a handle stayed open");
}

int main(void) {
    // The loader keeps the first settings it accepts, so every refusal comes first.
    store_valid("empty partition");
    namespace_exists = 0;
    expect_refused("no network settings in flash");

    // Whatever NVS reports, the settings are not read and nothing is erased.
    static const esp_err_t storage_errors[] = { ESP_ERR_NVS_NO_FREE_PAGES, ESP_ERR_NVS_NEW_VERSION_FOUND, 0x101, -1 };
    for (size_t index = 0; index < sizeof(storage_errors) / sizeof(storage_errors[0]); ++index) {
        store_valid("storage error");
        init_result = storage_errors[index];
        if (axoloty_network_storage_init() != 0) fail("a storage error was not returned");
        expect_refused("this firmware does not erase it");
    }

    static const char *const keys[] = { "schema", "ssid", "password", "host", "port" };
    for (int index = 0; index < 5; ++index) {
        char reason[64];
        store_valid("missing key");
        entry(keys[index])->type = ABSENT;
        snprintf(reason, sizeof(reason), "'%s' is missing", keys[index]);
        expect_refused(reason);
        store_valid("wrong type");
        entry(keys[index])->type = index == 0 ? U16 : U8;
        snprintf(reason, sizeof(reason), "'%s' is of the wrong type", keys[index]);
        expect_refused(reason);
    }

    static const unsigned versions[] = { 0, 2, 255 };
    for (int index = 0; index < 3; ++index) {
        store_valid("wrong version");
        entry("schema")->number = versions[index];
        expect_refused("'schema' is not a version this firmware reads");
    }

    static const struct { const char *key; size_t maximum; } strings[] = { { "ssid", 32 }, { "password", 63 }, { "host", 63 } };
    for (int index = 0; index < 3; ++index) {
        const char *key = strings[index].key;
        char reason[64];
        store_valid("too long");
        set_filled(key, strings[index].maximum + 1);
        snprintf(reason, sizeof(reason), "'%s' is too long", key);
        expect_refused(reason);
        store_valid("much too long");
        set_filled(key, 127);
        expect_refused(reason);
        snprintf(reason, sizeof(reason), "'%s' is truncated", key);
        store_valid("no terminator");
        entry(key)->size -= 1;
        expect_refused(reason);
        store_valid("embedded zero");
        entry(key)->bytes[3] = '\0';
        expect_refused(reason);
        store_valid("no bytes");
        entry(key)->size = 0;
        expect_refused(reason);
        store_valid("empty string");
        set_string(key, "");
        snprintf(reason, sizeof(reason), "'%s' is too short", key);
        expect_refused(reason);
    }
    store_valid("short password");
    set_filled("password", 7);
    expect_refused("'password' is too short");
    static const char *const hosts[] = { "made-up host", "user@made-up", "made-up/path", "made-up\"", "made-up\\", "made-up\n" };
    for (int index = 0; index < 6; ++index) {
        store_valid("bad host");
        set_string("host", hosts[index]);
        expect_refused("'host' is not a host name or address");
    }
    store_valid("port zero");
    entry("port")->number = 0;
    expect_refused("'port' is zero");

    // The largest legal value of every field, read through the names that the
    // bootstrap and the transports use.
    store_valid("accepted settings");
    set_filled("ssid", 32);
    set_filled("password", 63);
    set_filled("host", 63);
    entry("port")->number = 65535;
    if (axoloty_network_settings_ready() != 1) fail("legal settings were refused");
    if (log_text[0] != '\0') fail("accepted settings were logged");
    if (open_handles != 0 || opened_for_writing) fail("the partition was not opened for reading only and closed");
    if (axoloty_wifi_ssid_length != 32 || axoloty_wifi_password_length != 63) fail("a length is wrong");
    if (strcmp(axoloty_mqtt_host, entry("host")->bytes) != 0 || axoloty_mqtt_port != 65535) fail("the broker is wrong");
    unsigned char endpoint[128];
    char expected[sizeof(((Entry *)0)->bytes) + sizeof("tcp/:65535")];
    const int length = axoloty_zenoh_copy_endpoint(endpoint, (int)sizeof(endpoint));
    snprintf(expected, sizeof(expected), "tcp/%s:65535", entry("host")->bytes);
    if (length != (int)strlen(expected) || memcmp(endpoint, expected, (size_t)length) != 0) fail("the endpoint is wrong");
    if (axoloty_network_settings_ready() != 1) fail("loaded settings were lost");

    puts("network settings tests passed");
    return 0;
}
