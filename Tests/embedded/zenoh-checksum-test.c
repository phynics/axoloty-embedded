// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Vectors for the checksum in Core's docs/protocol/axoloty-1.md, against the
// production source.

#include <string.h>

#include "zenoh_checksum.h"
#include "zenoh_host_test.h"

static bool accepts(const char *key, const uint8_t *payload, size_t payload_length,
                    const uint8_t *attachment, size_t length, size_t piece) {
    const uint8_t *key_bytes = (const uint8_t *)key;
    ZenohChecksumCheck check;
    zenoh_checksum_begin(&check, key_bytes, strlen(key), payload, payload_length);
    for (size_t at = 0; at < length; at += piece) {
        zenoh_checksum_add(&check, attachment + at, length - at < piece ? length - at : piece);
    }
    return zenoh_checksum_accepts(&check, key_bytes, strlen(key));
}

int host_zenoh_checksum_tests(void) {
    uint8_t attachment[ZENOH_CHECKSUM_BYTES + 3];

    // The standard check value of CRC-32C.
    if (zenoh_checksum_crc32c((const uint8_t *)"123456789", 9) != 0xE3069283u) return 0;

    // The key, one zero byte and the payload are one message, and the CRC is
    // written most significant byte first.
    static const uint8_t split[] = {'A', 'X', 'C', '1', 0xAF, 0xD8, 0x97, 0x1B};
    zenoh_checksum_write(attachment, (const uint8_t *)"1234", 4, (const uint8_t *)"6789", 4);
    if (memcmp(attachment, split, sizeof split) != 0) return 0;

    // The example of Core's contract fixture.
    static const char key[] = "axoloty/1/contracts/CHN:sum/source";
    static const uint8_t payload[] = {0, 65, 128, 255, 0, 1, 2, 3, 4, 5, 6, 7};
    static const uint8_t expected[] = {65, 88, 67, 49, 27, 254, 129, 245};
    zenoh_checksum_write(attachment, (const uint8_t *)key, strlen(key), payload, sizeof payload);
    if (memcmp(attachment, expected, sizeof expected) != 0) return 0;
    for (size_t piece = 1; piece <= sizeof expected; ++piece) {
        if (!accepts(key, payload, sizeof payload, expected, sizeof expected, piece)) return 0;
    }

    // Damage in the payload, in the route, and in each byte of the checksum.
    uint8_t damaged_payload[sizeof payload];
    memcpy(damaged_payload, payload, sizeof payload);
    damaged_payload[5] ^= 0x10u;
    if (accepts(key, damaged_payload, sizeof payload, expected, sizeof expected, 8)) return 0;
    if (accepts("axoloty/1/contracts/CHN:sum/sourcf", payload, sizeof payload, expected, sizeof expected, 8)) return 0;
    for (size_t index = 0; index < sizeof expected; ++index) {
        uint8_t damaged[sizeof expected];
        memcpy(damaged, expected, sizeof expected);
        damaged[index] ^= 0x01u;
        if (accepts(key, payload, sizeof payload, damaged, sizeof damaged, 8)) return 0;
    }

    // Reserved bytes after the checksum are covered: added behind a checksum
    // that does not cover them, they are damage.
    memcpy(attachment, expected, sizeof expected);
    memcpy(attachment + sizeof expected, "ext", 3);
    if (accepts(key, payload, sizeof payload, attachment, sizeof attachment, 3)) return 0;
    // Covered by it, they are accepted.
    uint8_t message[sizeof key + sizeof payload + 3];
    memcpy(message, key, sizeof key);
    memcpy(message + sizeof key, payload, sizeof payload);
    memcpy(message + sizeof key + sizeof payload, "ext", 3);
    uint32_t crc = zenoh_checksum_crc32c(message, sizeof message);
    for (int index = 0; index < 4; ++index) attachment[4 + index] = (uint8_t)(crc >> (24 - 8 * index));
    for (size_t piece = 1; piece <= sizeof attachment; ++piece) {
        if (!accepts(key, payload, sizeof payload, attachment, sizeof attachment, piece)) return 0;
    }

    // An attachment that is not a checksum: refused on the reserved routes, even
    // when it is empty or cut short, and accepted on every other one.
    static const uint8_t foreign[] = "not a checksum";
    static const char other[] = "contract/route";
    if (accepts(key, payload, sizeof payload, foreign, sizeof foreign, 4)) return 0;
    if (accepts(key, payload, sizeof payload, foreign, 0, 1)) return 0;
    if (accepts(key, payload, sizeof payload, expected, 7, 7)) return 0;
    if (!accepts(other, payload, sizeof payload, foreign, sizeof foreign, 4)) return 0;
    if (!accepts(other, payload, sizeof payload, foreign, 0, 1)) return 0;
    if (!accepts(other, payload, sizeof payload, expected, 7, 7)) return 0;
    // A checksum that does not match is damage on every route.
    if (accepts(other, payload, sizeof payload, expected, sizeof expected, 8)) return 0;

    // An empty payload is a legal sample.
    zenoh_checksum_write(attachment, (const uint8_t *)key, strlen(key), NULL, 0);
    return accepts(key, NULL, 0, attachment, ZENOH_CHECKSUM_BYTES, 8) ? 1 : 0;
}
