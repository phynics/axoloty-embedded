# Zenoh recovery under load

The [#107](https://github.com/phynics/axoloty-embedded/issues/107) check uses
a private C qualification image of `esp32c6-zenoh`. It exercises the same
bounded facade, Wi-Fi bootstrap and pinned client as the smoke firmware.
It does not run the Swift exchange or the production sensor application.
The separate forced-drop and router-restart checks still apply.

## Observed recovery on ESP32-C6

[Integration run](https://github.com/phynics/axoloty-embedded/issues/107#issuecomment-8105892378)
on board A (base MAC `40:4C:CA:4D:8C:E8`), firmware `38748c17`, Core
`5af91d0b`, Zenoh 1.10.2. All ten checks used the same private carrier
image, SHA-256 `bdc942d4956e2259ef077d010889552c3b2e67ad0664477f1878ab18b5ead881`.
The [two-second repeat](https://github.com/phynics/axoloty-embedded/issues/107#issuecomment-8105933025)
used a fresh relay after the first run detected a second connection left
over from the previous boot. The table reports one passing window per
condition, including its baseline and recovery traffic.

| Condition | Offered | Delivered | Relay drops | Publish errors | Unaccounted | First fresh echo (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| `wifi-unforced` | 3972 | 44 | 0 | 3928 | 0 | 7282 |
| `blackhole-2s` | 124 | 40 | 84 | 0 | 0 | 303 |
| `blackhole-8s` | 356 | 44 | 312 | 0 | 0 | 238 |
| `blackhole-15s` | 764 | 44 | 584 | 133 | 3 | 3707 |
| `blackhole-30s` | 1352 | 52 | 1164 | 135 | 1 | 3881 |
| `blackhole-90s` | 3664 | 48 | 3480 | 132 | 4 | 3652 |
| `loss-1pct` | 824 | 816 | 8 | 0 | 0 | 188 |
| `loss-5pct` | 824 | 787 | 37 | 0 | 0 | 314 |
| `loss-10pct` | 820 | 740 | 80 | 0 | 0 | 278 |
| `mid-exchange` | 232 | 56 | 0 | 174 | 2 | 2878 |

With the AP off for 90 seconds the station made 20 retries, reacquired
an address and recovered in the same boot. The router recorded no lease
expiry in the two shorter blackholes and one in each blackhole of 15 s or
longer. The longest gap between burst reports during impairment and
recovery was 128 ms.

At 10% batch loss, all 80 confirmed drops had returned success locally.
Up to four accepted requests per window remained unaccounted for after
the drain. These observations cannot establish a worst-case latency or
loss bound on other networks. The certificate requires a new run at its
own firmware revision.

## Running the bench

Use a dedicated access point and one board. Keep the router, relay, frame
observer and serial monitor on a host that stays up when the AP disappears.
Start from the repository root in the firmware development environment.
Set `AXOLOTY_WIFI_SSID`, `AXOLOTY_WIFI_PASSWORD`, `AXOLOTY_DEVICE_PORT` and
`AXOLOTY_ZENOH_HOST` privately. The host is the relay's Wi-Fi address.
The Unix socket needs a short path in a private directory. Keep the build
and logs private. The image contains the network configuration.

```bash
set -e
bench=$(mktemp -d)
export AXOLOTY_ZENOH_PORT=7448 EMBEDDED_PROOF_ROOT="$bench/load"
export AXOLOTY_ROUTER_LOG="$bench/router.log"
socket="$bench/relay.sock"
router=$(Tests/embedded/provision-zenohd.sh "$bench/router")
client=$(Tests/embedded/provision-zenoh-c.sh "$bench/host")
heavy clang Tests/embedded/zenoh-frame-io.c -I"$client/include" -L"$client/lib" \
  -Wl,-rpath,"$client/lib" -lzenohc -o "$bench/frame-io"
heavy sh Tests/embedded/build-recovery-load.sh

(cd "$router" && RUST_LOG=zenoh_transport=debug,zenoh_link_tcp=debug,zenohd=info \
  exec ./zenohd -l tcp/127.0.0.1:7447 --no-multicast-scouting) >"$AXOLOTY_ROUTER_LOG" 2>&1 &
router_pid=$!
python3 Tests/embedded/tcp-relay.py --zenoh --listen "$AXOLOTY_ZENOH_HOST:$AXOLOTY_ZENOH_PORT" \
  --target 127.0.0.1:7447 --control "$socket" --log "$bench/relay.jsonl" &
relay_pid=$!
trap 'kill "$relay_pid" "$router_pid" 2>/dev/null || true' EXIT

repo_root=$PWD
device_runner_name=recovery-load
. Tests/embedded/device-common.sh
load_esptool
write_device_manifest "$AXOLOTY_DEVICE_PORT" "$EMBEDDED_PROOF_ROOT/working-evidence"
run_load_case() {
  heavy node Tests/embedded/run-recovery-load.mjs "$AXOLOTY_DEVICE_PORT" \
    "$EMBEDDED_PROOF_ROOT" "$bench/frame-io" "$esptool" "$socket" tcp/127.0.0.1:7447 "$1"
}
run_load_case wifi-unforced
run_load_case sweep
```

Before the Wi-Fi run, export `AXOLOTY_AP_DOWN_COMMAND` and
`AXOLOTY_AP_UP_COMMAND`. These trusted shell commands must disable and
restore **only the dedicated AP** and return on completion. The runner
attempts restoration on error. Do not substitute a relay cut for an AP
outage. The runner never calls the firmware's forced reconnect operation.
Use a separate relay per board. After flashing, the runner leaves the board
in its bootloader for up to 20 seconds while the previous connection closes.
A run requires an idle relay before boot and exactly one connection at the
start of each measurement. To use the relay with the sensor runner,
omit `--zenoh` and use `python3 Tests/embedded/tcp-relay.py --control "$socket" down`
and the corresponding `up` as the two outage commands. A down relay closes
existing streams and immediately closes new connections. Put the host
observer on the router side of the relay.

## Diagnose long gaps

For [#107](https://github.com/phynics/axoloty-embedded/issues/107), run the
recipe in a fresh bench directory with `export AXOLOTY_LOAD_TIMING=1` set
before both the build and the runner. Start with `wifi-unforced`. Rebuild
older fixtures to generate `recovery-load-build.json`. The runner checks
the mode and image digest before flashing and checks the boot marker
again on startup. A timing run writes private
`diagnostic-<check>.json` and `timing.json` files in the run directory.
It cannot qualify the release or clear a previous failed check.

### Isolate TCP backpressure

On Linux, keep the AP up and repeat the timing recipe with a fresh relay.
Add `--backpressure` alongside `--zenoh` in the relay command. Run only
`run_load_case pressure-9s` on that relay. The runner checks the relay
and timing flags before flashing. This case stays outside the sweep.

The relay requests a 1,024-byte TCP receive buffer before accepting the
board. It stops reading the device stream for nine seconds while leaving
the router side running. A blackhole keeps reading and discards batches,
so the sender can continue to receive TCP acknowledgements. The pressure
case requires the same connection through recovery, no Wi-Fi retry,
and unread bytes in the socket at resume. Inspect `trace.before.receiveBuffer`
and `trace.after.queued` in `pressure-9s.json` for the actual Linux values.
Queued bytes alone cannot prove the device blocked. Match the longest
report gap to individual publish durations and check the fresh replies.
This control cannot establish what happened during a past AP outage.

### Synchronous send diagnostic

**Keep the default policy unchanged.** A socket timeout limited the observed
blocking call but left a partial batch on an apparently open stream. A sender
that keeps the session through recovery must treat possible partial submission
as indeterminate and retire the stream before any further writes, including
keep-alives and teardown. A reconnect needs a fresh stream. Do not replay a
non-idempotent operation without deduplication. Changing the default needs a
separate adoption decision and fresh device qualification.

Run the Linux x86-64 diagnostic in the locked development environment.

```bash
heavy Tests/embedded/run-zenoh-contract-suite.sh --pressure-only
```

The runner uses the actual synchronous facade, pinned encoder, executor,
TCP adapter and zenohd through a fresh `--zenoh --backpressure` relay for
each case. It requests a small send buffer and offers a 512-byte payload
every 66,667 µs until failure or the end of the pause. The wrapper observes
the calling thread's real `send` result without changing it. The third case
resumes at the first failure to inspect the stream before a later keep-alive
can cause a reconnect. Linux `SO_COOKIE` distinguishes a replacement socket
even if its descriptor number is reused.

One loopback run on the [#238](https://github.com/phynics/axoloty-embedded/issues/238)
branch based on `eff9ce8`, locked Core `0c266148`, zenoh-pico `6a881c21` and
zenohd 1.10.2 used a 4,608 B send buffer and a 2,304 B receive buffer. Each
pause ended with 575 B unread. All three clients made eight attempts.

| Send timeout | Relay pause | Longest publish | Last send | State at return | 500 ms after the client saw resume |
|---|---:|---:|---:|---|---|
| Off | 9,002 ms | 15,588.372 ms | 548/548 B | Open, success | Same socket, probe and publish succeeded |
| 250 ms | 9,001 ms | 255.098 ms | 195/548 B | Open, TX error | New socket, probe and publish succeeded |
| 250 ms | 720 ms | 250.864 ms | 195/548 B | Open, TX error | Same socket, probe counted one router and the next publish wrote 545/548 B |

The relay refused two reconnect attempts during the long timeout case.
The early resume shows why counting a router cannot prove the stream is
usable. The new bytes can complete the old length-prefixed batch with
unrelated data. The pinned [stream writer](https://github.com/eclipse-zenoh/zenoh-pico/blob/6a881c21dad1f778d0529eb9f297bea339016526/src/link/link.c#L205-L230)
returns an error on a short write and leaves the link in place. This test
makes no claim about remote delivery. Buffer sizes, partial counts and TCP
window recovery vary by host. A zero-byte timeout alone cannot establish
partial-frame behavior. Record the actual byte counts.

The 50 ms transport lock wait, blocking TX mutex, scheduler delay, and
possible multiple sends for a fragmented publication prevent interpreting
`SO_SNDTIMEO` as a deadline on the whole call. The probe option also affects
handshake writes, control traffic and replacement sockets. Linux timings
cannot establish a bound on ESP-IDF/lwIP or on sensor poll gaps.

### Sensor bench for #238

**Executed on 2 January 2027.** With the 250 ms send timeout the poll gaps while serving stayed near
134 ms, but the failing publish still blocked for up to 739 ms and ended
the session. Serving returned 20.7 s and 21.7 s after that failure. Without
the timeout the session survived and one publish per run blocked for about 7.3 s.
Keep the default policy unchanged. The timeout stays a probe option. Revisit
it only together with stream retirement in
[#239](https://github.com/phynics/axoloty-embedded/issues/239) and a
separate adoption decision.

Two runs per arm on one ESP32-C6 (base MAC `40:4C:CA:4E:52:DC`), firmware
`2019974`, Core `0c266148`, zenoh-pico and zenohd 1.10.2. Arm 0 (timeout off)
is image `12a3b200…090d1714` (777,136 B) and arm 1 (250 ms timeout) is
`bd363f77…c07c4a2b` (777,184 B). The order was off a, on a, off b, on b.
Each run had a fresh relay, router and boot. The AP stayed up. The relay
paused for 9.0 s with a 2,304 B receive buffer and held 1,072 B unread at resume
in both a runs and 845 B in both b runs.

| Measurement | Off, run a | Off, run b | 250 ms, run a | 250 ms, run b |
|---|---:|---:|---:|---:|
| Longest publish call | 7,320.7 ms | 7,353.9 ms | 738.8 ms | 354.2 ms |
| Result of that call | Accepted | Accepted | Failed | Failed |
| Longest poll gap | 7,349.1 ms | 7,380.9 ms | 133.9 ms | 132.7 ms |
| Session ends | 0 | 0 | 4 | 4 |
| Failed publish to serving again | n/a | n/a | 20.7 s | 21.7 s |
| Discover answered under pressure | 42/135 | 41/135 | 2/135 | 2/135 |
| Discover answered in recovery | 369/375 | 370/375 | 162/375 | 151/375 |
| Subscriber frames dropped | 99 | 99 | 7 | 1 |
| Minimum free heap | 256,076 B | 259,012 B | 261,172 B | 263,288 B |
| Worker stack remaining | 3,380 B | 3,304 B | 3,304 B | 3,296 B |

Main stack remaining was 13,560 B in all four runs. No run reset or faulted.
Every serial capture ends on a complete record. Each capture stopped while
the last session was still serving, so that session has no end record and
its tail is unmeasured. The longest poll gap covers gaps between polls. It
excludes the failed call that ended the first session of each timeout run,
where the last poll preceded the session exit by 744.7 ms and 360.0 ms.

- **Timeout off.** The stream and the session survived. In each run one Resolve publish
  blocked for the time in the table and returned success. No other call
  exceeded 200 ms. Both runs fail the 1,000 ms criterion. This reproduces
  the 7,359.9 ms gap of [#219](https://github.com/phynics/axoloty-embedded/issues/219).
- **Timeout on.** In each run one Resolve publish failed after 739 ms and 354 ms, so
  250 ms is no deadline on the call. The application ended the session on
  that failure. Three further sessions ended at connect before the fifth
  served.
- **Old stream.** The relay saw the original stream end 10.0 s after resume
  in both timeout runs, and it accepted the replacement 14.1 s and 14.8 s
  after resume. The router log shows a transport close without a read error
  at that time, consistent with lease expiry. The bench did not see the
  device close that stream earlier.
- **Limits.** The `--backpressure` relay accepts one stream, so it refused
  three reconnects per timeout run while the old stream lasted. That
  lengthens recovery in this bench. The probe image does not record bytes
  written, so these runs cannot confirm a partial frame on the device. The
  Linux diagnostic above remains the only byte-level evidence. Answered
  counts are distinct requests at the observer and do not separate late
  replies from fresh ones.

The board's 2 MiB flash was restored and verified afterwards. The raw
serial logs, relay and router logs and images remain private with the bench
owner.

To repeat the run, build both engineering images.
Use the [sensor probe setup](../Tests/sensor-probes/README.md) with a fresh
build directory for each arm. Keep experimental publishing off. In the
container pass the environment variables through to the build.

```bash
set -e
bench=$(mktemp -d)
export AXOLOTY_SENSOR_PROBES=1 AXOLOTY_EXPERIMENTAL_PUBLISHING=off
for timeout in 0 1; do
    root="$bench/sensor-$timeout"
    AXOLOTY_PROBE_SEND_TIMEOUT=$timeout EMBEDDED_PROOF_ROOT="$root" \
        heavy Profiles/esp32c6-sensor-node-zenoh/build.sh
    grep -q 'tcp_deadline.c' "$root/build/compile_commands.json"
    if grep -q -- '-DAXOLOTY_PROBE_SEND_TIMEOUT=1' "$root/build/compile_commands.json"; then
        test "$timeout" = 1
    else
        test "$timeout" = 0
    fi
    sha256sum "$root/build/axoloty-swift.bin"
done
```

Confirm the definition appears only for arm 1. It sets a 250 ms send
timeout on each TCP open. Use the router, line client and Linux relay setup
from [Running the bench](#running-the-bench), with `--zenoh --backpressure`.
Skip the C load build and its flash runner. Provision the sensor's
[network settings](network-settings.md) for the relay. Use one dedicated
board, a fresh relay, router and boot and a separate serial log per run. Keep
the AP up. Once the sensor is serving and the relay shows one live client,
run the following against the router directly, twice per arm with new logs.

```bash
heavy node Tests/sensor-probes/pressure.mjs "$bench/frame-io" \
    tcp/127.0.0.1:7447 "$socket" > "$bench/$run.jsonl"
```

Set `run` to a unique label first. The driver offers 15 Discover requests/s
for 5 s of baseline, 9 s of pressure and 25 s of recovery. It counts distinct
requests answered by the end of a further 2 s drain and logs reading arrival
times. These are local offers. Arrival alone cannot distinguish a queued
reading from a fresh one. Check the relay pause and unread bytes, stream
closures, refusals and router log. A missing queue count or a changed stream
precludes a same-stream comparison. Retain failed attempts.

Keep the unit ID, revision, image hash, pins, build flags and serial logs.
Compare `returnUs - sendUs` on every publish and reading with `maxGapUs`,
`lastPollToExitUs`, `endUs - exitUs`, session ends, queue drops, heap and
stack minima. Track time to serving again separately. A failed send can
end the session before another poll. Keep the 1,000 ms criterion and report
any missing tail. No result from this diagnostic qualifies a release.

### Read the timings

Find the two reports around a gap in `serial.log`. Match their first request
numbers to `intervals` in `timing.json`. Compare elapsed microseconds on each
clock. The clock origins differ.

- Each device interval includes the current four publish calls and the
  preceding burst's report, polls, other output, flush and delay. The first
  report has no previous interval. Retry calls run on a separate task and
  can overlap these measurements. Only the first 32 completed calls are
  retained. Check `missingRetries` before drawing conclusions.
- A large `readPause` points to a gap between host reads. `readCall` measures
  the read itself and `readToLedger` includes line handling after that read.
  Buffering can also affect the difference between host and device intervals.
  The qualification check clips its measured gap to the observation window.

Retain failed attempts. Record the private image size and extra serial bytes.
For qualification scenarios, repeat with the variable unset, a new bench
directory and an ordinary build to measure the effect of instrumentation.
Keep timing enabled for `pressure-9s`. The 1,000 ms criterion still applies.

## What a pass measures

Each qualification check is a required variant record, tied to the queried unit, staged
image hash, firmware revision and prepared Core revision. A failed rerun
leaves a blocking sidecar. No record means no certificate. An individual
check name can replace `sweep` to rerun one impairment. The evidence
directory holds the raw serial log, ledgers and per-check inputs under a
fresh `recovery-load-*` directory. The tracked records contain the summaries.

- `wifi-unforced` holds the AP down for 90 s. The device must attempt more
  than five unforced retries. Reacquiring an address or completing a fresh
  round trip before the AP restoration request fails the run. An address
  must be reacquired after that request in the same boot.
  After five immediate attempts, an established Zenoh station retries after
  0.5, 1, 2 and then 4 s while its caller's overall network budget remains.
  A full event queue defers submission to the next 100 ms tick. MQTT retains
  its limit of five immediate retries.
  A cold start still waits at most 30 s. The variant gives the run 900 s.
  A session already beyond its original budget gets no extended retries.
- `blackhole-2s`, `blackhole-8s`, `blackhole-15s`, `blackhole-30s` and
  `blackhole-90s` discard complete Zenoh batches in both directions. A
  successful publish must actually reach the discard point. If either side
  closes during the hold, the relay keeps discarding the other side's
  traffic until restoration or until that side closes too.
- `loss-1pct`, `loss-5pct` and `loss-10pct` independently sample whole
  batches for 20 s with seed 107 and a 10 ms wait per surviving batch in
  each direction. The wait serializes batches and limits throughput. The
  achieved number of drops depends on arrivals. These are split TCP streams.
  This experiment cannot measure radio losses or TCP retransmission costs.
- `mid-exchange` closes the stream for 2 s between the host receiving a
  numbered request and sending its echo. That reply must be absent.
  It is a carrier round trip, not a Discover/Resolve transaction.

The device offers four 13-byte requests per burst and waits 100 ms after
each burst. A blocked publish can reduce the rate. Every burst reports
the first sequence and a four-bit failure mask. A boot nonce distinguishes
other traffic. The host echoes the first request of every burst it receives.
The validator requires pre-fault replies, offers during impairment, and
three fresh echoes after restoration. Relay-only checks reject any change in
Wi-Fi retry or address acquisition counts. The longest interval without a
completed burst on serial (`maxOfferGapMs`) covers the start of the hold
through the third qualifying echo. Gaps over 1 s fail the check, allowing
ten nominal burst intervals for scheduling and serial jitter. This
observation cannot separate a blocked publish from a delayed serial read.

The host keeps reading the UART and observer during relay commands.
After restoration it sends a challenge on the reply key with the current
boot nonce and a reserved high-bit ID unique to the check. It repeats
every 250 ms until the board reports the ID. The board polls replies
after each burst, so only requests numbered above the last burst at that
acknowledgment can qualify. Buffered requests and the challenge itself
cannot count. The validator allows 60 s for the first qualifying round
trip. That is a test deadline. `recoveryMs` is the observed time from completion of restoration
to the host reading the first qualifying echo on serial. The router log
supplies lease expiry counts for the relay's upstream sockets. A TCP open
alone proves no recovery.

For each window, **offered = delivered + dropped + failed + unaccounted**.
The independent host subscriber counts delivered IDs. Dropped counts
successful IDs found in discarded device batches. Failed counts nonzero
facade results. Unaccounted counts other successful IDs absent after a 1 s
drain. It includes any in-flight hole and delayed deliveries beyond the
observation window. It cannot locate a loss inside the network. Duplicate
deliveries, contradictory classifications, serial gaps and restarts fail.
The firmware already selects `Z_CONGESTION_CONTROL_BLOCK` for send-lock
contention. A zero return from `z_put` is local acceptance. A later relay
drop is invisible to the caller. The four-slot receive queue and application
bounds are unchanged. The harness does not retry a numbered request.

## Application limits

The smoke exchange has a 90 s overall budget. Discover uses a 5 s request
timeout. The JSON smoke vectors accept repeated Resolve responses before
the deadline, reject a mismatched correlation and check Discover expiry.
Neither application initiates Update or Call. With Core 1.8.0, Complete
and Return mark a request answered while leaving it open. Under pressure,
a new request can reclaim an answered slot with no active scope.
Role A repeats Advertise at 2 s intervals until
discovery in the ordinary exchange. These rules do not guarantee exactly
one response. This qualification promises no delivery or ordering across
reconnect, durable buffering, crash detection, or recovery time on another
network. Use the records for observed times and counts on each tested image.
