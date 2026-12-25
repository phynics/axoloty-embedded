// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The configurations that the zenoh-pico backend refuses.
//
// The facade contract gives a backend that supports one endpoint, no listener
// and no router mode exactly one answer for them: INVALID_ARGUMENT. Accepting
// such a configuration and ignoring a part of it would open another session than
// the caller asked for.
//
// Usage: refused-configurations ROUTER

#include <stdio.h>
#include <string.h>

#include "axoloty_zenoh.h"

static int opens_with(const axoloty_zenoh_config_t *config, axoloty_zenoh_result_t expected, const char *what) {
    axoloty_zenoh_session_t *session = NULL;
    axoloty_zenoh_result_t result = axoloty_zenoh_open(config, &session);
    int as_expected = result == expected && (session != NULL) == (expected == AXOLOTY_ZENOH_OK);
    if (!as_expected) fprintf(stderr, "%s: open returned %d, expected %d\n", what, (int)result, (int)expected);
    if (session && axoloty_zenoh_close(session) != AXOLOTY_ZENOH_OK) return 0;
    return as_expected;
}

int main(int count, char **arguments) {
    if (count != 2) return 64;
    const axoloty_zenoh_endpoint_t endpoint = {(const uint8_t *)arguments[1], (uint32_t)strlen(arguments[1])};
    axoloty_zenoh_config_t client;
    memset(&client, 0, sizeof client);
    client.mode = AXOLOTY_ZENOH_MODE_CLIENT;
    client.connect_endpoint = endpoint.bytes;
    client.connect_endpoint_length = endpoint.length;

    int passed = opens_with(&client, AXOLOTY_ZENOH_OK, "one endpoint");

    axoloty_zenoh_config_t config = client;
    config.gossip_scouting_enabled = true;
    passed &= opens_with(&config, AXOLOTY_ZENOH_OK, "gossip, which this profile ignores");

    config = client;
    config.further_connect_endpoints = &endpoint;
    config.further_connect_endpoint_count = 1;
    passed &= opens_with(&config, AXOLOTY_ZENOH_INVALID_ARGUMENT, "a second endpoint");

    config = client;
    config.listen_endpoints = &endpoint;
    config.listen_endpoint_count = 1;
    passed &= opens_with(&config, AXOLOTY_ZENOH_INVALID_ARGUMENT, "a client that listens");
    config.mode = AXOLOTY_ZENOH_MODE_PEER;
    passed &= opens_with(&config, AXOLOTY_ZENOH_INVALID_ARGUMENT, "a peer that listens");
    config.mode = AXOLOTY_ZENOH_MODE_ROUTER;
    passed &= opens_with(&config, AXOLOTY_ZENOH_INVALID_ARGUMENT, "router mode");

    // A refused open keeps no session slot.
    passed &= opens_with(&client, AXOLOTY_ZENOH_OK, "one endpoint after the refusals");
    if (passed) puts("refused configurations: router mode, a second endpoint, listen endpoints");
    return passed ? 0 : 1;
}
