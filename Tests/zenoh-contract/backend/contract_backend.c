// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The adaptation between Core's contract suite and the firmware's zenoh-pico
// backend. Everything else the suite calls is the production source.
//
// The suite opens peer sessions with no endpoint. Firmware ships client mode
// through a router, and zenoh-pico cannot open such a peer in any
// configuration, so this opens a client session to the runner's local router
// instead. An open that names an endpoint reaches the backend unchanged.

#include <stdlib.h>
#include <string.h>

#include "axoloty_zenoh.h"
#include "zenoh_carrier_bounds.h"

_Static_assert(ZENOH_PICO_QUEUE_CAPACITY == 4,
               "update AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY in Tests/zenoh-contract");

// The runner compiles the backend's axoloty_zenoh_open under this name.
axoloty_zenoh_result_t axoloty_zenoh_backend_open(const axoloty_zenoh_config_t *config,
                                                  axoloty_zenoh_session_t **out_session);

axoloty_zenoh_result_t axoloty_zenoh_open(const axoloty_zenoh_config_t *config,
                                          axoloty_zenoh_session_t **out_session) {
    const char *router = getenv("AXOLOTY_ZENOH_CONTRACT_ROUTER");
    if (!router || !config || config->mode != AXOLOTY_ZENOH_MODE_PEER || config->connect_endpoint_length != 0u) {
        return axoloty_zenoh_backend_open(config, out_session);
    }
    axoloty_zenoh_config_t client = *config;
    client.mode = AXOLOTY_ZENOH_MODE_CLIENT;
    client.connect_endpoint = (const uint8_t *)router;
    client.connect_endpoint_length = (uint32_t)strlen(router);
    client.multicast_scouting_enabled = false;
    return axoloty_zenoh_backend_open(&client, out_session);
}

// A facade function the backend does not have yet. Without it the suite does
// not link, so no test could run. The tests that need it fail, and are listed
// in known-failures.json. A real definition in the backend replaces this one.
__attribute__((weak)) axoloty_zenoh_result_t axoloty_zenoh_unsupported_encoding_count(
    const axoloty_zenoh_session_t *session, const axoloty_zenoh_subscription_t *subscription, uint32_t *out_count) {
    (void)session;
    (void)subscription;
    (void)out_count;
    return AXOLOTY_ZENOH_INVALID_ARGUMENT;
}
