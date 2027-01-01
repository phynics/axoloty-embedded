# Sensor-node engineering probes

The probes measure the sensor-node firmware for
[#186](https://github.com/phynics/axoloty-embedded/issues/186) and the
[recovery trial](../../docs/sensor-trial.md) of
[#204](https://github.com/phynics/axoloty-embedded/issues/204) on a
single-core ESP32-C6 with ESP-IDF 5.4. The build option
`AXOLOTY_SENSOR_PROBES` compiles them in. The option is off by default, and
no checkout is patched.

## Build the probe image

Start at the repository root with the usual profile build environment.
Inside the build container, pass the option with `-e AXOLOTY_SENSOR_PROBES=1`.

```bash
heavy Tests/sensor-probes/check.sh
for carrier in zenoh mqtt; do
    AXOLOTY_SENSOR_PROBES=1 heavy "Profiles/esp32c6-sensor-node-$carrier/build.sh"
done
```

[check.sh](check.sh) needs no device. It reads the locked Core preparation
report (`AXOLOTY_PREPARATION_REPORT`, or the default of
[prepare-core.sh](../../Tools/prepare-core.sh)) and does four things.

- [check-guards.py](check-guards.py) fails if a firmware source names a
  probe outside an `AXOLOTY_SENSOR_PROBES` conditional.
- It compiles both carriers without the option and fails if either object
  references a probe symbol.
- It compiles both carriers with the option and runs the
  [scenarios](check.c) against the real probe source.
- It regenerates the serial fixture that the trial's serial adapter
  [decodes](../embedded/sensor-trial/rig/test-serial.mjs) and compares it
  with the tracked copy. After an intended change of the record format, run
  the check once with `AXOLOTY_UPDATE_PROBE_FIXTURE=1`.

With the option on, the build does the following.

- [sensor-probes.cmake](../../Platforms/esp32c6-idf/cmake/sensor-probes.cmake)
  reads the option, with the environment as the fallback for the ESP-IDF
  requirements pass.
- The platform adds [sensor_probes.c](sensor_probes.c) to the image and
  defines `AXOLOTY_SENSOR_PROBES` for the C sources and the Swift sources of
  the main component. The calls in the application and in the two carriers
  sit under that definition.
- FreeRTOS is compiled with [kernel_hooks.h](kernel_hooks.h), and
  [sdkconfig.probes](sdkconfig.probes) follows the profile defaults.
- For Zenoh, [executor_probe.c](executor_probe.c) wraps `_z_executor_spin`
  through a compile definition on one zenoh-pico source. No zenoh-pico or
  platform executor source changes.
- The storage and size budgets still apply. The build writes provenance and
  `sensor-probes.txt`, and it writes no release manifest. A probe image is
  an engineering image and never a release.

The build refuses the option together with `AXOLOTY_HEAP_TRACE_CALIBRATION`,
a carrier scenario or experimental publishing, and for an application
without probe calls.

With the option off, every hook compiles to nothing. The four default
images are byte-identical to the images of the same checkout without the
hooks. Use fresh build directories for a probe image, and keep the image of
the unprobed control separate. Record the Embedded SHA, the image digest,
the Core and carrier pins, the profile, the toolchain, the configuration,
the board, the workload and the clock alignment.

## Read the serial stream

Keep every original metrics line and every `sensor-node-probe` JSON line.
Join by boot, zero-based `sessions` and `readings`. A `sample` precedes the
usual metrics line. An `end` includes the final snapshot, even on a failed
connection. Times are boot-relative microseconds. Sizes are bytes.

- `queuePeak` is the highest occupancy at a successful admission in this
  session. `windowQueuePeak` covers new admissions since the previous
  `queueAtUs`, or session start. Zero means no admissions. MQTT observes
  the successful send under the kernel queue lock, before the copy. Failed
  sends never raise the peak.
- The Zenoh queue stays lock-free in the probe image. The hook runs after
  the successful claim and reports the occupancy that decided the claim,
  so a Zenoh `queuePeak` is an upper bound that never exceeds the capacity.
  All claimed slots count, including unpublished copies. `queueBytes`,
  `queueBytesPeak`, `queueKeyBytesPeak` and the per-frame peaks follow the
  claim and the release under the probe's own lock. A peak can include one
  frame that the consumer released between the claim and the hook.
  [firmware.patch of #204](../../docs/sensor-trial.md#probe-build-and-queue-concurrency)
  measured exact values inside a critical section instead.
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
  executor or the task dispatching MQTT connection events. The Zenoh
  executor registers at its first spin, so its counters start there.
- The trial adds records for its own accounting. `sensor-node-boot`
  carries a random boot tag and the sensor identity. `sensor-node-reading`
  and `sensor-node-publish` date each publication attempt.
  `sensor-node-queue-full` reports a refused admission. A host line of `?`
  and eight hexadecimal digits returns `!`, the digits and the device
  time, which bounds the clock alignment.

Compare identical idle, steady, burst and recovery runs against the
control. Report size, heap, stack and timing deltas. `reportUs` covers
probe time up to that field, including serial output and, on regular
samples, the task snapshot. It excludes the line suffix, kernel hooks,
poll timestamps and the separate pre-teardown snapshot. Keep diagnostics
out of release and qualification evidence.
