# Sensor recovery trial

The trial measures how one ESP32-C6 sensor node recovers from a network
fault. Observer A keeps one watch on one sensor boot. A fresh observer B
joins in every cycle. An offline judge reads the saved trace and decides the
claim. [Embedded #203](https://github.com/phynics/axoloty-embedded/issues/203)
added the judge for the router series of the
[pinned trial](https://github.com/phynics/axoloty/blob/78a6d85c8b9629e0e73ac764a878ecf903a03551/docs/proposals/v2-sensor-trial.md).
[#204](https://github.com/phynics/axoloty-embedded/issues/204) ran the trial
on a board, and
[#237](https://github.com/phynics/axoloty-embedded/issues/237) moved its rig
into this repository.

The rig measures a probe image. It writes no release evidence record.
The Zenoh sensor's [recovery check](#qualify-the-zenoh-sensor) requires
both a complete replay and a separate run on the release image.

## Tracked 100-cycle series

On 2 January 2027 the tracked rig completed 100 consecutive router outages
on one ESP32-C6 boot. The persistent observer and every new observer
recovered within 90 seconds. Their slowest exchanges took 11,357 ms and
11,360 ms, both on cycle 80. The [series record](evidence/sensor-trial-237.md)
includes the normalized trace, replay command, loss accounting and resource
measurements.

The series measures session teardown at `eff9ce8`. It predates the queue
lifetime change in [#246](https://github.com/phynics/axoloty-embedded/pull/246).
It cannot qualify a later firmware revision. Power loss remains unverified
and was deferred for this series.

## Status of #204

The results below are from 1 January 2027. The rig that produced them was
outside the repository. The tracked rig later passed a separate
[one-cycle pilot](#tracked-rig-pilot).

| Claim | Result |
|---|---|
| 100 consecutive router outages | Passed. The router was down for 10,001 to 10,005 ms. Both observers recovered in every cycle. The slowest exchange took 11,302 ms for A (cycle 21) and 11,049 ms for B (cycle 64). A stayed live for 120 s in every cycle. |
| One 90 s access point cut | Passed. The access point was down for 90,001 ms. Both observers had their own reply and three new readings 12,747 ms after the access point returned. |
| One power cut | Not measured. Switching off the hub port did not cut the board's power. The case needs a physical power switch. |

The board was an ESP32-C6 rev 0.0 with the `esp32c6-sensor-node-zenoh`
profile at Embedded `a15dabe`, Core 1.10.0 `0c266148`, Swift 6.4.4,
ESP-IDF 5.4 and Zenoh 1.10.2. The image had the engineering probes of that
time and experimental publishing off. The router trace has SHA-256
`93c89a802231e27dfa7bd0df3b0bd284f32b8a3f944441fdd638f37124c77c86`. The
[#204 evidence record](evidence/sensor-trial-204.md) links the normalized
traces and gives their checksums and replay commands.

The historical series measured the teardown path at that commit. Its
normalized trace lacks the tracked rig's declaration and independent
subscriber journal. It cannot satisfy `sensor-node-recovery-cycles` for a
new candidate. The pilot below cannot satisfy the 100-cycle claim either.

## Tracked rig pilot

On 1 January 2027 the operator ran `trial.py check` and `trial.py run --cycles 1`
from a clean clone of `f21e24145cbe2565f67e680c3c0d655fc6f9b9d0`.
The pilot passed on one ESP32-C6 rev 0.0 (USB suffix 52:DC). It adds no
cycles to the #204 series.

The `esp32c6-sensor-node-zenoh` image used engineering probes, experimental
publishing off, axoloty/1 CBOR, Core `0c266148ae4ae7198eb2b3082302f9620b088292`,
Swift 6.4.4, ESP-IDF 5.4, Zenoh 1.10.2 and Node 24.22.3 on the host.
The image SHA-256 was
`11098aeef9459e2a7c75b7f644adb4b226cbaba99ada8ca84bf6e55f7637f861`.

The router was down for 10,001 ms. Startup and gate release fell in the same
clock tick. A reported stale at 6,050 ms. After restoration, A completed its
exchange in 8,504 ms and fresh B in 8,503 ms. A continued through 120 s.
All eight admitted Discover requests had wire and subscriber evidence.
Five had matching answers. The final sample showed zero receive drops,
oversize refusals and conversion failures. Minimum free heap was 266,528
bytes and remaining stack was 13,560 bytes. The [queue peaks](#probe-build-and-queue-concurrency)
of one frame and 138 bytes are upper bounds. All 2,097,152 restored flash
bytes matched the backup. The operator removed the private lab network.

The [normalized trace](evidence/sensor-trial-237.json.gz) has SHA-256
`121ef165b5039a611312b576fc93b359ac1886fb102f7a9a718e8db93d4dd37e`.
Replay it from the repository root.

```bash
heavy node Tests/embedded/sensor-trial/run.mjs replay docs/evidence/sensor-trial-237.json.gz --cycles 1
```

## The rig

The rig is one Linux host, one board and one Wi-Fi network.

```text
board --Wi-Fi--> access point --> host: evidence gate --> zenohd (loopback)
  |                                         |                |
  +--USB serial--> serial adapter     batch tap        observers A and B,
                                                       read-only subscriber
```

- **Router control.** The [driver](../Tests/embedded/sensor-trial/rig/trial.mjs)
  starts zenohd 1.10.2 on a loopback port and owns the process. For a router
  fault the driver stops zenohd, verifies that the port refuses connections
  for 10 s, and starts zenohd again. The board never reaches zenohd directly.
- **Evidence gate.** The board connects to the
  [gate](../Tests/embedded/sensor-trial/rig/network.mjs) on the host's lab
  address, and the gate forwards to zenohd. The gate stays closed from the
  stop until zenohd has started, and it records the release time. Its batch
  tap captures each Discover request that an observer sends to the board.
  A read-only [subscriber](../Tests/embedded/zenoh-frame-io.c) captures the
  same requests a second time. After a router restart, the driver waits
  for the subscriber before reopening the gate. This wait counts against
  the recovery deadline. The live run fails if any admitted request lacks
  a subscriber sample with the same source and correlation ID, or a sample
  lacks a wire capture. Plain trace replay checks the wire trace alone.
  Qualification also reads the subscriber journal and checks the live
  report and request ledger.
- **Observers.** [Observer](../Tests/sensor-trial-observer/Sources/Observer/Observer.swift)
  is a Core 1.10.0 host that watches the sensor and writes one JSON line per
  event. A runs for the whole trial. The driver starts a new B after each
  fault.
- **Serial.** The board's USB Serial/JTAG port carries the probe records.
  The [port reader](../Tests/embedded/sensor-trial/rig/tty.mjs) keeps only
  sensor-node records and drops all other console output. It sends one clock
  challenge at a time, and the
  [serial adapter](../Tests/embedded/sensor-trial/rig/serial.mjs) bounds the
  device clock offset from the replies.
- **Access point control.** Only the Wi-Fi fault needs it. The rig calls the
  command in `AXOLOTY_TRIAL_AP_CONTROL` with `down` and, 90 s later, with
  `up`. The command returns when the access point is in that state. #204
  used a NetworkManager hotspot on a second Wi-Fi adapter of the host, with
  a command that ran `nmcli connection down` and `nmcli connection up` and
  then checked the device state. The router, the gate and A stay live
  during the cut. If either command fails, the driver makes one cleanup
  attempt with `up`. The command must tolerate an already active access
  point. Check the access point manually if cleanup fails.
- **Flash.** [trial.py](../Tests/embedded/sensor-trial/rig/trial.py)
  identifies the board by its MAC address and saves the first 2 MiB of its
  flash. It writes the probe image and a settings partition, runs the
  driver, writes the saved flash back, and compares a full readback with the
  saved copy. Even after an interrupted run, restore requires the chip,
  base MAC, saved length and image digest to match the private backup
  record in `board/original.json`.

`tcp-relay.py` in `Tests/embedded` is the network fault adapter for bench
faults on a connection: it can refuse, drop, stall or stay silent. The
trial does not use it. The trial's fault is the router process, and the
gate only proves when the board could reach it.

## What you provide

- One ESP32-C6 on USB. The rig overwrites its flash and restores it.
- A Linux x86_64 host with Node 22 or later, Python 3, Swift 6.4, clang and
  ESP-IDF 5.4. The `axoloty-embedded-dev` image of
  [container builds](container-builds.md) has all of them. In a container,
  also pass the serial device and use the host network, so that the board
  can reach the gate.
- A 2.4 GHz access point made for the test, which the board joins and on
  which the host has an address. Never use a network whose password you
  cannot publish to the board's flash for the length of the run.
- For the Wi-Fi fault, an access point control command.
- The operator values. Copy
  [settings.example.env](../Tests/embedded/sensor-trial/rig/settings.example.env)
  to `.axoloty/sensor-trial.env`, run `chmod 600` on the copy and replace
  each placeholder. A value in the environment replaces the file's value.

| Value | Meaning |
|---|---|
| `AXOLOTY_DEVICE_PORT` | the board's serial device |
| `AXOLOTY_TRIAL_BOARD_MAC` | the MAC address that `esptool.py flash_id` prints; the rig writes to no other board |
| `AXOLOTY_WIFI_SSID`, `AXOLOTY_WIFI_PASSWORD` | the test network |
| `AXOLOTY_ZENOH_HOST`, `AXOLOTY_ZENOH_PORT` | how the board reaches the host; the port defaults to 7447 |
| `AXOLOTY_TRIAL_LISTEN_HOST` | the host's address on the test network, needed when `AXOLOTY_ZENOH_HOST` is a name |
| `AXOLOTY_TRIAL_AP_CONTROL` | the access point control command, for `--fault wifi` only |

The settings file and the output directory are private. The output
directory holds the saved flash, which can contain the board's earlier
network settings, and the serial journal. Never commit either.

## Run the trial

Run every command in one environment, because `tools.json` records absolute
paths. Start at the repository root with the ESP-IDF environment loaded.

1. Build the host tools. The first run downloads the pinned zenohd and
   zenoh-c archives and builds the observer against the locked Core.

    ```bash
    heavy Tests/embedded/sensor-trial/rig/prepare.sh
    ```

2. Build the probe image.

    ```bash
    AXOLOTY_SENSOR_PROBES=1 heavy Profiles/esp32c6-sensor-node-zenoh/build.sh
    ```

3. Check the operator values, the tools and the image. This command touches
   no board and prints no value.

    ```bash
    Tests/embedded/sensor-trial/rig/trial.py check
    ```

4. Run the one-cycle pilot. It takes about five minutes.

    ```bash
    Tests/embedded/sensor-trial/rig/trial.py run --cycles 1 --out NEW_DIRECTORY
    ```

5. Run the series with the same command and `--cycles 100`. It takes about
   four hours. A cycle is a 10 s outage and a 120 s window.

    ```bash
    Tests/embedded/sensor-trial/rig/trial.py run --cycles 100 --out NEW_DIRECTORY
    ```

To run one access point cut, add `--fault wifi` to the pilot command.

`trial.py run` exits 0 when the declared claim passed and the flash is
restored, and 1 when the trial failed and the flash is restored. Exit 64
names a missing value and 69 a missing tool. Exit 70 means that the flash
is not restored. The saved copy is then still in `NEW_DIRECTORY/board`.
Keep both `original.bin` and `original.json` private and together. Reconnect
the original board, check the configured MAC and port, then retry with

```bash
Tests/embedded/sensor-trial/rig/trial.py restore --out NEW_DIRECTORY
```

To stop a run early, send `SIGINT` once or create the file that
`AXOLOTY_TRIAL_STOP_FILE` names. The rig then restores the flash.

`NEW_DIRECTORY/trial` holds the results.

| File | Content |
|---|---|
| `manifest.json` | the declared claim, versions, limits, image sizes and the digests of the rig's sources and tools |
| `events.ndjson` | the journal of every host and serial event |
| `window-NNN.json.gz` | one checkpoint per window with the verdict so far |
| `trace.json.gz` | the trace that the judge reads |
| `verdict.json`, `requests.json` | the verdict of the saved trace and the request accounting |
| `report.json` | the summary, with `qualification: false` and the trace digest |

## Qualify the Zenoh sensor

Use one clean Embedded commit and its locked Core for the rig, the probe
build and the release build. Use the same physical board for both runs.
The current check covers synchronous publishing and session teardown.
A change of firmware revision needs a new series, even if the binary
happens to be identical.

1. Run the full router series above. Require exit 0 and verified flash
   restoration. Retain the entire output directory privately. Preserve
   the probe build directory and its sibling `working-evidence` **before**
   a release build can overwrite them. Use separate scratch directories or
   copy the proof directory to private storage. Preserve `tools.json` and
   the exact four files it names. You can relocate the paths in a copy of
   `tools.json` without modifying the binaries or wrapper.
2. At capture time, record the digest below in your independent run log.
   Use the actual output and probe proof directories. The digest binds
   the live report (including both trace and journal digests), rig pins,
   board, image and build provenance. Keep these files byte-for-byte.
   A checksum detects substitution against that log. It cannot authenticate
   the operator or a newly assembled bundle.

    ```bash
    set -o pipefail
    out=NEW_DIRECTORY
    proof="${AXOLOTY_SCRATCH:-.axoloty}/firmware-esp32c6-sensor-node-zenoh"
    cat "$out/trial/report.json" "$out/trial/manifest.json" \
        "$out/board/original.json" "$out/image.sha256" \
        "$proof/working-evidence/build-provenance.json" | sha256sum
    ```

3. From the clean candidate root, export the following values for the
   offline check and keep them set for qualification. Use the six-byte
   base MAC that `trial.py` checked. Supply the recorded digest from step 2.

    ```bash
    export SENSOR_TRIAL_RUN=/private/series
    export SENSOR_TRIAL_PROOF=/private/probe-proof
    export SENSOR_TRIAL_TOOLS=/private/rig/tools.json
    export SENSOR_TRIAL_SHA256='<64 lowercase hex digits from the run log>'
    export SENSOR_EXPECTED_MAC='<six pairs separated by colons>'
    heavy node Tests/embedded/sensor-trial/qualify.mjs
    ```

   This command prints a replay summary and touches no board. It checks the
   build and rig pins, replays the full declared router claim with
   `judgeTrial`, compares the saved verdict, checks the boot and attachments,
   and rebuilds the request ledger from the journal. Every admitted Discover,
   including startup and unanswered requests, needs a matching relay capture
   and subscriber sample with the same source and correlation in that window.
   The probe build must retain `build/compile_commands.json`. The replay
   rejects an experimental send timeout on `tcp_deadline.c`.
   Missing inputs, a failed live run or a disagreement fail the check.
   For a historical audit, invoke the checker by absolute path from a clean
   checkout of the measured commit. That audit writes no evidence record.

4. Unset `AXOLOTY_SENSOR_PROBES` and use the normal
   [sensor qualification environment](../Tests/embedded/qualify-sensor-node.sh).
   Zenoh qualification rejects an enabled probe option or a failed replay
   before the first device check. For the 100-cycle check, the
   [release runner](../Tests/embedded/run-sensor-node.mjs) repeats the
   replay and compares the staged release build with the probe provenance
   before writing the image to the board. It still requires the
   release image to pass every legacy outage, observer and heap check.
   Only a passing pair records `persistentTrial` alongside the release
   measurements. The two image hashes stay separate. The manifest writer
   and validator require that summary and its binding to the release run.
   They read the tracked record, so keep the private inputs for independent
   replay. Never commit the journal, board backup or build directory.

## Judge a saved trace

The judge decides a declared claim: a fault kind and a cycle count. The
caller declares it. A trace records the claim it was captured for, and the
judge rejects a trace whose recorded claim differs from the caller's
(`reason: "declaration"`). A one-cycle trace therefore cannot pass as the
series.

```bash
trial=Tests/embedded/sensor-trial
node "$trial/run.mjs" replay trace.json.gz                          # 100 router outages
node "$trial/run.mjs" replay trace.json.gz --cycles 1               # the pilot
node "$trial/run.mjs" replay trace.json.gz --fault wifi --cycles 1  # one access point cut
```

Without options the claim is the series of 100 router outages, as before.
Every rule of the series applies to each declared cycle. The heap trend
needs the full series, so `heapLoss` is `null` for a shorter claim. For
`wifi`, the access point must be down for at least 90 s, and both observers
must qualify within 90 s of the `up` request. The activation time of the
access point counts against the observers. The gate stays open, so a `wifi`
cycle has no forwarding boundary. Every other rule of a router cycle
applies. The judge has no `power` kind, because no passing power trace
exists.

## Host checks

`Tools/verify.sh` runs four build-tier checks for the trial. None needs a
board.

| Check | Command | Covers |
|---|---|---|
| `build:sensor-trial-controls` | `Tests/embedded/run-sensor-trial-controls.sh` | concurrent capture, 96 controls and saved trace replay |
| `build:sensor-trial` | `Tests/embedded/sensor-trial/check.sh` | declared claims, qualification replay, the rig's trace assembly, serial adapter, port reader, access point cut and flash save and restore |
| `build:sensor-probes` | `Tests/sensor-probes/check.sh` | the [probe build option](../Tests/sensor-probes/README.md) |
| `build:sensor-trial-rehearsal` | `Tests/embedded/sensor-trial/rig/rehearse.sh` | one rehearsed cycle |

The rehearsal runs the real driver, both real observers, zenohd 1.10.2, the
gate, the tap and the judge on loopback. The device is synthetic: a line
client publishes the sensor's frames and the test writes its serial
records. The rehearsal takes about four minutes, because the windows keep
their real lengths. It is no device result.

```bash
out=$(mktemp -d)
trial=Tests/embedded/sensor-trial
heavy node "$trial/test-capture.mjs"
heavy node "$trial/test-runner.mjs" "$out/controls"
heavy node "$trial/run.mjs" replay "$out/controls/baseline.json.gz"
```

The [runner test](../Tests/embedded/sensor-trial/test-runner.mjs) runs
`run.mjs controls NEW_DIRECTORY` once. Each
[control](../Tests/embedded/sensor-trial/controls.mjs) scripts decoded
events. The [fixture](../Tests/embedded/sensor-trial/fixture.mjs) keeps
one A iterator, starts a new B feed per cycle and drains them concurrently
with serial, publication and request records through `drainWindow`. It
advances a simulated host clock when every active input has a pending
read. Only the head of each input can advance. The fixture withholds
serial arrival times so the capture helper has to stamp them.

The runner saves the captured trace as gzipped JSON, reads it back and
calls [judgeTrial](../Tests/embedded/sensor-trial/verdict.mjs) through
the same path as replay. Keep the directory with the run. Its `report.json`
includes the checkout revision, runner and trace digests, limits, expectations,
verdicts and first miss. The command fails on any unexpected result,
including a different observer, cycle, reason or completed cycle count.
The test also compares every saved feed with its script, including records
after a failure. It checks accepted and rejected replays as both gzip and
plain JSON. A rejected replay exits 1.

## Fixture coverage for [#204](https://github.com/phynics/axoloty-embedded/issues/204)

The 96 scripted controls include 22 expected passes and 74 expected failures.
The 83 original #203 cases cover startup and 100 outages, observer identity,
admitted and unanswered requests, stale and interruption boundaries, ordinal
ties, publication provenance, shared deadlines, continued service, metrics
and resource limits. Additional cases check the following.

- A second end marker for the same serving session fails. A request sent
  after B closes fails even if B already qualified. An orphan request
  invalidates its own cycle before it enters the completed list. B must
  remain open until A also qualifies. Observer `elapsed` is in simulated
  milliseconds from the common `t0`, including gate delay. `worst` gives
  the first slowest cycle per observer in a successful series.
- In `two-drops` the scripted poll emits one `queue-full` report before
  A retries. The admission counter records two drops. `observedQueueReports`
  counts reports present in the trace. Each report requires at least one
  refusal by the last sample in the window. An earlier sample can lag the
  report. Drops recorded before the current session cannot explain a new
  report. A report after the final sample lies outside the measured total.
  Zero reports cannot establish zero losses.
  `outsideCycleDrops` accounts for differences between the boot
  total and the sum of the cycle deltas, including drops before the pre-cut
  sample and at the exclusive end boundary.
- A separate `conversionFailures` counter on metrics is available only
  when supplied by carrier diagnostics. The fixture exercises a counted
  failure and missing, decreasing and saturated samples. The latter three
  leave the boot total `null` (unavailable), as does stock sensor serial
  output. A router recovery can pass while this measurement is unavailable.
  Never infer this count from queue drops or oversize refusals.

## Capture contract

Supply the initial exchange at index zero and 100 consecutive router
cycles. All host timestamps are nonnegative integer milliseconds relative
to a common monotonic origin. Keep the last receipt and ordinal across
cycle boundaries. Unwrap short binding clocks before normalization.
The [capture helper](../Tests/embedded/sensor-trial/capture.mjs)
drains decoded async iterables concurrently. It stamps serial arrival,
leaves device time intact and records when observer logs arrived separately
from when their events occurred. Supply bounded window iterators over the
same live A reader. The adapter owns cancellation, watchdogs, raw logs and
verification of the independent captures.

- `sizes` carries measured image, flash text, static RAM, DRAM BSS and
  application-state bytes. The initial window starts at zero and ends
  at `end`. A starts before the serial boot marker.
- For a cycle, record stop request, verified down time, start request,
  successful return `t0`, and gate release. Record whether forwarding was
  held closed until return. Include the delay in the shared 90-second
  window. Record resource settlement time and residual count. A must
  stay live to the 120-second boundary, even if both observers finish early.
  Assign A’s changes to windows by application time. Leave each sender
  record in its original ledger. An old-session reading can still be
  pending at the window boundary or reach A as the router shuts down.
  Measure at least seven seconds of silence from the last valid receipt
  to restoration. Both observers must advance beyond that sequence.
- Keep the complete serial stream of boot markers, serving session ends,
  announcements and metrics in arrival order. Use a fresh session ID
  at re-announcement. Include every sample, including the last one before
  each cut and at least two after each new announcement
  and strictly before the cycle ends. Counter deltas
  cover that last pre-cut sample through the final sample of each cycle.
  Totals cover this one boot through its last sample. The tail after it
  is unobserved. Unknown counters invalidate accounting. Two drops may
  share one report. No verdict asserts lossless delivery.
- Supply an independent publication ledger. Each sequence must have a
  unique sender record with device timestamp, boot, session, source, object,
  types, Channel and value. The entire send interval, computed as
  `deviceAt + clock.offset ± clock.uncertainty`, must be after restoration
  or exactly at release, and no later than receipt. Between cycles use
  the preceding release. Use one offset and
  a conservative uncertainty bound per window. Unattributable, repeated
  sender sequences cannot support this proof.
- Identify A and B by process instance, runtime and watch, plus source,
  absence of identity metadata, attachment and observed-through times.
  Each watch supplies its changes in local commit order, with receipt,
  commit, application, ordinal, recovery generation and transport epoch.
  Start both counters at zero. Advance the generation on stale or
  interruption and the epoch on interruption. A queued receipt preceding
  that boundary cannot enter the new generation. A stale transition does
  not require a link event. Only advancing readings count. Duplicate
  observations cannot reset age. Sequence gaps report missing values
  without attributing them to a particular queue.
- Record each Discover start, including admission result and lowercase
  UUID, and independently capture transmitted requests with source and
  timestamp. Supply one capture per admitted round. Keep link repetitions
  separate from the logical request ledger. Match Resolve by sensor and
  correlation. A Resolve has no requester field. Every new round uses
  a new UUID, including unanswered requests and across B restarts.
  The first reading after stale or an overdue first commit invalidates
  earlier answers. B’s six-second deadline runs from attachment even
  if an interruption discards earlier readings. Compare local ordinals on a tie. A later interruption
  clears partial progress without moving the shared deadline.

## Probe build and queue concurrency

The trial needs the engineering probes, which the build option
`AXOLOTY_SENSOR_PROBES` compiles in. The
[probe guide](../Tests/sensor-probes/README.md) describes the option and
its records. With the option off, the hooks compile to nothing.

The image of #204 was built from `Tests/sensor-probes/firmware.patch` and a
second, untracked patch. That patch wrapped the claim of the Zenoh receive
queue in a critical section, so the measured image did not have the
lock-free admission of a release image. The build option removes this
difference. The queue code is the same with and without the probes, and a
hook runs after the claim and after the release.

The measurements differ in return.

- `queuePeak` was exact in #204. It is now the occupancy that decided the
  claim, which is an upper bound and never exceeds the capacity.
- `queueBytesPeak` and `queueKeyBytesPeak` were exact in #204. They can
  now include one frame that the consumer released between the claim and
  the hook.
- The executor task registered at task entry in #204. It now registers at
  its first spin, so the worker counters start there.

The #204 peaks of two frames and 276 bytes are exact values from the image
with the critical section. Compare a new series with them as upper bounds.

## Limits of this evidence

A replay of the fixture supplies decoded inputs and exercises no router,
device or transport. The rehearsal adds the real host side and still has no
device. Only a run on a board measures recovery, and that run covers one
board, one topology and one image. The trial asserts no lossless delivery.
The power cut remains open. The [#202 application comparison](https://github.com/phynics/axoloty-embedded/pull/235)
met its one-reader target on the host with the experimental Core preview.
The host comparison supplies no device evidence.
