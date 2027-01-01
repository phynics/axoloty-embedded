// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#ifndef AXOLOTY_ZENOH_PUBLISH_H
#define AXOLOTY_ZENOH_PUBLISH_H

#include <stdbool.h>
#include "axoloty_carrier_v1.h"
#include "axoloty_zenoh.h"

extern const axoloty_publisher_v1 zenoh_publisher;

// Nonzero identity of the task running a synchronous call.
uintptr_t zenoh_publish_task_id(void);

// The receive poll, with the keep-alive it drives kept from waiting.
int32_t zenoh_publish_poll(void *context, uint8_t *key, uint32_t key_capacity, uint32_t *key_length,
                           uint8_t *payload, uint32_t payload_capacity, uint32_t *payload_length);

// Only the experimental caller takes the transport lock without waiting.
bool zenoh_publish_owns_offer(void);
bool zenoh_publish_polling(void);
// The facade holds the transport lock for this poll.
void zenoh_publish_keep_alive(void *session, uint32_t *routers);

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
