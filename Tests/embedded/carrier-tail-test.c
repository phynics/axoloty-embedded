// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

// The optional tail of the carrier table (#239), against a production table.
// A caller reaches each new function through its accessor, so these vectors
// shorten the table and remove one function at a time. A short table and a
// missing function must both read as "not provided", and never as a call
// through memory that the table does not have.

#include <stddef.h>
#include <string.h>

#include "axoloty_carrier_v1.h"

int host_carrier_tail_tests(const axoloty_carrier_v1 *production, int expects_tail);

static int32_t any_state(void *context, axoloty_link_state_v1 *state) {
    (void)context;
    (void)state;
    return AXOLOTY_ABI_STATUS_OK;
}

static int32_t any_wait(void *context, uint32_t observed, uint32_t deadline, uint32_t *generation) {
    (void)context;
    (void)observed;
    (void)deadline;
    (void)generation;
    return AXOLOTY_ABI_STATUS_NO_EVENT;
}

static int32_t any_metric(void *context, uint32_t metric, uint32_t *value) {
    (void)context;
    (void)metric;
    (void)value;
    return AXOLOTY_ABI_STATUS_FAILED;
}

static int32_t any_publish(void *context, const uint8_t *topic, uint32_t topic_length, const uint8_t *payload,
                           uint32_t payload_length, axoloty_publish_result_v1 *result) {
    (void)context;
    (void)topic;
    (void)topic_length;
    (void)payload;
    (void)payload_length;
    (void)result;
    return AXOLOTY_ABI_STATUS_FAILED;
}

// How many of the four accessors answer, as a bit for each in field order.
static unsigned provided(const axoloty_carrier_v1 *table) {
    return (axoloty_carrier_link_state_v1(table) ? 1u : 0u) |
           (axoloty_carrier_wait_for_next_reconnect_v1(table) ? 2u : 0u) |
           (axoloty_carrier_read_metric_v1(table) ? 4u : 0u) |
           (axoloty_carrier_publisher_v2(table) ? 8u : 0u);
}

// Returns 1 when every vector holds, and 0 at the first that does not.
int host_carrier_tail_tests(const axoloty_carrier_v1 *production, int expects_tail) {
    if (!production) return 0;
    // The production table is whole, and says which functions its carrier has.
    if (production->struct_size != sizeof(axoloty_carrier_v1)) return 0;
    if (provided(production) != (expects_tail ? 15u : 0u)) return 0;
    if (provided(NULL) != 0u) return 0;

    const axoloty_publisher_v2 publisher = {
        .abi_version = AXOLOTY_PUBLISHER_ABI_V2,
        .struct_size = (uint32_t)sizeof(axoloty_publisher_v2),
        .publish = any_publish,
    };
    axoloty_carrier_v1 whole = *production;
    whole.capabilities |= AXOLOTY_CARRIER_CAP_PUBLISH;
    whole.link_state = any_state;
    whole.wait_for_next_reconnect = any_wait;
    whole.read_metric = any_metric;
    whole.reporting_publisher = &publisher;
    if (provided(&whole) != 15u) return 0;

    // A table that ends before a field provides neither it nor a later one.
    // One byte short of a field is as short as a table that ends before it.
    static const struct {
        size_t end;
        unsigned provided;
    } lengths[] = {
        { offsetof(axoloty_carrier_v1, link_state), 0u },
        { offsetof(axoloty_carrier_v1, wait_for_next_reconnect) - 1u, 0u },
        { offsetof(axoloty_carrier_v1, wait_for_next_reconnect), 1u },
        { offsetof(axoloty_carrier_v1, read_metric), 3u },
        { offsetof(axoloty_carrier_v1, reporting_publisher), 7u },
        { sizeof(axoloty_carrier_v1) - 1u, 7u },
        { sizeof(axoloty_carrier_v1), 15u },
    };
    for (size_t i = 0; i < sizeof(lengths) / sizeof(lengths[0]); ++i) {
        axoloty_carrier_v1 table = whole;
        table.struct_size = (uint32_t)lengths[i].end;
        if (provided(&table) != lengths[i].provided) return 0;
    }

    // The v1 table ended at the old publisher. It still validates, keeps that
    // publisher, and provides nothing of the tail.
    axoloty_carrier_v1 legacy = whole;
    legacy.struct_size = (uint32_t)offsetof(axoloty_carrier_v1, link_state);
    if (provided(&legacy) != 0u) return 0;
    if (!axoloty_carrier_v1_validate_requirements(&legacy, production->capabilities, 0)) return 0;
    if (axoloty_carrier_publisher_v1(&legacy) != legacy.publisher) return 0;

    // One missing function removes itself alone.
    axoloty_carrier_v1 table = whole;
    table.link_state = NULL;
    if (provided(&table) != 14u) return 0;
    table = whole;
    table.wait_for_next_reconnect = NULL;
    if (provided(&table) != 13u) return 0;
    table = whole;
    table.read_metric = NULL;
    if (provided(&table) != 11u) return 0;
    table = whole;
    table.reporting_publisher = NULL;
    if (provided(&table) != 7u) return 0;

    // Another table version has no tail that this header can name.
    table = whole;
    table.abi_version = AXOLOTY_CARRIER_ABI_V1 + 1u;
    if (provided(&table) != 0u) return 0;

    // The sized publisher needs the publish capability, its own version, a
    // size that reaches its function, and the function.
    table = whole;
    table.capabilities &= ~AXOLOTY_CARRIER_CAP_PUBLISH;
    if (provided(&table) != 7u) return 0;
    axoloty_publisher_v2 changed = publisher;
    table = whole;
    table.reporting_publisher = &changed;
    changed.abi_version = AXOLOTY_PUBLISHER_ABI_V2 + 1u;
    if (provided(&table) != 7u) return 0;
    changed = publisher;
    changed.struct_size = (uint32_t)offsetof(axoloty_publisher_v2, publish);
    if (provided(&table) != 7u) return 0;
    changed = publisher;
    changed.publish = NULL;
    if (provided(&table) != 7u) return 0;
    // A longer publisher of the same version is a later, compatible one.
    changed = publisher;
    changed.struct_size += 8u;
    if (provided(&table) != 15u) return 0;
    return 1;
}
