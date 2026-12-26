# Resource budgets

A profile declares build-stage size budgets in its `profile.json`. The build
measures the linked image, writes `size.json` beside the artifact, and fails
when a metric exceeds its budget. The release manifest carries the report as
`resources`. This implements the build-stage part of
[#63](https://github.com/phynics/axoloty-embedded/issues/63).

## What is measured

`Platforms/esp32c6-idf/tools/write-size-report.mjs` reads the linked ELF with
the toolchain's `size -A`, and the image size from the `.bin`.

| Metric | Meaning |
|---|---|
| `imageBytes` | Size of `axoloty-swift.bin` |
| `flashTextBytes` | `.flash.text` |
| `flashRodataBytes` | `.flash.rodata` and `.flash.appdesc` |
| `iramTextBytes` | `.iram0.text` and its end marker |
| `initializedDataBytes` | `.iram0.data` and `.dram0.data` |
| `dramBssBytes` | `.dram0.bss` and `.noinit` |
| `staticRamBytes` | Instruction RAM, initialized data, and zeroed data together (the "static D/IRAM" figure) |

The padding section `.flash_rodata_dummy` is not flash use and is not counted.
The report also records the application partition size and the headroom left in
it, and names the profile, application, platform, transport, and Core revision
it was measured for. The Core revision comes from the preparation report, and
the image SHA-256 binds the measurement to the exact binary. A missing required
section, malformed table, or invalid budget declaration fails the report.
Optional end-marker, IRAM data, app descriptor, and no-init sections count as
zero when absent.

## What is budgeted

`profile.json` carries `budgets.build` for four metrics: `imageBytes`,
`flashTextBytes`, `staticRamBytes`, and `dramBssBytes`. `budgets.basis` states
what the numbers describe.

**Policy.** A budget is the measured value on the last certified image plus 10
percent, rounded up to the next KiB. The 10 percent leaves room for ordinary
change. A real regression, such as a linked-in dependency, exceeds it and fails
the build. When a budget is raised, the change records why.

**Runtime floors.** `budgets.runtime` holds `minimumFreeHeapBytes` and
`stackRemainingBytes`. Each is a floor, not a ceiling: the measured value (the
lowest across the normal and the recovery run) minus 10 percent, rounded down to
the next KiB. A device run fails when any metrics sample is below a floor.
`Tests/embedded/run-sensor-node.mjs` reads the floors from the profile and judges
every sample, including the ones taken across a carrier outage.

**What the numbers describe.** The `basis` string of every budgeted profile names
what it measured. The two smoke profiles carry budgets for the *smoke harness*
images measured at firmware revision `71cd8fb` with Core `v1.0.1`. They are regression
gates for the harness and are not production budgets: the smoke application
carries test vectors and a benchmark corpus that a production application would
not. The two sensor-node profiles carry the production reference application's
budgets, below.

A numerical threshold does not transfer to another platform, Core revision, or
toolchain. Relocking Core or changing the SDK means measuring again and
resetting the budgets with new evidence.

**Core v1.0.1 remains the budget baseline.** The 1.8.0 upgrade keeps those
limits. The [normal sensor runs](https://github.com/phynics/axoloty-embedded/issues/178#issuecomment-8096632781)
at Core `d00fc272` met the 6,144 B remaining stack floor. The least stack
remaining was 19,448 B on Zenoh and 19,392 B on MQTT. Minimum free heap
was 274,956 B and 279,024 B respectively. Both 120-second runs used a
36,864 B stack. See [sizes after Core v1.0.1](#sizes-after-core-v101).

## Application state limit

`capacities.applicationStateBytes` in `app.json` limits the stride of the
application's `State`. The build fails when the state is over the limit. This
example is from before the limit of `sensor-node` was raised to 8,192 B:

```text
error: application state limit: the State of application 'sensor-node' is 8032 B (stride), 864 B over its applicationStateBytes limit of 7168 B in app.json. [...]
```

The size budgets above cannot find this error. The entry compares two constants,
so for an over-limit state the compiler keeps only `return -102` and removes the
application. The image becomes smaller and passes every size budget.

`Tools/EmbeddedApplicationMacros/application_state_limit.py` makes the check on
the linked ELF. `static-storage-build-gate.sh` runs it for every image that has a
Swift application, before any artifact is published. Only the C-only
qualification image, which does not start the application, is exempt. The check
needs no declaration in the profile and has no switch.

The check compares the stride, as the entry does. `nm -S` shows the size of the
state symbol, which can be smaller: the stride rounds the size up to the
alignment, and the ELF does not record the alignment. The
`@EmbeddedApplication` macro therefore also emits the stride as a 4-byte
read-only constant, `__axoloty_state_stride`, and the check reads its value.

The build also fails when the image does not have exactly one state symbol and
exactly one stride constant. An empty `State` has no storage and no symbol, so
an application needs at least one stored byte in its `State` to build an image.

## What is not covered

- **The network-configured variant of a smoke profile.** The smoke build
  budgets describe the image without a network stack, and a profile says so with
  `budgets.networkStack: false`. `run-network-test.sh`, the agent test, and the
  other device runs build the same profile with real network configuration,
  which links Wi-Fi and TCP/IP and is larger (the Zenoh image is 1.1 MB against a
  738 KB budget). The report records that image with `enforcement.status`
  `not-applicable` and gates nothing; it is evidence for a device run, never a
  release artifact. `Tools/validate-release-manifest.py` accepts that report only
  on an unqualified manifest, for a profile whose budgets declare
  `networkStack: false`, and for an image whose configuration is network-configured
  (the plain image is still gated); a published or `--require-qualified` manifest
  cannot carry it. The sensor-node profiles budget the networked image and are
  gated in both states.
- **Configured qualification variants.** The C-only carrier scenario image is
  larger and is reported but not gated, following the static-storage policy
  receipt (`not-applicable`). This is a Zenoh qualification variant, not a
  qualified release artifact. A certificate for a qualified release cannot use
  the exemption; network-configured images are gated. Known limit: the
  validator cannot prove that a `not-applicable` report on an unqualified
  Zenoh manifest came from the C-only image. This does not affect certificates,
  because `--require-qualified` rejects the exemption.
- **Runtime budgets on the smoke profiles.** Minimum free heap and the
  main-stack remainder come from a device run and are not measured at build
  time. The smoke profiles declare none. Only the sensor-node profiles gate them.
- **Stack bounds.** The report does not bound stack use.
- **Performance.** No budget here constrains wire parse or codec time. The
  production configuration's effect on it, measured on the smoke corpus, is in
  [esp32c6-production-parse-time.md](evidence/esp32c6-production-parse-time.md).
  The smoke application does not run under the unmodified production
  configuration, and `sensor-node` has no timing corpus.

## Releases must carry a report

A release of a profile that declares `budgets.build` must carry a size report in
`resources`; the validator rejects `resources: null` for it. Only the four
certificates issued before the report existed are exempt, through a fixed list of
exact `<profile>/<version>` entries in `Tools/validate-release-manifest.py`.

## Reading a report

`size.json` has `enforcement.status` of `passed`, `failed`, `not-applicable`
(a configured variant), or `not-configured` (the profile declares no budgets).
Only `passed`, `not-applicable`, and `not-configured` can appear in a
published certificate; the manifest validator rejects `failed`.

## The production reference application

`Applications/sensor-node` is the production-shaped application: one sensor
object, a periodic reading, a Resolve for Discover, and a metrics line, with a
session loop that reconnects after the carrier goes away. The profiles
`esp32c6-sensor-node-mqtt` and `esp32c6-sensor-node-zenoh` build it with the
`production` configuration (`Platforms/esp32c6-idf/sdkconfig.production`).

### Measure the networked image

A build with no network header links no Wi-Fi or TCP/IP stack. Such an image is
331 KB (MQTT) or 440 KB (Zenoh) and is **not** the footprint of a working node.
This also holds for the smoke profiles: **the smoke harness budgets in the table
below describe images built without a network stack** and must not be read as
the cost of a node that can join a network.

A profile that selects `"configuration": "production"` reads its network settings
from flash ([network settings](network-settings.md)). Its image links the network
stack and holds no setting, so the size gate, the device runs and the release all use
the same file. The size report records `configuration.networkConfigured: true` and
`configuration.networkSettings: "flash"`. The device runners refuse any other image.

**The measurements below are older.** They come from images with compiled settings:
"placeholder" is an image built with documentation-range values, and "credentialed" is
one built with a real private header. The two have nearly the same size, but they are
different images. Settings of another length move the code behind them: two builds that
differed only in their settings differed in 556,115 of about 739,600 bytes
([#167](https://github.com/phynics/axoloty-embedded/issues/167)). A result from one
therefore says nothing exact about the other.

| Profile | Placeholder image | Real-credential image | Difference |
|---|---|---|---|
| `esp32c6-sensor-node-mqtt` | 840,128 B | 840,192 B | 64 B |
| `esp32c6-sensor-node-zenoh` | 737,360 B | 737,408 B | 48 B |

Static RAM and `.bss` have the same size. The budgets below leave 10 percent, far
more than this difference.

**Images with settings in flash.** Built on 2026-12-25 at `78ef3f3` with Core `v1.0.1`,
next to the placeholder images of main at `4d8024a`. Sizes in bytes. No budget changed.

| | MQTT before | MQTT after | MQTT budget | Zenoh before | Zenoh after | Zenoh budget |
|---|---|---|---|---|---|---|
| Image | 840,640 | 841,744 | 925,696 | 741,936 | 743,056 | 814,080 |
| Flash text | 651,378 | 652,174 | 716,800 | 585,156 | 585,954 | 642,048 |
| Static RAM | 141,120 | 141,288 | 155,648 | 139,288 | 139,456 | 153,600 |
| `.bss` | 36,011 | 36,179 | 39,936 | 34,675 | 34,843 | 38,912 |

Reading the settings costs about 1.1 KB of image and 168 B of static RAM. Two builds of
each profile in different folders gave the same file, and neither holds a test setting.
The free heap and stack of these images are not measured yet; that needs a board.

### Per-profile table

Core revision `78f485fcfdc0c8490c75066725bcd27100262128` (`v1.0.1`) for every row.
Sizes in bytes. Measured on one ESP32-C6, Embedded Swift 6.4, ESP-IDF 5.4. The sizes and the
runtime figures below come from the second board (MAC 40:4c:ca:ff:fe:4d:8c:e8), built and
run at firmware revision `633984f` (main after #149, the commit that all the `1.0.1-embedded.1`
evidence names), on 2026-11-02. The first board (MAC 40:4c:ca:ff:fe:4e:52:dc) ran the
other checks of the same requalification and is named by their records.

| | Smoke `esp32c6-mqtt` | Smoke `esp32c6-zenoh` | Sensor node MQTT | Sensor node Zenoh |
|---|---|---|---|---|
| Network stack linked | no | no | yes | yes |
| Configuration | default | default | `production` | `production` |
| sdkconfig SHA-256 | not recorded in the budget | not recorded in the budget | `3e14e6acd8df3ff2a35dd6d13aeba1a687787f388a71d0b85765e787e82378bc` | same |
| Image (build budget) | 741,376 | 742,400 | 925,696 | 814,080 |
| Flash text (build budget) | 555,008 | 548,864 | 716,800 | 642,048 |
| Static RAM (build budget) | 180,224 | 174,080 | 155,648 | 153,600 |
| `.bss` (build budget) | 82,944 | 76,800 | 39,936 | 38,912 |
| Image, measured (placeholder) | | | 840,624 | 739,568 |
| Flash text, measured (placeholder) | | | 651,368 | 582,792 |
| Static RAM, measured | | | 141,120 | 139,272 |
| `.bss`, measured | | | 36,011 | 34,659 |
| Minimum free heap, measured (normal, one outage) | | | 279,980, 278,288 | 277,120, 274,332 |
| Minimum free heap floor | | | 249,856 | 246,784 |
| Main stack remaining, measured (normal, one outage) | | | 7,292, 7,292 of 36,864 | 7,268, 7,268 of 36,864 |
| Main stack remaining floor | | | 6,144 | 6,144 |
| Recovery from a 20 s carrier outage | | | session ended 5.2 s after the stop; advertised again 2.2 s after the carrier returned | session ended 1.9 s after the stop; advertised again 0.8 s after the carrier returned |
| Six outages in one boot: slowest re-advertise; free heap after the first and the sixth | | | 2.7 s; 283,260 and 283,168 | 2.8 s; 280,516 and 279,868 |
| Firmware SHA-256 (credentialed image) | | | `662106fa90b730502fddb66b196e5788d9dad9bc8cb98dbb89dc7e2e040e4ac3` | `ed677dffa96f581a7933e072cb9ebfdcd0ed94ad13175a6108b3359adc330ad3` |

The smoke columns are build budgets set from the smoke images (see above), not
measurements of the production application. The sensor-node columns repeat the
`profile.json` budgets next to the measurement they came from.

Application state: the `State` of the application is 6,661 B (from `nm` on the
ELF, both profiles) with a stride of 6,664 B at Core v1.0.1. At Core v1.6.1 the
stride is 8,032 B. The entry and the build check compare the stride, so
`applicationStateBytes` is 8,192 (8 KiB).

### Stack: the 16 KB target was evaluated and is not met

[#63](https://github.com/phynics/axoloty-embedded/issues/63) asks for a main
stack of at most 16 KB for the production application. The measurement says the
node needs more. The main task stack is 36 KiB (36,864 B) in
`sdkconfig.production`, which leaves about 7 KB at the measured peak. Peak use by
stage, read by painting the stack (about 0.1 KB of error), on the device runs at
a 32 KiB stack:

| Stage | Peak used (Zenoh) | Peak used (MQTT) |
|---|---|---|
| Application `State` global initialization | 15,000 B | 5,200 B |
| `nvs`, Wi-Fi and network preparation | 22,900 B | 22,900 B |
| First inbound frame inside Core's `runtime.receive` | 29,400 B | 29,800 B |

Reaching 16 KB would need a change to Core's receive path and to the platform's
Wi-Fi bring-up. Neither belongs to this application. The target is evaluated and
not met; the budget is the measured value, not the target.

### Readings use the Channel family

The processor rejects a repeated Advertise of an announced object as a duplicate.
A reading is therefore a Channel publish, not a second Advertise.

### Recovery

Both transports reconnect after the router or broker is stopped for about 20 s
and restarted, without a device restart. The recovery runs show `sensor-node-session-ended`,
then `sensor-node-advertised` again, with readings continuing and no
`sensor-node-restart`. The carrier previously rejected a connect after a close
(Zenoh, MQTT), so the first recovery attempts failed; both transports now accept a
new session after a close. Network cleanup followed by network prepare in the same
boot works. The evidence is in `docs/evidence/<profile>-sensor-node-recovery.json`.

**Repeated outages.** The carrier was also taken down six times in one boot
(`SENSOR_OUTAGE_CYCLES=6`, 20 s each), past the old subscription capacity of 4 in
the MQTT carrier. The node ended its session, advertised again after every
outage with no device restart, and a second host observer completed a Discover
and read three readings after each return. In the Core 1.0.1 records at
firmware repository commit `4b867ba`, free heap after recovery fell from
280,516 to 279,868 B on Zenoh and from 283,260 to 283,168 B on MQTT. Six
cycles cannot tell us whether this decline continues. Minimum free heap was
270,100 B on Zenoh and 278,288 B on MQTT. The least remaining stack was
7,128 B and 7,292 B respectively. See [#168](https://github.com/phynics/axoloty-embedded/issues/168).
The MQTT carrier now
also resets its will, subscriptions and reconnect baseline on disconnect.
The run script refuses an image that does not read its settings from flash.

**Long Zenoh recovery check.** On the Core 1.8.0 preview, the ESP32-C6
recovered from all [100 ten-second carrier outages](https://github.com/phynics/axoloty-embedded/issues/168#issuecomment-8099549595)
without rebooting. Median free heap fell from 277,820 B after the first ten
recoveries to 271,956 B after the last ten. The minimum of 252,184 B still
passed the 246,784 B floor. Each new Zenoh executor leaked its launch block
and the event group used to join it. The ESP-IDF adapter now releases the
launch block on entry and deletes the completion semaphore after the join.

The [repeat run with the executor fix](https://github.com/phynics/axoloty-embedded/issues/168#issuecomment-8101158225)
also recovered 100 times in one boot on the preview. The first and last
ten recoveries had median free heap of 278,180 B and 278,156 B respectively,
a decline of 24 B. Free heap stayed at or above 259,436 B and the main
task reported at least 19,304 B of unused stack.

The [certificate check](releases.md#sensor-node-certificates) compares the
same two windows and limits the decline to 1,024 B. The medians reduce the
effect of network buffers still in flight at the time of a sample. A finite
run cannot rule out slower leaks.

### Other notes

- **F2.** zenoh-pico's `executor.c` reports `sleeping_idx` as possibly
  uninitialized at `-Os`. It is a false positive: the pop that writes it follows
  a non-empty peek. The component CMake keeps the warning and applies
  `-Wno-error=maybe-uninitialized` to that one file.
- **Specialization.** Each production ELF holds one specialization of the
  `StaticRuntime` hot path (`StaticRuntime<2, 512>`) and one of
  `ProtocolProcessor` (`ProtocolProcessor<2>`). Unspecialized generic entry
  points (`<A>`, `<A, B>`) exist beside them. No other capacity appears.
- **Reachability.** From the host used for these runs the board reached the router
  on TCP 1883 but not on 7447. The firewall rule was not read, so the cause is not
  known. An operator picks a port the board can reach.
- **Not covered.** The deferred independence exercises (#79) and the D8/D9
  exercises were not run. The runtime evidence above ran on images with compiled
  settings, so it does not count for the release image. The three required checks
  must run again on that image before a sensor-node profile can be certified
  ([releases](releases.md#sensor-node-certificates)).

## F6: carrier buffers sized from the application's capacities

Part of [#63](https://github.com/phynics/axoloty-embedded/issues/63). Before F6
each carrier held its frames at the largest bound it could ever carry (256-byte
topic, 2,048-byte payload), whatever the application declared. The sensor node
declares 128 and 512 in `Applications/sensor-node/app.json`.

### What changed

- `Tools/validate-composition.py` writes the application's `maxTopicLength` and
  `maxPayloadSize` once, as a C header, a Swift enum and a CMake file. The MQTT
  and Zenoh carriers size their C and Swift storage to them, and the zenoh-pico
  component derives `FRAG_MAX_SIZE` from them (payload + key + 1 KiB for headers,
  rounded up to a KiB: 4,096 for the smoke bounds, 2,048 for the sensor node).
  `BATCH_UNICAST_SIZE` is unchanged.
- A transport declares `limits` in `transport.json`; configure fails when an
  application capacity exceeds the ceiling. Transports name no application.
- The smoke profiles keep 256 and 2,048. Their images grow or stay: MQTT image
  671,632 to 671,952 B (flash text +168 B, rodata +144 B, from the added event
  classification); Zenoh unchanged at 670,560 B. Both pass their budgets unchanged.
- ESP-MQTT receive and send buffers are sized to the largest legal packet, so a
  legal frame arrives in one event. A message beyond the bounds, or split across
  events, is dropped at its first event, counted once
  (`axoloty_mqtt_oversized_frame_count`) and logged at WARN. The session and the
  frames behind it are unaffected. For Zenoh, a frame beyond the composed bounds
  is dropped in the sample guard before it is queued and counted
  in `framesOversized` at admission. Polling continues, and the session,
  subscriptions and subsequent frames are unaffected. A peer that sends oversized frames cannot force a reconnect.
- The metrics line carries `readingLastUs`, `readingMaxUs`, `frameLastUs` and
  `frameMaxUs`. They are reported, never budgeted.
- `Tests/embedded/run-largest-frame.sh` proves on a board that the carrier moves
  a payload of exactly 512 bytes and a topic of exactly 128 bytes, and drops one
  byte more of either without losing the next frame. Records:
  `docs/evidence/<profile>-sensor-node-largest-frame.json`. MQTT: both oversize
  frames dropped and counted (2), no session end. Zenoh: the two oversize frames are not
  delivered, the session does not end (0 session ends, 0 Advertises during the
  probe, one boot) and the node answers a short Discover afterwards. Both records
  were regenerated at `76a423d`. The current Zenoh check also requires an increase
  of exactly two in `framesOversized` and no increase in `framesDropped`.

### Before and after

Placeholder images with the network stack linked, same Core revision and
toolchain. Before is the figures recorded at the previous revision.

| | MQTT before | MQTT after | Zenoh before | Zenoh after |
|---|---|---|---|---|
| Image (placeholder) | 836,864 | 837,696 | 734,368 | 734,944 |
| Image (credentialed) | 836,928 | 837,760 | 734,416 | 734,992 |
| `.bss` | 50,339 | 36,003 | 35,675 | 34,651 |
| Static RAM | 155,448 | 141,112 | 140,288 | 139,264 |

MQTT `.bss` falls by 14,336 B: five event records (four queue slots and the
staging slot) each 1,664 B smaller, three topic/payload pairs (received, publish,
will) each 1,664 B smaller, and two subscription tables 512 B smaller each. Zenoh
`.bss` falls by 1,024 B: eight carrier slots hold a 128-byte key instead of 256.
Each Zenoh subscription's receive queue is also allocated on the heap at four
frames of key plus payload at the composed bounds, 6,656 B less per subscription
(derived from the source, not measured). The breakdown is from the source
constants and `nm`, and the totals match the measured `.bss`.

The sensor-node floors move with the new measurement: the MQTT minimum free heap
floor rises from 236,544 to 249,856 B (lowest measured 277,872 B across the
first pass, minus 10 percent, rounded down to the next KiB). The Zenoh floors and
the stack floors are unchanged by the same rule. The build budgets were recomputed
from the placeholder builds and equal the values in `profile.json`.

### What Core's fixed bound leaves unreduced

The Core-owned `ZenohFrameStorage` that the Swift carrier polls into is 256 bytes
of key and 2,048 bytes of payload whatever the composed bounds are. It is Core's
fixed inline storage and also holds the retained pending frame, so those 2,304 B
of `.bss` are not reduced here. This repository does not change Core.

### Timing

All figures are microseconds on the platform clock, read from the metrics line.
They are reported, not gated. The carrier publish time in both figures includes
the call into the network stack (lwIP, and for Zenoh the zenoh-pico session),
so it measures the node end to end, not the portable code alone. The frame
figure is the time from `runtime.receive` to the Resolve publish returning. A
normal run serves one Resolve, so its frame figure is a single sample; the
outage runs serve two and seven.

| Profile | Reading, last / max | Frame, last / max |
|---|---|---|
| `esp32c6-sensor-node-mqtt` | 3,489 / 5,260 (normal run); largest max over all runs 5,260 | 3,387 / 3,387 (normal run, one sample); largest max over all runs 4,008 |
| `esp32c6-sensor-node-zenoh` | 3,581 / 4,353 (normal run); largest max over all runs 4,353 | 4,034 / 4,034 (normal run, one sample); largest max over all runs 4,856 |

## V1 batch: firmware fixes and the budget reset

The v1 batch changed firmware (#129 Wi-Fi teardown order, #131 failed-entry report,
#133 Zenoh oversize handling), so the sensor-node evidence and the budgets were
measured again at `76a423d` under the policy above. Placeholder images, same Core
revision (`087bd9bb1bfb`) and toolchain as F6:

| | MQTT F6 | MQTT v1 | Zenoh F6 | Zenoh v1 |
|---|---|---|---|---|
| Image (placeholder) | 837,696 | 840,128 | 734,944 | 737,360 |
| Flash text | 648,956 | 650,894 | 578,690 | 580,610 |
| Static RAM | 141,112 | 141,120 | 139,264 | 139,272 |
| `.bss` | 36,003 | 36,011 | 34,651 | 34,659 |

Each image grew by about 2.4 KB (flash text about 1.9 KB); the growth is not broken
down by change. Budgets that moved: MQTT image 921,600 to 924,672 and flash text
714,752 to 716,800; Zenoh image 808,960 to 812,032, flash text 636,928 to 638,976
and the minimum free heap floor 240,640 to 244,736 (the lowest measured value across
the normal and one-outage runs, 272,784 B, minus 10 percent, rounded down to a KiB).
Static RAM and `.bss` budgets, the MQTT heap floor and both stack floors came out
unchanged.
All eight runs (normal, one outage, six outages and largest-frame, both profiles)
passed on the first attempt.

### Evidence notes

- The runtime, recovery, six-outage and largest-frame records for both profiles
  come from one board, the second board (MAC 40:4c:ca:ff:fe:4d:8c:e8), built at
  the firmware commit named above, and every record carries the SHA-256 of the
  image it ran (see the table). One pass produced the records, and the budgets
  were reset from it under the policy above. No run failed.
- Five earlier runs failed before any of this. All five stopped at the carrier
  `connect` stage: the board joined Wi-Fi and answered ping but its TCP
  connection to the host on port 1883 timed out, and no SYN reached the host.
  The likely cause is a host firewall reload that removed the rule allowing
  inbound 1883; the rule set was not readable without root, so this is an
  inference. The runs were Zenoh normal, one outage, six outages and
  largest-frame, and MQTT normal. They were rerun unchanged once the port
  opened again, and none of them wrote a record.
- The development container image was missing from the local store and was
  pulled again from `ghcr.io/phynics/axoloty-embedded-dev:swift-6.4`, digest
  `sha256:95649588463be1f62c2453761c11e191ad29faf839aeaae4c58a317d5f930688`.

## Core v1.0.1 reset

Relocking to Core `v1.0.1` (`78f485fcfdc0c8490c75066725bcd27100262128`, issue
[#73](https://github.com/phynics/axoloty-embedded/issues/73)) means measuring again
and resetting the budgets under the policy above. Measured at firmware revision
`71cd8fb` on 2026-11-02, same toolchain as before (Embedded Swift 6.4, ESP-IDF 5.4), on
the second board (MAC 40:4c:ca:ff:fe:4d:8c:e8). Images are the placeholder (smoke: no
network stack) builds; the runtime figures come from the credentialed sensor-node
images, one normal run and one run with a 20 s outage each.

| | Smoke MQTT | Smoke Zenoh | Sensor node MQTT | Sensor node Zenoh |
|---|---|---|---|---|
| Image, measured (earlier figure) | 673,296 (671,952) | 674,704 (670,560) | 840,624 (840,128) | 739,568 (737,360) |
| Flash text, measured | 504,510 | 498,932 | 651,368 | 582,792 |
| Static RAM, measured | 163,756 | 157,628 | 141,120 | 139,272 |
| `.bss`, measured | 74,803 | 69,323 | 36,011 | 34,659 |
| Image budget | 741,376 | 742,400 | 925,696 | 814,080 |
| Flash text budget | 555,008 | 548,864 | 716,800 | 642,048 |
| Static RAM budget | 180,224 | 174,080 | 155,648 | 153,600 |
| `.bss` budget | 82,944 | 76,800 | 39,936 | 38,912 |
| Minimum free heap, measured (normal, one outage) | | | 279,684, 278,288 | 275,288, 276,724 |
| Minimum free heap floor | | | 249,856 | 246,784 |
| Stack remaining, measured (normal, one outage) | | | 7,292, 7,292 | 7,268, 7,268 |
| Stack remaining floor | | | 6,144 | 6,144 |

The earlier figures are the ones recorded above: F6 for the smoke images, the v1 batch
for the sensor nodes. Against them the images grew by 1.3 KB (smoke MQTT), 4.1 KB (smoke
Zenoh), 0.5 KB (sensor MQTT) and 2.2 KB (sensor Zenoh). The growth spans the Core
`v0.10.0` to `v1.0.1` move and the firmware changes in between, and it is not broken down
by change. Static RAM and `.bss` budgets are unchanged for every profile because the
measured values still round to the same KiB. The Zenoh heap floor rises from 244,736
to 246,784 B (lowest measured 275,288 B, minus 10 percent, rounded down to a KiB); the
MQTT heap floor and both stack floors come out unchanged. The sensor-node evidence
was rerun at `633984f`, the commit that carries these budgets: normal, one outage, six
outages and largest frame for both profiles, 8 of 8 passed against the new budgets and
floors, and the per-profile table above carries those figures. Re-measuring the heap
floors from the `633984f` runs (lowest of the normal and one-outage runs: MQTT 278,288 B,
Zenoh 274,332 B) gives the same floors as above. The first Zenoh normal run of the rerun
failed before the board ran firmware (the host observer could not open a Zenoh session)
and the same run passed on the next attempt; both are listed in the
description of the requalification pull request for
[#73](https://github.com/phynics/axoloty-embedded/issues/73).

## The `esp32c6-mqtt` smoke image baseline

Closes the data request of [#120](https://github.com/phynics/axoloty-embedded/issues/120).
`esp32c6-mqtt` still speaks `coaty/3` JSON, so the smoke image is the image the issue
describes. The figures are for the released smoke image, not the production application,
and they are smoke-harness figures, not budgets.

| | |
|---|---|
| Firmware revision | `633984ffbeace88d877d4f3f06f2d07c8fed96d2` |
| Core revision | `78f485fcfdc0c8490c75066725bcd27100262128` (`v1.0.1`) |
| Image SHA-256 | `faef77664343de7bf5710a7fec4d5d81f186f1084b3e96064f966c4a081bd018` |
| Board | 40:4c:ca:ff:fe:4d:8c:e8 |
| Smoke result | 312/312 passed (`docs/evidence/esp32c6-mqtt-embedded-swift-smoke-v2.json`) |
| Image | 673,296 B |
| Flash text | 504,510 B |
| Flash read-only data | 79,736 B |
| Static RAM (instruction RAM, initialized data, zeroed data) | 163,756 B |
| `.bss` | 74,803 B |
| Free internal heap at completion | 228,204 B |
| Minimum free internal heap | 226,148 B |
| Largest free internal block | 200,704 B |
| Main stack remaining (minimum, `uxTaskGetStackHighWaterMark`) | 3,140 B of 131,072 B |

The build figures are the `resources` report in
`releases/esp32c6-mqtt/1.0.1-embedded.1.json`. The runtime figures are the `metrics` of the
`completion` record of the smoke run on 2026-11-02, read from its serial log (kept in the
run's scratch directory, not tracked). The record, verbatim:

```json
{"schemaVersion":2,"runId":"embedded-swift-smoke-v2","sequence":314,"caseId":"completion","operation":"complete","stage":"completion","status":"completed","checksum":3364883532,"counts":{"passed":312,"failed":0},"finalChecksum":3364883532,"metrics":{"freeInternalHeap":228204,"minimumFreeInternalHeap":226148,"largestInternalBlock":200704,"mainStackHighWater":3140,"mainStackSize":131072,"resetReason":11,"hotPathAllocations":0,"topicParseP50ns":9687,"topicParseP95ns":9687,"readerP50ns":117230,"readerP95ns":117230,"dtoDecodeP50ns":142554,"dtoDecodeP95ns":142555,"dtoEncodeP50ns":184924,"dtoEncodeP95ns":184943,"combinedP50ns":166544,"combinedP95ns":166565,"borrowedP50ns":10298,"borrowedP95ns":10298}}
```

The smoke application runs with the 128 KiB main stack of `sdkconfig.defaults`; the
production configuration uses 36 KiB. The parse timings are in
[esp32c6-wire-parse-time.md](evidence/esp32c6-wire-parse-time.md).

## Sizes after Core v1.0.1

[The Core upgrade](https://github.com/phynics/axoloty-embedded/issues/178)
moves firmware from 1.0.1 to the 1.8.0 commit. The smoke profiles now use
ESP-IDF's size optimization (`-Os`) for C, as the production profiles already
did. Smoke logging, assertions and heap tracing remain enabled.

The table is an intermediate measurement at Core v1.6.1
(`26f1b920a56cab5d8a6265bbe08b55fd4113e765`) with zenoh-pico 1.10.0. These are local
builds in the development container, not release artifacts: the smoke images at
firmware revision `47e1dee`, the sensor-node images (placeholder network header) at
`f4dfe5b`. The Core v1.0.1 figure is in parentheses. Sizes in bytes.

| | Smoke MQTT | Smoke Zenoh | Sensor node MQTT | Sensor node Zenoh |
|---|---|---|---|---|
| Image | 721,904 (673,296) | 722,112 (674,704) | 865,776 (840,624) | 769,792 (739,568) |
| Flash text | 553,138 (504,510) | 546,120 (498,932) | 676,734 (651,368) | 612,712 (582,792) |
| Static RAM | 164,716 (163,756) | 158,604 (157,628) | 142,312 (141,120) | 140,664 (139,272) |
| `.bss` | 75,763 (74,803) | 70,299 (69,323) | 37,379 (36,011) | 36,051 (34,659) |
| Flash text left in the budget | 1,870 | 2,744 | 40,066 | 29,336 |

All four pass their budgets, and no budget changed. The smoke images have almost no
flash text left: the next change can exceed the limit.

**Not measured after Core v1.0.1:** the minimum free heap, the main stack remaining and
every timing. They need a device run. The runtime floors in `profile.json` and every
heap, stack and timing figure in this document are from Core v1.0.1 or older. The
`basis` strings in `profile.json` name Core v1.0.1 and stay, because the limits come
from it.
