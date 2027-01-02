// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

#include "zenoh_link.h"

_Static_assert(__atomic_always_lock_free(sizeof(uint32_t), 0), "the link record needs lock-free words");

static uint32_t observation;
// The cause in the low byte and the submission flag above it, in one store.
static uint32_t publish;

void zenoh_link_note(ZenohLinkObservation value) {
    __atomic_store_n(&observation, (uint32_t)value, __ATOMIC_RELEASE);
}

void zenoh_link_forget(void) { zenoh_link_note(ZENOH_LINK_UNOBSERVED); }

ZenohLinkObservation zenoh_link_taken(void) {
    return (ZenohLinkObservation)__atomic_exchange_n(&observation, (uint32_t)ZENOH_LINK_UNOBSERVED,
                                                     __ATOMIC_ACQ_REL);
}

void zenoh_publish_note(ZenohPublishCause cause, bool maybe_submitted) {
    __atomic_store_n(&publish, (uint32_t)cause | (maybe_submitted ? 0x100u : 0u), __ATOMIC_RELEASE);
}

void zenoh_publish_forget(void) { zenoh_publish_note(ZENOH_PUBLISH_UNKNOWN, false); }

ZenohPublishCause zenoh_publish_cause(void) {
    return (ZenohPublishCause)(__atomic_load_n(&publish, __ATOMIC_ACQUIRE) & 0xFFu);
}

bool zenoh_publish_maybe_submitted(void) {
    return (__atomic_load_n(&publish, __ATOMIC_ACQUIRE) & 0x100u) != 0u;
}
