// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#include "axoloty_zenoh_test_publisher.h"

#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <zenoh.h>

typedef struct {
    z_owned_session_t session;
    // The first attachment that observe received. The callback writes it once,
    // and then publishes its length.
    atomic_bool observed;
    atomic_size_t attachment_length;
    uint8_t attachment[64];
} TestPublisher;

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
    TestPublisher *publisher = calloc(1, sizeof *publisher);
    if (!publisher) {
        z_drop(z_move(config));
        return NULL;
    }
    if (z_open(&publisher->session, z_move(config), NULL) != Z_OK) {
        free(publisher);
        return NULL;
    }
    return publisher;
}

// `label` is borrowed; NULL leaves the Zenoh default. `attachment` is consumed;
// NULL sends none.
static int32_t put(TestPublisher *publisher, const uint8_t *key, size_t key_length, const uint8_t *payload,
                   size_t payload_length, const z_loaned_encoding_t *label, z_moved_bytes_t *attachment) {
    z_view_keyexpr_t key_expression;
    if (!publisher || z_view_keyexpr_from_substr(&key_expression, (const char *)key, key_length) != Z_OK) return -1;
    z_owned_bytes_t bytes;
    if (z_bytes_copy_from_buf(&bytes, payload, payload_length) != Z_OK) return -1;
    z_put_options_t options;
    z_put_options_default(&options);
    z_owned_encoding_t encoding;
    if (label) {
        z_encoding_clone(&encoding, label);
        options.encoding = z_move(encoding);
    }
    options.attachment = attachment;
    return z_put(z_loan(publisher->session), z_loan(key_expression), z_move(bytes), &options);
}

int32_t axoloty_zenoh_test_publisher_put(void *publisher, const uint8_t *key, size_t key_length,
                                         const uint8_t *payload, size_t payload_length) {
    return put(publisher, key, key_length, payload, payload_length, z_encoding_application_cbor(), NULL);
}

int32_t axoloty_zenoh_test_publisher_put_json(void *publisher, const uint8_t *key, size_t key_length,
                                              const uint8_t *payload, size_t payload_length) {
    return put(publisher, key, key_length, payload, payload_length, z_encoding_application_json(), NULL);
}

int32_t axoloty_zenoh_test_publisher_put_unlabeled(void *publisher, const uint8_t *key, size_t key_length,
                                                   const uint8_t *payload, size_t payload_length) {
    return put(publisher, key, key_length, payload, payload_length, NULL, NULL);
}

int32_t axoloty_zenoh_test_publisher_put_with_attachment(void *publisher, const uint8_t *key, size_t key_length,
                                                         const uint8_t *payload, size_t payload_length,
                                                         const uint8_t *attachment, size_t attachment_length) {
    z_owned_bytes_t bytes;
    if (z_bytes_copy_from_buf(&bytes, attachment, attachment_length) != Z_OK) return -1;
    return put(publisher, key, key_length, payload, payload_length, z_encoding_application_cbor(), z_move(bytes));
}

static void keep_attachment(z_loaned_sample_t *sample, void *context) {
    TestPublisher *publisher = context;
    const z_loaned_bytes_t *attachment = z_sample_attachment(sample);
    if (!attachment || atomic_exchange(&publisher->observed, true)) return;
    z_bytes_reader_t reader = z_bytes_get_reader(attachment);
    size_t length = z_bytes_reader_read(&reader, publisher->attachment, sizeof publisher->attachment);
    atomic_store(&publisher->attachment_length, length);
}

int32_t axoloty_zenoh_test_publisher_observe(void *context, const uint8_t *key, size_t key_length) {
    TestPublisher *publisher = context;
    z_view_keyexpr_t key_expression;
    if (!publisher || z_view_keyexpr_from_substr(&key_expression, (const char *)key, key_length) != Z_OK) return -1;
    z_owned_closure_sample_t closure;
    z_closure(&closure, keep_attachment, NULL, publisher);
    return z_declare_background_subscriber(z_loan(publisher->session), z_loan(key_expression), z_move(closure), NULL);
}

size_t axoloty_zenoh_test_publisher_observed_attachment(void *context, uint8_t *output, size_t capacity) {
    TestPublisher *publisher = context;
    if (!publisher) return 0;
    size_t length = atomic_load(&publisher->attachment_length);
    if (length > capacity) length = capacity;
    memcpy(output, publisher->attachment, length);
    return length;
}

void axoloty_zenoh_test_publisher_close(void *context) {
    TestPublisher *publisher = context;
    if (!publisher) return;
    z_drop(z_move(publisher->session));
    free(publisher);
}
