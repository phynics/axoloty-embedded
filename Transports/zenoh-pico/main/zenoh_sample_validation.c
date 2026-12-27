// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include "zenoh_sample_validation.h"

#include "zenoh_carrier_bounds.h"

int axoloty_zenoh_sample_fits(const void *key, size_t key_length, size_t payload_length) {
    return key && key_length > 0 && key_length <= AXOLOTY_CARRIER_MAX_TOPIC_BYTES &&
           payload_length <= AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES;
}

int axoloty_zenoh_sample_is_valid(
    const void *key, int key_length,
    const void *payload, int payload_length) {
    return key_length > 0 && payload_length >= 0 && (payload || payload_length == 0) &&
           axoloty_zenoh_sample_fits(key, (size_t)key_length, (size_t)payload_length);
}
