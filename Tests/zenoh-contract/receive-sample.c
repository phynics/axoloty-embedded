// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// No router or background tasks. Use the pinned library's real sample views,
// string conversion and allocator, and the production callback and poll path.
#include <assert.h>
#include <stdio.h>
#include "zenoh_pico_facade.c"

static int fail_allocation;
static unsigned allocations;
void *__real_z_malloc(size_t size);
void *__wrap_z_malloc(size_t size) {
    ++allocations;
    return fail_allocation ? NULL : __real_z_malloc(size);
}

static axoloty_zenoh_session_t *session;
static axoloty_zenoh_subscription_t *handle;
static struct axoloty_zenoh_subscription *record;
static const uint8_t data[AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES + 1] = {0, 1, 0xff, 3};
static const char topic[] = "test/receive";

static void deliver(const char *key, size_t length, bool checksum, bool fail) {
    z_view_keyexpr_t view;
    assert(z_view_keyexpr_from_str(&view, key) == 0);
    z_owned_bytes_t payload, attachment;
    z_bytes_empty(&payload);
    z_bytes_empty(&attachment);
    if (length) assert(z_bytes_from_static_buf(&payload, data, length) == 0);
    if (checksum) {
        uint8_t bytes[ZENOH_CHECKSUM_BYTES];
        zenoh_checksum_write(bytes, (const uint8_t *)key, strlen(key), data, length);
        assert(z_bytes_copy_from_buf(&attachment, bytes, sizeof(bytes)) == 0);
    }
    // Borrow the values only until the callback returns.
    z_loaned_sample_t sample = {
        .keyexpr = *z_loan(view), .payload = *z_loan(payload), .attachment = *z_loan(attachment),
        .encoding = *z_encoding_application_cbor(),
    };
    allocations = 0;
    fail_allocation = fail;
    uint32_t claims = record->claims;
    receive_sample(&sample, handle);
    fail_allocation = 0;
    assert(record->claims == claims);
    z_drop(z_move(payload));
    z_drop(z_move(attachment));
}

static void expect(axoloty_zenoh_result_t result, size_t length) {
    uint8_t key[sizeof(topic)], payload[sizeof(data)];
    uint32_t key_length = 0, payload_length = 0;
    assert(axoloty_zenoh_poll(session, handle, key, sizeof(key), &key_length,
                              payload, sizeof(payload), &payload_length) == result);
    if (result == AXOLOTY_ZENOH_OK) {
        assert(key_length == strlen(topic) && !memcmp(key, topic, key_length));
        assert(payload_length == length && !memcmp(payload, data, length));
    }
}

int main(void) {
    session = zenoh_pico_session_reserve();
    assert(session && zenoh_pico_subscription_reserve(session, &handle, &record) == AXOLOTY_ZENOH_OK);
    for (int checksum = 0; checksum <= 1; ++checksum) {
        deliver(topic, 4, checksum, true);
        assert(allocations == 1 && zenoh_pico_queue_depth(record->queue) == 0);
        assert(carrier_diagnostics_get().conversion_failures == (unsigned)checksum + 1);
        expect(AXOLOTY_ZENOH_QUEUE_EMPTY, 0);
        deliver(topic, sizeof(data) - 1, checksum, false);
        expect(AXOLOTY_ZENOH_OK, sizeof(data) - 1);
        deliver(topic, 0, checksum, true);
        assert(!allocations);
        expect(AXOLOTY_ZENOH_OK, 0);
        expect(AXOLOTY_ZENOH_QUEUE_EMPTY, 0);
    }
    assert(!zenoh_pico_queue_dropped(record->queue) && !zenoh_pico_queue_oversized(record->queue));
    char large_key[AXOLOTY_CARRIER_MAX_TOPIC_BYTES + 2];
    memset(large_key, 'k', sizeof(large_key) - 1);
    large_key[sizeof(large_key) - 1] = 0;
    deliver(large_key, 4, false, true);
    assert(!allocations);
    deliver(topic, sizeof(data), false, true);
    assert(!allocations);
    expect(AXOLOTY_ZENOH_FRAME_TOO_LARGE, 0);
    expect(AXOLOTY_ZENOH_FRAME_TOO_LARGE, 0);
    expect(AXOLOTY_ZENOH_QUEUE_EMPTY, 0);
    zenoh_pico_subscription_release(record);
    CarrierDiagnostics counts = carrier_diagnostics_get();
    assert(counts.conversion_failures == 2 && counts.frames_oversized == 2 && !counts.frames_dropped);
    zenoh_pico_session_release(session);
    puts("pinned receive conversion, loss reports, empty samples and bounds passed");
    return 0;
}
