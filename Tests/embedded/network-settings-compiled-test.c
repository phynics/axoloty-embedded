// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Hardware-free check of network_settings.c in an image with compiled settings, as
// the smoke profiles build it: always ready, and NVS is erased and opened again
// when it is full or has a newer format. NVS holds no settings of such an image.

#include <stdio.h>
#include <stdlib.h>

#include "network_settings.h"
#include "nvs.h"

static esp_err_t init_results[2], erase_result;
static int inits, erases;

void stub_log_error(const char *tag, const char *format, ...) { (void)tag; (void)format; }
esp_err_t nvs_flash_init(void) {
    if (inits == 2 || erases != inits) { fprintf(stderr, "network-settings-compiled-test: unexpected init\n"); exit(1); }
    return init_results[inits++];
}
esp_err_t nvs_flash_erase(void) { ++erases; return erase_result; }

static void check(const char *name, esp_err_t first, esp_err_t erase, esp_err_t second,
                  int opened, int expected_inits, int expected_erases) {
    init_results[0] = first;
    init_results[1] = second;
    erase_result = erase;
    inits = erases = 0;
    if (axoloty_network_storage_init() != opened || inits != expected_inits || erases != expected_erases) {
        fprintf(stderr, "network-settings-compiled-test: %s: %d inits, %d erases\n", name, inits, erases);
        exit(1);
    }
}

int main(void) {
    static const esp_err_t repaired[] = { ESP_ERR_NVS_NO_FREE_PAGES, ESP_ERR_NVS_NEW_VERSION_FOUND };
    check("healthy partition", ESP_OK, ESP_OK, ESP_OK, 1, 1, 0);
    check("other error", 0x101, ESP_OK, ESP_OK, 0, 1, 0);
    for (int index = 0; index < 2; ++index) {
        check("erase and retry", repaired[index], ESP_OK, ESP_OK, 1, 2, 1);
        check("failed erase", repaired[index], 0x101, ESP_OK, 0, 1, 1);
        check("failed retry", repaired[index], ESP_OK, repaired[index], 0, 2, 1);
    }
    if (axoloty_network_settings_ready() != 1) { fprintf(stderr, "network-settings-compiled-test: not ready\n"); return 1; }
    puts("compiled network settings tests passed");
    return 0;
}
