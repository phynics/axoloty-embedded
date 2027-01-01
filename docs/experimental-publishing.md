# Choosing how to publish in an engineering build

[The transport experiment](https://github.com/phynics/axoloty-embedded/issues/219)
and [the host API decision](https://github.com/phynics/axoloty-embedded/issues/220)
are open. The current Zenoh TCP implementation is for evaluation only.
The application chooses a mode for each send. Building support for another
mode does not select it for any call, and synchronous `publish` stays the default.

## Build and select

Use the usual locked build environment. Set `AXOLOTY_EXPERIMENTAL_PUBLISHING`
to `direct` to include only the direct alternative, or `both` to also link a
single worker with its own 8 KiB stack and one application-sized slot.
The default is `off`. Only application images with the pinned zenoh-pico
backend can opt in. Build budgets still apply. The build writes no release
provenance or manifest for either experiment.

Use `direct` for the sensor. The sensor profile rejects `both` at the
size check. The worker stack and slot put the previous Core 1.8.0 build
5,899 bytes over its BSS budget. Exercise the worker on the host with
`Tests/embedded/run-zenoh-contract-suite.sh --try-publish-only`. Its stack
size is provisional and has no device high-water measurement.

The application must declare the existing publish requirement. Ask about each
mode before use. An unsupported mode fails with `capabilityUnavailable`.
An application that requires a particular mode can fail startup if the check
returns false. The host may select a different mode on its next operation.

### Embedded Swift

Use `@_spi(AxolotyExperimental) import EmbeddedCapabilities` when importing
the capability module separately. In a composed firmware target the declarations
are compiled alongside the application. This example takes a reading whose
next sample can replace it.

```swift
func offerReading(
    _ carrier: EmbeddedCarrierCapabilities, topic: UnsafePointer<UInt8>, length: UInt32,
    bytes: UnsafePointer<UInt8>?, count: UInt32
) throws(EmbeddedCapabilityError) -> EmbeddedPublishResult {
    guard carrier.supportsPublishing(.direct) else { throw .capabilityUnavailable }
    return try carrier.offer(topic: topic, topicLength: length,
                             payload: bytes, payloadLength: count, using: .direct)
}
```

On `.refused` the host can discard this reading and keep serving. On
`.indeterminate` it must allow for the possibility the reader saw it. A host
that needs to isolate the caller from the socket can request `.background`
instead. After `.queued`, call `try carrier.takePublishCompletion()` on later
iterations. A nil result means no completion is available.

### C

A caller with a pending reply can retain its request ID until it consumes the
completion. The carrier copies the bytes before returning `QUEUED`.

```c
const axoloty_publisher_v1 *ops = axoloty_carrier_publisher_v1(carrier);
if (ops && ops->background && ops->take_completion) {
    int32_t result = ops->background(carrier->context, topic, topic_len, reply, reply_len);
    // Record the request ID only when result == AXOLOTY_PUBLISH_QUEUED.
    // Later, while the request is pending, call ops->take_completion(carrier->context).
}
```

### What the sensor does

In a `direct` build, `sensor-node` sends its two startup Advertises
synchronously. Every later reading, refresh and reply uses direct mode.
A refused or indeterminate send is dropped and counted as `publishRefused`
on the metrics line. The field is absent while it is zero. The next reading
replaces a lost one, and a requester can ask again.

The sensor ends its session after 30 seconds without an accepted send. It then
prepares the network again. This matters after a long Wi-Fi outage, because the
platform stops its extended Wi-Fi retries about 30 seconds after network
preparation. Without the feature, any failed publish still ends the session at
once.

## What the result means

- **Accepted** means the complete write succeeded locally. Remote receipt and
  processing are still unknown.
- **Queued** means only that the application transferred a copy. The worker
  makes one attempt using the same send strategy as direct mode.
- **Refused** means no bytes were submitted by this offer. Contention, a full
  slot, invalid lifecycle, a disconnected transport and a stale generation can
  all produce this outcome. Retrying makes sense only if the operation is
  still relevant and its inputs are valid.
- **Indeterminate** means some bytes may have reached the peer. A command
  reply requires application-level deduplication before replay. A partial
  write retires the current stream until reconnection.

One application task owns the table. Never mix raw session calls with these
operations. A pending slot rejects new offers, including direct attempts.
Consume its terminal result exactly once before a synchronous publish, a
subscription change, reconnect, or disconnect. Receive polling remains
available. There is no cancellation, automatic retry, expiry, or replacement.
The worker rejects work from an earlier reopen generation. Ignoring a
completion leaves the slot occupied.

## Limits and verification

Direct mode tries the transport and TX locks, checks writability and makes
at most one non-waiting send per batch. The encoded congestion policy stays
unchanged. Heap locks, scheduling and the network stack can delay the caller.
Neither mode sets a deadline on the application loop. The private linker
hooks depend on zenoh-pico 1.10.2.

The receive poll sends a keep-alive every three seconds. In these builds it
uses the same non-waiting path and skips a turn when a lock is held or the
socket is full. A partly written keep-alive retires the stream, as a partial
publish does. Direct builds without a poll in progress keep the ordinary call.

A message that needs more than one batch is sent batch by batch. If a later
batch does not fit, the result is indeterminate and the stream is retired. Keep
direct messages within one batch. The sensor's largest frame fits.

A refused send raises the carrier's `publishFailures` and `sessionFailures`
diagnostics, although the session stays open. Read `publishRefused` on the
sensor's metrics line to tell the two apart.

On Core 1.8.0 on one ESP32-C6, a nine-second TCP pause under 15 requests per second stopped
the synchronous sensor from polling for over seven seconds. The direct sensor
stayed below 95 ms. It answered fewer of the requests made during the pause,
and its first reading came up to two seconds after it. Neither sensor stalled
in a 90-second Wi-Fi outage. [The measurements](https://github.com/phynics/axoloty-embedded/issues/219#issuecomment-8251923630)
list the load, the limits and what was not covered. They are engineering
evidence and do not qualify a profile.

Run `Tests/embedded/run-publish-policy-test.sh` for Swift table compatibility
and result handling. Run `Tests/embedded/run-zenoh-contract-suite.sh --try-publish-only`
for the C table, pinned encoder, controlled socket errors and worker handoff.
The latter uses a host thread and a simulated wakeup. It covers the poll's
keep-alive against held locks and a full socket.
`Tests/sensor-conformance/run.sh --encoding` runs the real sensor session loop
on a simulated clock through refusals, an outage and recovery. None of them
exercises the board scheduler.
