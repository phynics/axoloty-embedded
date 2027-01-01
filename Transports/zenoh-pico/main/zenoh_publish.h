// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#ifndef AXOLOTY_ZENOH_PUBLISH_H
#define AXOLOTY_ZENOH_PUBLISH_H

#include <stdbool.h>
#include "axoloty_carrier_v1.h"
#include "axoloty_zenoh.h"

extern const axoloty_publisher_v1 zenoh_publisher;

// Nonzero identity of the task running a synchronous call.
uintptr_t zenoh_publish_task_id(void);

// Only the experimental caller takes the transport lock without waiting.
bool zenoh_publish_owns_offer(void);

#ifdef AXOLOTY_BACKGROUND_PUBLISH
// The platform owns a single, statically allocated worker for the image.
bool zenoh_publish_worker_start(void);
void zenoh_publish_worker_signal(void);
void zenoh_publish_worker_step(void);
bool zenoh_publish_pending(void);
bool zenoh_publish_deferred(const axoloty_zenoh_session_t *session, const uint8_t *key, uint32_t key_length,
                            const uint8_t *payload, uint32_t payload_length, axoloty_zenoh_result_t *result);
#endif
#endif
