// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Reads the network settings of a production image from NVS. No message names
// a value: the SSID, the password and the host stay out of the log.

#include "network_settings.h"

#include <string.h>

#include "esp_log.h"
#include "nvs.h"
#include "nvs_flash.h"

#if __has_include("axoloty_network_config.h")
#include "axoloty_network_config.h"
#endif

#if !defined(AXOLOTY_NETWORK_SETTINGS_IN_FLASH)

int axoloty_network_storage_init(void) {
    esp_err_t error = nvs_flash_init();
    if (error == ESP_ERR_NVS_NO_FREE_PAGES || error == ESP_ERR_NVS_NEW_VERSION_FOUND) {
        if (nvs_flash_erase() != ESP_OK) return 0;
        error = nvs_flash_init();
    }
    return error == ESP_OK;
}

int axoloty_network_settings_ready(void) { return 1; }

#else

static const char log_tag[] = "axoloty_network";

int axoloty_network_storage_init(void) {
    const esp_err_t error = nvs_flash_init();
    if (error == ESP_OK) return 1;
    ESP_LOGE(log_tag, "NVS cannot be opened (error 0x%x); this firmware does not erase it", (unsigned)error);
    return 0;
}

AxolotyNetworkSettings axoloty_network_settings;

static const char *read_problem(esp_err_t error) {
    switch (error) {
        case ESP_ERR_NVS_NOT_FOUND: return "missing";
        case ESP_ERR_NVS_INVALID_LENGTH: return "too long";
        case ESP_ERR_NVS_TYPE_MISMATCH: return "of the wrong type";
        default: return "unreadable";
    }
}

// Reads one string of `minimum` or more bytes. Returns NULL, or what is wrong.
static const char *read_string(nvs_handle_t handle, const char *key, char *value, size_t capacity, size_t minimum) {
    size_t size = capacity;
    const esp_err_t error = nvs_get_str(handle, key, value, &size);
    if (error != ESP_OK) return read_problem(error);
    if (size == 0 || size > capacity || memchr(value, 0, size) != value + size - 1) return "truncated";
    return size - 1 < minimum ? "too short" : NULL;
}

// The host becomes part of the carrier's endpoint, so it may hold only the
// characters of a name or an address.
static int host_is_valid(const char *host) {
    for (; *host != '\0'; ++host) {
        const char c = *host;
        if (!((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || strchr(".-_:[]", c))) return 0;
    }
    return 1;
}

// Loads every key. Returns NULL, or what is wrong with the key in `*key`.
static const char *load_settings(nvs_handle_t handle, AxolotyNetworkSettings *settings, const char **key) {
    uint8_t schema = 0;
    *key = "schema";
    esp_err_t error = nvs_get_u8(handle, *key, &schema);
    if (error != ESP_OK) return read_problem(error);
    if (schema != AXOLOTY_SETTINGS_SCHEMA) return "not a version this firmware reads";

    *key = "ssid";
    const char *problem = read_string(handle, *key, settings->ssid, sizeof(settings->ssid), 1);
    if (problem) return problem;
    *key = "password";
    // The bootstrap accepts WPA2 or better, whose passphrase has 8 to 63 bytes.
    problem = read_string(handle, *key, settings->password, sizeof(settings->password), 8);
    if (problem) return problem;
    *key = "host";
    problem = read_string(handle, *key, settings->host, sizeof(settings->host), 1);
    if (problem) return problem;
    if (!host_is_valid(settings->host)) return "not a host name or address";
    *key = "port";
    error = nvs_get_u16(handle, *key, &settings->port);
    if (error != ESP_OK) return read_problem(error);
    return settings->port == 0 ? "zero" : NULL;
}

int axoloty_network_settings_ready(void) {
    static int loaded;
    if (loaded) return 1;
    if (!axoloty_network_storage_init()) return 0;

    nvs_handle_t handle;
    const esp_err_t error = nvs_open(AXOLOTY_SETTINGS_NAMESPACE, NVS_READONLY, &handle);
    if (error != ESP_OK) {
        ESP_LOGE(log_tag, "not configured: no network settings in flash (error 0x%x)", (unsigned)error);
        return 0;
    }
    const char *key = NULL;
    const char *problem = load_settings(handle, &axoloty_network_settings, &key);
    nvs_close(handle);
    if (problem) {
        memset(&axoloty_network_settings, 0, sizeof(axoloty_network_settings));
        ESP_LOGE(log_tag, "not configured: the stored setting '%s' is %s", key, problem);
        return 0;
    }
    loaded = 1;
    return 1;
}

#endif
