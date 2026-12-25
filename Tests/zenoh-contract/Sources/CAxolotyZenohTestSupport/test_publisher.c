// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include "axoloty_zenoh_test_publisher.h"

#include <stdio.h>
#include <stdlib.h>

#include <zenoh.h>

void *axoloty_zenoh_test_publisher_open(void) {
    const char *router = getenv("AXOLOTY_ZENOH_CONTRACT_ROUTER");
    char endpoints[128];
    if (!router || snprintf(endpoints, sizeof endpoints, "[\"%s\"]", router) >= (int)sizeof endpoints) return NULL;

    z_owned_config_t config;
    if (z_config_default(&config) != Z_OK) return NULL;
    if (zc_config_insert_json5(z_loan_mut(config), Z_CONFIG_MODE_KEY, "\"client\"") != Z_OK ||
        zc_config_insert_json5(z_loan_mut(config), Z_CONFIG_CONNECT_KEY, endpoints) != Z_OK ||
        zc_config_insert_json5(z_loan_mut(config), Z_CONFIG_MULTICAST_SCOUTING_KEY, "false") != Z_OK) {
        z_drop(z_move(config));
        return NULL;
    }
    z_owned_session_t *session = malloc(sizeof *session);
    if (!session) {
        z_drop(z_move(config));
        return NULL;
    }
    if (z_open(session, z_move(config), NULL) != Z_OK) {
        free(session);
        return NULL;
    }
    return session;
}

// `label` is borrowed; NULL leaves the Zenoh default.
static int32_t put(void *publisher, const uint8_t *key, size_t key_length, const uint8_t *payload,
                   size_t payload_length, const z_loaned_encoding_t *label) {
    z_owned_session_t *session = publisher;
    z_view_keyexpr_t key_expression;
    if (!session || z_view_keyexpr_from_substr(&key_expression, (const char *)key, key_length) != Z_OK) return -1;
    z_owned_bytes_t bytes;
    if (z_bytes_copy_from_buf(&bytes, payload, payload_length) != Z_OK) return -1;
    z_put_options_t options;
    z_put_options_default(&options);
    z_owned_encoding_t encoding;
    if (label) {
        z_encoding_clone(&encoding, label);
        options.encoding = z_move(encoding);
    }
    return z_put(z_loan(*session), z_loan(key_expression), z_move(bytes), &options);
}

int32_t axoloty_zenoh_test_publisher_put(void *publisher, const uint8_t *key, size_t key_length,
                                         const uint8_t *payload, size_t payload_length) {
    return put(publisher, key, key_length, payload, payload_length, z_encoding_application_cbor());
}

int32_t axoloty_zenoh_test_publisher_put_json(void *publisher, const uint8_t *key, size_t key_length,
                                              const uint8_t *payload, size_t payload_length) {
    return put(publisher, key, key_length, payload, payload_length, z_encoding_application_json());
}

int32_t axoloty_zenoh_test_publisher_put_unlabeled(void *publisher, const uint8_t *key, size_t key_length,
                                                   const uint8_t *payload, size_t payload_length) {
    return put(publisher, key, key_length, payload, payload_length, NULL);
}

void axoloty_zenoh_test_publisher_close(void *publisher) {
    z_owned_session_t *session = publisher;
    if (!session) return;
    z_drop(z_move(*session));
    free(session);
}
