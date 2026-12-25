// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Unsubscribing one key must not cost another subscription a frame.
//
// Each round holds one subscription, adds a second one that matches the same
// key, removes the second, and publishes at once. The first one must receive
// that frame. unsubscribe-in-flight.py delays what the backend sends, so the
// router still counts the second subscription when it routes the frame.
//
// Every round uses a new key, and there are more rounds than the backend holds
// prefixes, so this also covers the reuse of that table.
//
// Usage: unsubscribe-in-flight PUBLISHER-ROUTER

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "axoloty_zenoh.h"
#include "axoloty_zenoh_test_publisher.h"

#define ROUNDS 20

static double seconds(void) {
    struct timespec now;
    clock_gettime(CLOCK_MONOTONIC, &now);
    return (double)now.tv_sec + (double)now.tv_nsec / 1e9;
}

static axoloty_zenoh_subscription_t *subscribe(axoloty_zenoh_session_t *session, const char *key) {
    axoloty_zenoh_subscription_t *subscription = NULL;
    axoloty_zenoh_result_t result =
        axoloty_zenoh_subscribe(session, (const uint8_t *)key, (uint32_t)strlen(key), &subscription);
    if (result != AXOLOTY_ZENOH_OK) {
        fprintf(stderr, "subscribe to %s returned %d\n", key, (int)result);
        exit(1);
    }
    return subscription;
}

// Polls until the frame with this payload arrives. With `repeat`, it publishes
// the frame again every 20 ms, for a subscription the router may not know yet.
static int receives(axoloty_zenoh_session_t *session, axoloty_zenoh_subscription_t *subscription, void *publisher,
                    const char *key, uint8_t marker, int repeat) {
    static uint8_t received_key[AXOLOTY_ZENOH_MAX_KEY_BYTES], payload[AXOLOTY_ZENOH_MAX_PAYLOAD_BYTES];
    double deadline = seconds() + 5.0, next = 0.0;
    int published = 0;
    while (seconds() < deadline) {
        if (!published || (repeat && seconds() >= next)) {
            if (axoloty_zenoh_test_publisher_put(publisher, (const uint8_t *)key, strlen(key), &marker, 1) != 0) return 0;
            published = 1;
            next = seconds() + 0.02;
        }
        uint32_t key_length = 0, payload_length = 0;
        axoloty_zenoh_result_t result = axoloty_zenoh_poll(session, subscription, received_key, sizeof received_key,
                                                           &key_length, payload, sizeof payload, &payload_length);
        if (result == AXOLOTY_ZENOH_OK && payload_length == 1 && payload[0] == marker) return 1;
        nanosleep(&(struct timespec){.tv_nsec = 1000000}, NULL);
    }
    return 0;
}

int main(int count, char **arguments) {
    if (count != 2) return 64;
    axoloty_zenoh_config_t config;
    memset(&config, 0, sizeof config);
    config.mode = AXOLOTY_ZENOH_MODE_PEER;
    axoloty_zenoh_session_t *session = NULL;
    if (axoloty_zenoh_open(&config, &session) != AXOLOTY_ZENOH_OK) return 1;
    // Core's suite checks a key with a zero byte only for a publication.
    axoloty_zenoh_subscription_t *refused = NULL;
    if (axoloty_zenoh_subscribe(session, (const uint8_t *)"a\0b", 3, &refused) != AXOLOTY_ZENOH_INVALID_ARGUMENT) {
        fprintf(stderr, "a subscription to a key with a zero byte was not refused\n");
        return 1;
    }
    setenv("AXOLOTY_ZENOH_CONTRACT_ROUTER", arguments[1], 1);
    void *publisher = axoloty_zenoh_test_publisher_open();
    if (!publisher) return 1;

    int lost = 0;
    for (int round = 0; round < ROUNDS && lost == 0; ++round) {
        char exact[64], wildcard[64];
        snprintf(exact, sizeof exact, "contract/in-flight/%d/a", round);
        snprintf(wildcard, sizeof wildcard, "contract/in-flight/%d/*", round);
        // Alternate which one stays: both kinds of key have a declared prefix.
        axoloty_zenoh_subscription_t *staying = subscribe(session, round % 2 ? exact : wildcard);
        axoloty_zenoh_subscription_t *leaving = subscribe(session, round % 2 ? wildcard : exact);
        uint8_t marker = (uint8_t)(2 * round);
        if (!receives(session, leaving, publisher, exact, marker, 1)) {
            fprintf(stderr, "round %d: no frame arrived before the unsubscribe\n", round);
            return 1;
        }
        if (axoloty_zenoh_unsubscribe(session, leaving) != AXOLOTY_ZENOH_OK) return 1;
        if (!receives(session, staying, publisher, exact, (uint8_t)(marker + 1), 0)) {
            fprintf(stderr, "round %d: the frame published after the unsubscribe was lost\n", round);
            ++lost;
        }
        if (axoloty_zenoh_unsubscribe(session, staying) != AXOLOTY_ZENOH_OK) return 1;
    }
    axoloty_zenoh_test_publisher_close(publisher);
    if (axoloty_zenoh_close(session) != AXOLOTY_ZENOH_OK) return 1;
    return lost ? 1 : 0;
}
