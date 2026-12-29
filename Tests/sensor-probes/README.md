# Sensor-node engineering probes

For [#186](https://github.com/phynics/axoloty-embedded/issues/186) and
[#204](https://github.com/phynics/axoloty-embedded/issues/204), based on
Embedded `f3354af` and ESP-IDF 5.4 on a single-core ESP32-C6. The probes
are isolated here. Normal profile builds never read them.

## Run

Start at the repository root in a disposable checkout with the usual
profile build environment. The host check uses the locked Core preparation
report (`AXOLOTY_PREPARATION_REPORT` or the default from
[prepare-core.sh](../../Tools/prepare-core.sh)). It applies the patch to
a temporary copy and exercises both carriers without a device.

```bash
heavy Tests/sensor-probes/check.sh
git apply Tests/sensor-probes/firmware.patch
export AXOLOTY_SENSOR_PROBES=1
for carrier in zenoh mqtt; do
    EMBEDDED_PROOF_ROOT="$(mktemp -d)" heavy "Profiles/esp32c6-sensor-node-$carrier/build.sh"
done
```

Pass the flag inside the build container. Use fresh proof and build
directories, unset `EMBEDDED_BUILD_DIR` and `EMBEDDED_EVIDENCE_DIR`, and
retain the output. The patched checkout requires the flag. It adds
[sdkconfig.probes](sdkconfig.probes) after the profile defaults and keeps
the normal storage and size gates. It skips release-manifest generation.
Discard this checkout after use. Keep the unpatched control separate.
Record both SHAs, patch and image digests, Core and carrier pins, profile,
toolchain, configuration, board, workload and clock alignment.

## Read the serial stream

Keep every original metrics line and every `sensor-node-probe` JSON line.
Join by boot, zero-based `sessions` and `readings`. A `sample` precedes the
usual metrics line. An `end` includes the final snapshot, even on a failed
connection. Times are boot-relative microseconds. Sizes are bytes.

- `queuePeak` is the highest occupancy at a successful admission in this
  session. `windowQueuePeak` covers new admissions since the previous
  `queueAtUs`, or session start. Zero means no admissions. The Zenoh
  probe excludes preemption across the successful reservation and a fresh
  read of the consumer position. All reserved slots count, including
  unpublished copies. MQTT observes the successful send under the kernel
  queue lock, before the copy. Failed sends never raise the peak.
- `framesAdmitted`, `framesDropped` (full), `framesOversized` and Zenoh
  `conversionFailures` are boot totals at `queueAtUs`. The final read is
  after cleanup. A missing, saturated or decreasing counter leaves loss
  unknown. Admitted frames may still be abandoned during disconnect.
- `polls`, `firstPollUs`, `lastPollUs`, `maxGapUs` and `maxGapEndUs`
  cover consecutive entries in one serving session, including blocking
  and logging. `windowGapUs` and `windowGapEndUs` cover gaps *ending*
  since the prior sample. Fewer than two entries give no session gap.
  Compare complete healthy and recovered windows against 1 s. Align fault
  boundaries externally and keep mixed or uncertain windows separate.
  No progress can be inferred during a missing tail.
- `beginUs` precedes network preparation. `servingUs` is zero if advertising
  failed. `exitUs` precedes teardown, `lastPollToExitUs` includes a blocked
  final call, and `endUs` follows cleanup. Compute reconnect time from
  exit to the next serving timestamp separately, within one boot.
- `atUs` timestamps the task snapshot. Regular samples reuse the platform
  heap and main stack measurements. End samples take them before teardown.
  `minimumFreeHeap` is the boot low. `largestBlock` is instantaneous.
  `stackRemaining` and `workerStackRemaining` are task stack low-water
  margins through the snapshot. A null `workerId` means no live worker
  was observed. The last sample can miss stack use during teardown.
- `delayReturns` counts completed idle delays. `mainReady` and
  `workerReady` count FreeRTOS ready-list insertions after registration
  in this session, including possible priority changes. They cannot prove
  physical CPU wakeups. Zenoh `executorSpins` counts calls to
  `_z_executor_spin`. Difference `mainRunUs` and `workerRunUs` within
  the same task lifetime for scheduler-attributed runtime through the last
  switch out. This can include interrupts. The worker is the Zenoh
  executor or the task dispatching MQTT connection events.

Compare identical idle, steady, burst and recovery runs against the
control. Report size, heap, stack and timing deltas. `reportUs` covers
probe time up to that field, including serial output and, on regular
samples, the task snapshot. It excludes the line suffix, kernel hooks,
poll timestamps and the separate pre-teardown snapshot. Keep diagnostics
out of release and qualification evidence.
