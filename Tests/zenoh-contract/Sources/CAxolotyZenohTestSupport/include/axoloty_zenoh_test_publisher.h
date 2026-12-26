// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_EMBEDDED_CONTRACT_TEST_PUBLISHER_H
#define AXOLOTY_EMBEDDED_CONTRACT_TEST_PUBLISHER_H

#include <stddef.h>
#include <stdint.h>

/// Opens a zenoh-c client on the runner's router. It publishes the samples the
/// suite needs, including ones larger than the facade accepts. NULL on failure.
void *axoloty_zenoh_test_publisher_open(void);

/// Publishes bytes labelled `application/cbor`. Returns 0 on success.
int32_t axoloty_zenoh_test_publisher_put(void *publisher, const uint8_t *key, size_t key_length,
                                         const uint8_t *payload, size_t payload_length);

/// Publishes bytes labelled `application/json`. Returns 0 on success.
int32_t axoloty_zenoh_test_publisher_put_json(void *publisher, const uint8_t *key, size_t key_length,
                                              const uint8_t *payload, size_t payload_length);

/// Publishes bytes with no label. Returns 0 on success.
int32_t axoloty_zenoh_test_publisher_put_unlabeled(void *publisher, const uint8_t *key, size_t key_length,
                                                   const uint8_t *payload, size_t payload_length);

/// Publishes bytes labelled `application/cbor` with this attachment, which can
/// be empty. Returns 0 on success.
int32_t axoloty_zenoh_test_publisher_put_with_attachment(void *publisher, const uint8_t *key, size_t key_length,
                                                         const uint8_t *payload, size_t payload_length,
                                                         const uint8_t *attachment, size_t attachment_length);

/// Subscribes to a key until the publisher closes, and keeps the attachment of
/// the first sample that has one. Call it once for each publisher. Returns 0 on
/// success.
int32_t axoloty_zenoh_test_publisher_observe(void *publisher, const uint8_t *key, size_t key_length);

/// Copies the attachment that observe kept. Returns its length, or 0 when none
/// has arrived.
size_t axoloty_zenoh_test_publisher_observed_attachment(void *publisher, uint8_t *output, size_t capacity);

/// Closes and releases a publisher returned by open. No sample may be on its way
/// to an observed key.
void axoloty_zenoh_test_publisher_close(void *publisher);

#endif
