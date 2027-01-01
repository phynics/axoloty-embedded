// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Compiled into the zenoh_pico component only with AXOLOTY_SENSOR_PROBES. The
// build redirects the one `_z_executor_spin` call of background_executor.c to
// this wrapper, so no source of that component changes.
#include "sensor_probes.h"
#include "zenoh-pico/runtime/executor.h"

_z_executor_status_t axoloty_probe_spin(_z_executor_t *executor) {
    // Only the executor task spins. It registers here because its entry
    // function belongs to the unchanged component.
    sensor_probe_worker();
    sensor_probe_spin();
    return _z_executor_spin(executor);
}
