// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The network settings of an image that reads them from flash, and the NVS
// partition that holds them. docs/network-settings.md describes the layout.

#ifndef AXOLOTY_NETWORK_SETTINGS_H
#define AXOLOTY_NETWORK_SETTINGS_H

#include <stdint.h>

// The stored layout. Raise the schema when a key changes meaning, is added or
// is removed, together with tools/network-settings.py.
#define AXOLOTY_SETTINGS_NAMESPACE "axoloty_net"
#define AXOLOTY_SETTINGS_SCHEMA 1U

// Sizes include the terminating zero byte that NVS stores with a string.
typedef struct {
    char ssid[33];
    char password[64];
    char host[64];
    uint16_t port;
} AxolotyNetworkSettings;

// Zero until axoloty_network_settings_ready() returned 1.
extern AxolotyNetworkSettings axoloty_network_settings;

// Opens the NVS partition and returns 1, or 0 on failure. It may be called again:
// ESP-IDF 5.4 returns at once when the partition is already open. An image that
// reads its settings from flash logs the error and never erases: only the operator
// may delete the settings. An image with compiled settings has none to lose, so it
// erases a partition that is full or has a newer format, and opens it again.
int axoloty_network_storage_init(void);

// Returns 1 when the image can join a network. An image that reads its settings
// from flash loads them on the first call, and logs why when it cannot. An image
// with compiled settings is always ready.
int axoloty_network_settings_ready(void);

#endif
