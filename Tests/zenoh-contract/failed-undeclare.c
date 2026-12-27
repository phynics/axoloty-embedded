// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Exercise the production facade with a consumed subscriber and an error
// result, as when zenoh-pico cannot send the undeclare to the router.
#include <assert.h>
#include <stdio.h>

#include "zenoh-pico.h"
#include "zenoh_pico_queue.h"

static int calls;
static int fail_next;

z_result_t __real_z_undeclare_subscriber(z_moved_subscriber_t *subscriber);

z_result_t __wrap_z_undeclare_subscriber(z_moved_subscriber_t *subscriber) {
    ++calls;
    z_result_t result = __real_z_undeclare_subscriber(subscriber);
    assert(result == 0);
    if (!fail_next) return result;
    fail_next = 0;
    return -1;
}

static axoloty_zenoh_subscription_t *subscribe(axoloty_zenoh_session_t *session) {
    axoloty_zenoh_subscription_t *handle = NULL;
    assert(axoloty_zenoh_subscribe(session, (const uint8_t *)"test/*", 6, &handle) == AXOLOTY_ZENOH_OK);
    return handle;
}

int main(void) {
    axoloty_zenoh_config_t config = {.mode = AXOLOTY_ZENOH_MODE_PEER};
    axoloty_zenoh_session_t *session = NULL;
    assert(axoloty_zenoh_open(&config, &session) == AXOLOTY_ZENOH_OK);
    axoloty_zenoh_subscription_t *handle = subscribe(session);
    struct axoloty_zenoh_subscription *record = NULL;
    assert(zenoh_pico_subscription_resolve(session, handle, &record) == AXOLOTY_ZENOH_OK);
    ZenohPicoQueue *context = record->queue;
    fail_next = 1;
    assert(axoloty_zenoh_unsubscribe(session, handle) == AXOLOTY_ZENOH_TRANSPORT_ERROR);
    assert(record->queue == context && !zenoh_pico_callback_claim(record, context->generation));
    assert(axoloty_zenoh_unsubscribe(session, handle) == AXOLOTY_ZENOH_INVALID_ARGUMENT);
    uint32_t depth = 0;
    assert(axoloty_zenoh_queue_depth(session, handle, &depth) == AXOLOTY_ZENOH_INVALID_ARGUMENT);
    axoloty_zenoh_subscription_t *other = subscribe(session);
    assert(record->queue == context && !record->active);
    assert(axoloty_zenoh_queue_depth(session, other, &depth) == AXOLOTY_ZENOH_OK);
    assert(axoloty_zenoh_close(session) == AXOLOTY_ZENOH_OK);
    assert(calls == 2 && record->queue == NULL);

    // A failure during close must still release the session and every slot.
    assert(axoloty_zenoh_open(&config, &session) == AXOLOTY_ZENOH_OK);
    for (int i = 0; i < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++i) (void)subscribe(session);
    fail_next = 1;
    assert(axoloty_zenoh_close(session) == AXOLOTY_ZENOH_TRANSPORT_ERROR);
    assert(calls == 2 + AXOLOTY_ZENOH_MAX_SUBSCRIBERS);
    assert(session->state == AXOLOTY_ZENOH_SESSION_CLOSED);
    for (int i = 0; i < AXOLOTY_ZENOH_MAX_SUBSCRIBERS; ++i) assert(!session->subscribers[i].queue);
    puts("failed undeclare and session cleanup passed");
    return 0;
}
