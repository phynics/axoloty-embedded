// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#ifndef AXOLOTY_ZENOH_CARRIER_BOUNDS_H
#define AXOLOTY_ZENOH_CARRIER_BOUNDS_H

// The composed key and payload bounds of this carrier, and its receive queue
// length.
//
// The composition writes `axoloty_carrier_bounds.h` from the selected
// application's declared capacities. The carrier sizes its receive storage to
// those. `zenoh_pico_queue.h` proves they fit the Core-owned facade bounds,
// which are not changed here.

#include "axoloty_carrier_bounds.h"

#if !defined(AXOLOTY_CARRIER_MAX_TOPIC_BYTES) || !defined(AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES) || \
    AXOLOTY_CARRIER_MAX_TOPIC_BYTES < 1 || AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES < 1
#error "axoloty_carrier_bounds.h must define positive AXOLOTY_CARRIER_MAX_TOPIC_BYTES and AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES"
#endif

/// The fixed number of inbound frames held per subscription.
///
/// Firmware owns this value. The facade's `AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY`
/// is Core's length for hosts, and at that length one queue does not fit in
/// device memory. The contract lets each implementation choose, with a minimum
/// of four frames. Must be a power of two, because positions wrap around.
#define ZENOH_PICO_QUEUE_CAPACITY 4

#if ZENOH_PICO_QUEUE_CAPACITY < 4 || (ZENOH_PICO_QUEUE_CAPACITY & (ZENOH_PICO_QUEUE_CAPACITY - 1)) != 0
#error "ZENOH_PICO_QUEUE_CAPACITY must be a power of two of at least four frames"
#endif

#endif
