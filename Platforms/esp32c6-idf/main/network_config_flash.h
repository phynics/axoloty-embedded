// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The network configuration header of an image that reads its settings from
// flash. The build stages this file as axoloty_network_config.h, where the smoke
// profiles get a generated header, so the bootstrap and the transports read both
// through the same names. It holds no setting.

#ifndef AXOLOTY_NETWORK_CONFIG_H
#define AXOLOTY_NETWORK_CONFIG_H

#include <string.h>

#include "network_settings.h"

#define AXOLOTY_NETWORK_CONFIGURED 1
#define AXOLOTY_NETWORK_SETTINGS_IN_FLASH 1

#define axoloty_wifi_ssid axoloty_network_settings.ssid
#define axoloty_wifi_ssid_length strlen(axoloty_network_settings.ssid)
#define axoloty_wifi_password axoloty_network_settings.password
#define axoloty_wifi_password_length strlen(axoloty_network_settings.password)
// One endpoint: an image links one transport, and it reads its own names.
#define axoloty_mqtt_host axoloty_network_settings.host
#define axoloty_mqtt_port axoloty_network_settings.port
#define axoloty_zenoh_host axoloty_network_settings.host
#define axoloty_zenoh_port axoloty_network_settings.port
// Test-harness inputs. A production image has no role and no scenario.
#define axoloty_device_role 0U
#define axoloty_agent_scenario 0U
#define axoloty_runtime_identity ""

#endif
