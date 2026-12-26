// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_CHECKSUM_H
#define AXOLOTY_ZENOH_CHECKSUM_H

// The checksum that each publication carries as its Zenoh attachment.
//
// The facade contract gives it to the backend. Core's docs/protocol/axoloty-1.md
// owns the format and the rules. No Zenoh and no SDK header, so the host seam
// checks it without a board.

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define ZENOH_CHECKSUM_BYTES 8u

/// The CRC-32C (Castagnoli) of these bytes.
uint32_t zenoh_checksum_crc32c(const uint8_t *bytes, size_t length);

/// Writes the attachment for one publication.
void zenoh_checksum_write(uint8_t out[ZENOH_CHECKSUM_BYTES],
                          const uint8_t *key, size_t key_length,
                          const uint8_t *payload, size_t payload_length);

/// The check of one received attachment, which can arrive in several pieces.
typedef struct {
    uint32_t crc;
    uint32_t head_length;
    uint8_t head[ZENOH_CHECKSUM_BYTES];
} ZenohChecksumCheck;

/// Starts the check of an attachment of the sample with this key and payload.
void zenoh_checksum_begin(ZenohChecksumCheck *check,
                          const uint8_t *key, size_t key_length,
                          const uint8_t *payload, size_t payload_length);

/// Adds the next piece of the attachment.
void zenoh_checksum_add(ZenohChecksumCheck *check, const uint8_t *bytes, size_t length);

/// Returns whether the sample may be delivered.
///
/// A checksum must match. An attachment that is not a checksum is accepted,
/// except on a key that starts with `axoloty/1/`. Do not call this for a sample
/// without an attachment, which is always accepted.
bool zenoh_checksum_accepts(const ZenohChecksumCheck *check, const uint8_t *key, size_t key_length);

#endif
