// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include "zenoh_checksum.h"

#include <string.h>

static const uint8_t checksum_magic[4] = {'A', 'X', 'C', '1'};
static const char reserved_prefix[] = "axoloty/1/";

// CRC-32C, reflected polynomial 0x82F63B78, four bits in one step. A table for
// eight bits takes 1 KiB of flash, and a frame here has at most a few KiB.
static uint32_t add_to_crc(uint32_t crc, const uint8_t *bytes, size_t length) {
    static const uint32_t table[16] = {
        0x00000000u, 0x105EC76Fu, 0x20BD8EDEu, 0x30E349B1u, 0x417B1DBCu, 0x5125DAD3u, 0x61C69362u, 0x7198540Du,
        0x82F63B78u, 0x92A8FC17u, 0xA24BB5A6u, 0xB21572C9u, 0xC38D26C4u, 0xD3D3E1ABu, 0xE330A81Au, 0xF36E6F75u,
    };
    for (size_t index = 0; index < length; ++index) {
        crc ^= bytes[index];
        crc = (crc >> 4) ^ table[crc & 0x0Fu];
        crc = (crc >> 4) ^ table[crc & 0x0Fu];
    }
    return crc;
}

uint32_t zenoh_checksum_crc32c(const uint8_t *bytes, size_t length) {
    return ~add_to_crc(0xFFFFFFFFu, bytes, length);
}

// The zero byte cannot occur in a key, so it separates the key from the payload.
static uint32_t crc_of_sample(const uint8_t *key, size_t key_length, const uint8_t *payload, size_t payload_length) {
    static const uint8_t separator = 0u;
    uint32_t crc = add_to_crc(0xFFFFFFFFu, key, key_length);
    crc = add_to_crc(crc, &separator, 1u);
    return add_to_crc(crc, payload, payload_length);
}

static void write_big_endian(uint8_t out[4], uint32_t value) {
    out[0] = (uint8_t)(value >> 24);
    out[1] = (uint8_t)(value >> 16);
    out[2] = (uint8_t)(value >> 8);
    out[3] = (uint8_t)value;
}

void zenoh_checksum_write(uint8_t out[ZENOH_CHECKSUM_BYTES],
                          const uint8_t *key, size_t key_length,
                          const uint8_t *payload, size_t payload_length) {
    memcpy(out, checksum_magic, sizeof(checksum_magic));
    write_big_endian(out + sizeof(checksum_magic), ~crc_of_sample(key, key_length, payload, payload_length));
}

void zenoh_checksum_begin(ZenohChecksumCheck *check,
                          const uint8_t *key, size_t key_length,
                          const uint8_t *payload, size_t payload_length) {
    check->head_length = 0u;
    check->crc = crc_of_sample(key, key_length, payload, payload_length);
}

void zenoh_checksum_add(ZenohChecksumCheck *check, const uint8_t *bytes, size_t length) {
    while (length > 0u && check->head_length < ZENOH_CHECKSUM_BYTES) {
        check->head[check->head_length++] = *bytes++;
        --length;
    }
    // A later version can add bytes after the checksum. They are covered too.
    check->crc = add_to_crc(check->crc, bytes, length);
}

bool zenoh_checksum_accepts(const ZenohChecksumCheck *check, const uint8_t *key, size_t key_length) {
    if (check->head_length < ZENOH_CHECKSUM_BYTES ||
        memcmp(check->head, checksum_magic, sizeof(checksum_magic)) != 0) {
        size_t prefix_length = sizeof(reserved_prefix) - 1u;
        return key_length < prefix_length || memcmp(key, reserved_prefix, prefix_length) != 0;
    }
    uint8_t expected[4];
    write_big_endian(expected, ~check->crc);
    return memcmp(check->head + sizeof(checksum_magic), expected, sizeof(expected)) == 0;
}
