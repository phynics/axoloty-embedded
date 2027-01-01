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

[check.sh](check.sh) needs Node 22 or later and no device. It reads the
locked Core preparation report (`AXOLOTY_PREPARATION_REPORT`, or the default of
[prepare-core.sh](../../Tools/prepare-core.sh)) and does five things.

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
- It runs [resource analysis controls](test-resources.mjs), including
  the output of the C scenarios on both carriers. For just the offline
  cases run `heavy node Tests/sensor-probes/test-resources.mjs`.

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

## Collect and analyze a run

[resources.mjs](resources.mjs) runs offline with Node 22 or later. It
writes engineering measurements to stdout. Keep the raw input private
alongside the JSON, build provenance, image digest, board, workload, clock
method and versions listed above. The output records the input SHA-256.
Every result needs its Embedded and Core commits and toolchain. The
analyzer cannot infer those from serial.

### Tracked Zenoh trial

Run the [usual trial](../../docs/sensor-trial.md) unchanged. Leave its
traffic and single USB reader alone. Keep the entire private output,
especially the journal and report. After the run set `out` to the directory
passed to the rig and run

```bash
umask 077
node Tests/sensor-probes/resources.mjs trial "$out/trial" > "$out/resources.json"
jq '.boots[] | del(.sessions)' "$out/resources.json"
```

The reader checks the journal digest against the report and reads decoded
probe rows once. It requires boundaries for every declared cut. A failed
trial stays failed. It uses the [USB clock bounds](../embedded/sensor-trial/rig/serial.mjs)
with up to two nearby replies on each side, 1,000 ppm relative drift and
floored host milliseconds. Each interval retains both host endpoint
bounds in microseconds. The cut table uses host milliseconds.

- `healthy` precedes the first stop. `fault` lies wholly between confirmed
  down and the start of restoration. `recovered` starts after gate release
  or confirmed Wi-Fi return and runs to the next stop. This label describes
  the external fault schedule. It says nothing about observer progress.
- `mixed` covers transitions or uncertainty touching a boundary. Fewer
  than two replies give `unaligned`. Never assign the longest gap in a
  mixed window to a phase using just its end timestamp.

The [historical #204 archive](../../docs/evidence/sensor-trial-204.md)
contains normalized traces. Its router and Wi-Fi serial arrays have
1,290 and 12 stock metrics rows respectively, with minimum internal heap
262,580 and 267,460 B and minimum main margin 13,560 B in each. Neither
has full probe rows. Use the original evidence for the old serialized
queue. Those files cannot reconstruct this report.

### Separate MQTT or Zenoh run

Capture the engineering console from before boot at 115200 8N1 with
one reader, without terminal prefixes. On Linux, for a board already
configured by the bench operator, set `out` to a fresh private directory
and run

```bash
umask 077
stty -F "$AXOLOTY_DEVICE_PORT" 115200 raw -echo -ixon -ixoff -crtscts
tee "$out/serial.log" < "$AXOLOTY_DEVICE_PORT"
```

On a **separate probe run only**, mark an interval inside a steady
workload from a second shell. Once the workload is running, send
`printf '?00000001\n' > "$AXOLOTY_DEVICE_PORT"`. Wait for
`!00000001,<deviceUs>` in the capture. After at least three samples,
repeat with token `00000002` and keep the workload running through that
reply. Use the two returned timestamps as the interior bounds below.
Use fresh tokens and only one outstanding request. If the sensor stops
serving it may never reply. Leave that interval unlabelled and record the
marker traffic as instrumentation. The tracked trial owns its own clock.

Keep all sensor JSON lines through the last complete sample. Record the
peer's sends, unique replies and faults separately. For each carrier
use the same board, configuration and workload on its unprobed control.

1. Leave the publishing node without requests for at least three regular
   samples, then send one short Discover per second for at least three
   more. This includes a quiet interval longer than the Zenoh lease.
   It measures a publishing task with no requests, never true CPU idle.
2. Reuse the [#165 control](https://github.com/phynics/axoloty-embedded/issues/165#issuecomment-8117476060)
   with [short Discover payloads](../embedded/frame-probe.mjs), distinct
   correlations and five bursts one second apart at each size 1, 2, 4, 5,
   8, 16 and 1. Keep unexpected interruptions and stop the comparison at
   the interruption. Never count missing replies as queue drops.
3. In a separate recovery run record the planned broker or router outage,
   restoration and at least three post-return samples. Record failed
   connection attempts too. Preserve a quiet margin around each phase.

After capture, set `carrier` to `mqtt` or `zenoh`. First inspect the
untagged report. For workload summaries pass an optional JSON array of
confirmed, ordered, non-overlapping intervals in **boot microseconds**.
Use the printed boot tag. Choose conservative interior boundaries from
device timestamps with independent workload timing evidence. Leave gaps
where timing is uncertain. Serial arrival alone cannot align a fault.

```bash
reader=Tests/sensor-probes/resources.mjs
node "$reader" "$carrier" "$out/serial.log" > "$out/resources.json"
jq '.boots[] | del(.sessions)' "$out/resources.json"
# Example only, replace the tag and bounds with those from this run.
printf '%s\n' '[{"boot":"12-34","fromUs":9000000,"toUs":42000000,"label":"idle"}]' > "$out/windows.json"
node "$reader" "$carrier" "$out/serial.log" "$out/windows.json" > "$out/labelled.json"
```

Bounds are half-open. A complete window must fit inside one interval.
An unlabelled capture still yields session timings, counters and margins.

### Interpret the report

- Each boot has sampled minima, peak queue occupancy, maximum partial
  report cost and totals through `throughQueueUs`. A missing, decreasing
  or saturated loss counter stays null for that boot. MQTT has no probe
  for conversion failures, residual depth, bytes or reset discards.
- `activitySummary` gives each metric's delta, covered microseconds and
  rate per second. Runtime rates are **attributed µs/s**. Ready insertions,
  delay returns and executor spins are distinct counts/s. Missing worker
  intervals contribute no time to worker rates. See `sessions[].workers`
  for each continuously observed worker's minimum margin. A boot with
  no observed worker reports null.
- `queueSummary` counts admissions and refusals between queue reads.
  `pollSummary` compares whole consecutive-entry windows against 1 s.
  Inspect `sessions[].windows` for their different boundaries and the
  samples behind each summary. Inspect `end` and `reconnectUs` separately.
  A null end leaves the tail unmeasured. No summary proves continuous
  progress, physical wakeups, losslessness or a safe budget reduction.
- For matched builds compare the two size reports, control first, then
  probe. Check the profile and Core pin, network mode, flags and toolchain
  before attributing differences to the instrumentation. Also compare
  stock heap and stack minima and peer timings under the same load.

```bash
jq -s '.[0].metrics as $c | .[1].metrics |
  with_entries(.value -= $c[.key])' "$control/size.json" "$probe/size.json"
```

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
