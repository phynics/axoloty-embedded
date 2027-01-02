# Tracked router recovery on 2 January 2027

The [tracked rig](../sensor-trial.md) passed all 100 consecutive router
outages on one unleased ESP32-C6 rev 0.0. A kept one watch on one sensor
boot. Each outage had a fresh B. Both observers applied a matching reply
and three advancing readings within 90 seconds of router startup. A kept
advancing through 120 seconds on every cycle.

This is an engineering baseline for session teardown. The sensor ended
service and announced itself again on every cycle. The series excludes
the earlier pilots and Wi-Fi cut. It tested neither power loss nor
recovery with the carrier session held open.

## Replay the series

The [normalized trace](sensor-trial-237-series.json.gz) has SHA-256
`543a49e1ce0eca0e25ad32db741c3ea99777409ec6e3364cc00299cd132b3c71`.
Run the full router verdict from the repository root.

```bash
heavy node Tests/embedded/sensor-trial/run.mjs replay docs/evidence/sensor-trial-237-series.json.gz
```

The trace contains the per-cycle observer events, serial milestones,
accepted readings and relay captures. The [qualification replay](../sensor-trial.md#qualify-the-zenoh-sensor)
also needs the private subscriber journal, build proof, tools and board
records. The public trace alone cannot qualify an image.

## Configuration

- Embedded `eff9ce892bb0df90f3cd3a58f760d215af01ab3f` and Core 1.10.0
  `0c266148ae4ae7198eb2b3082302f9620b088292` on the device and host.
- One Linux host, an isolated access point, the USB clock probe and one
  router. Swift 6.4.4, ESP-IDF 5.4, Node 24.22.3, zenoh-pico, zenoh-c
  and zenohd 1.10.2.
- `esp32c6-sensor-node-zenoh`, `axoloty/1` CBOR, 512 payload bytes,
  128 route bytes and four receive slots. The build used
  `AXOLOTY_SENSOR_PROBES=1` with synchronous publishing and experimental
  publishing off. The application SHA-256 was
  `11098aeef9459e2a7c75b7f644adb4b226cbaba99ada8ca84bf6e55f7637f861`.

## Timing and delivery

The router was down for 10,001 to 10,004 ms. Forwarding resumed 10 to
172 ms after startup. The deadline included that delay. USB clock alignment
allowed 1,000 ppm of relative drift. The largest uncertainty was ±3 ms.

A reported one stale transition per cut, 6,002 to 6,055 ms after its last
advancing receipt. A also reported one interruption per cut. The interval
from the last advancing receipt to router startup was 10,129 to 10,779 ms.
Both observers took longest on cycle 80. A recovered in 11,357 ms and B
in 11,360 ms.

| Measurement | Count |
| --- | ---: |
| Admitted Discover requests from A and B | 406 and 210 |
| Requests with a relay capture and an independent subscriber sample | 616 |
| Matching replies applied by A and B | 302 and 100 |
| Requests without a matching reply | 214 |
| Reading attempts | 6,454 |
| Locally accepted readings | 6,354 |
| Failed reading attempts | 100 |
| Distinct readings seen by A | 6,253 |

A missed 101 locally accepted readings. The captures do not establish
the cause of each gap. No recovery failure called for a queue notification
under [#165](https://github.com/phynics/axoloty-embedded/issues/165).

## Polling and recovery

The [resource reader](../../Tests/sensor-probes/README.md) processed 1,588
probe records on one boot. Of 299 connection attempts, 101 reached service
and 198 ended before service. The table counts consecutive poll entries
within a serving session, including time blocked in calls and logging.
The fault schedule determines the labels. Recovered windows start after
the gate opens, even if the observers still need to catch up.

| Poll window | Windows | Entry pairs | Largest gap (µs) |
| --- | ---: | ---: | ---: |
| Before first stop | 1 | 795 | 23,727 |
| Wholly inside an outage | 0 | 0 | Unknown |
| Crossing a boundary or its uncertainty interval | 100 | 38,697 | 139,442 |
| After gate release | 1,289 | 1,209,625 | 140,162 |

Every measured healthy and recovered gap stayed below one second.
The mixed windows do not establish a fault-only maximum. On the 100
service exits the final poll to exit took 23,013 to 25,260 µs. Exit to
the next service start took 6,832,584 to 13,497,012 µs, including cleanup
and failed attempts. Across all 298 completed attempts, cleanup took
8,031 to 298,338 µs. The last session was still serving at capture end.
Its last probe covered reading attempt 6,450. Four further attempts
appear in the journal without a final probe snapshot.

## Queue and observer state

The sensor admitted and received 402 frames. Through the last queue read,
the boot counters recorded zero full-queue drops, oversize refusals and
conversion failures. No completed session reported an abandoned frame.
Every sampled queue had zero frames, key bytes and total bytes left.
The admission peaks were at most one frame, 104 key bytes and 138 bytes
including payload. The [lock-free hook](../sensor-trial.md#probe-build-and-queue-concurrency)
counts reservations and can include a frame released during measurement.
These bounds cannot establish a reduction from the serialized #204 run.

Each observer peaked at one observed key, one outstanding request, 125
delivered envelope bytes, 104 outbound route bytes and 34 outbound payload
bytes. At settlement A retained one active object with no pending request,
B had closed and the sensor queue was empty. A pre-close sample can still
show a pending request for B. Neither observer reported a receive drop or
an oversized sample. Core did not expose retained key counts, unread
changes or unread bytes. Their peaks and residuals remain unknown.

## Memory and activity

| Measurement | Observed bytes | Limit in bytes |
| --- | ---: | ---: |
| Image | 777,072 | ≤ 814,080 |
| Flash text | 616,286 | ≤ 642,048 |
| Static RAM | 143,288 | ≤ 153,600 |
| DRAM BSS | 36,331 | ≤ 38,912 |
| Application state | 8,032 | ≤ 8,192 |
| Minimum free heap | 252,160 | ≥ 246,784 |
| Main task stack remaining | 13,560 | ≥ 6,144 |
| Median heap decline, cycles 1–10 to 91–100 | 22 | ≤ 1,024 |

The smallest sampled largest free block was 237,568 bytes. The smallest
observed Zenoh executor stack margin was 3,288 bytes. Samples can miss
teardown. The longest partial probe report took 84,324 µs including
serial output up to the timing field. That excludes the line ending,
kernel hooks, poll timestamps and separate pre-teardown snapshot.
There was no matched run with probes off to measure total overhead.

| Rate per covered second | Mixed | Recovered |
| --- | ---: | ---: |
| Delay returns | 96.46 | 98.12 |
| Main task ready-list insertions | 96.46 | 98.12 |
| Executor ready-list insertions | 83.12 | 18.10 |
| Executor spins | 1,389.45 | 19.41 |
| Main task runtime (µs) | 38,581 | 21,169 |
| Executor runtime (µs) | 20,521 | 1,790 |

Rates use each counter's covered intervals within a task lifetime.
Scheduler-attributed time can include interrupts. Ready-list insertions
do not establish physical wakeups. Idle, saturation, MQTT and the matched
control remain separate work under [#186](https://github.com/phynics/axoloty-embedded/issues/186).

## Verification and scope

The rig restored the original flash, checked all 2,097,152 bytes against
the backup and deleted the saved image after the match. Lab cleanup passed.
The private replay verified the journal, the 616 requests and the build
proof against a clean checkout of the measured revision.

- Capture bundle SHA-256
  `20d0cbcbaa111d86850fdeb5e1fe7d96c514c4629b31083cb3e1dca5720a7299`
- Subscriber and probe journal SHA-256
  `244494d022b5415afb841e417a864d35d41b9d2df53ce9b5bbc070a9857c2b00`

The [#202 host comparison](../sensor-watch-ordered-reader.md) needed one
application recovery timer on Core 1.10.0. Timed reads on the separate Core
preview removed it. The board trial did not test that preview.

This run predates [#246](https://github.com/phynics/axoloty-embedded/pull/246).
A later candidate needs its own matching replay and release-image check.
The [earlier Wi-Fi result](../sensor-trial.md#status-of-204) belongs to
`a15dabe`. Power recovery remains unverified.
