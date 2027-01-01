# Sensor host conformance

Run from the repository root. These opt-in comparisons target
[the v2 cases](https://github.com/phynics/axoloty/blob/78a6d85c8b9629e0e73ac764a878ecf903a03551/docs/proposals/v2-conformance.md#shared-decisions).
The expected results are fixture data. They can be inspected and compared
without Swift, a broker, a board or a Core checkout.

```sh
Tests/sensor-conformance/run.sh --oracle > /tmp/sensor-expected.jsonl
Tests/sensor-conformance/run.sh > /tmp/sensor-actual.jsonl
Tests/sensor-conformance/run.sh --compare /tmp/sensor-actual.jsonl
```

The middle command uses the same environment as
[Core preparation](../../docs/container-builds.md), plus Node, Python, Clang
and Swift. It prepares both profiles in strict mode. Use a separate scratch
directory and set `AXOLOTY_PREVIEW_CORE_REVISION` for a clean candidate.
Each observation carries the selected SHA. Replay requires a single Core
revision throughout the trace and compares the complete decision, including
raw rejection reasons. Both comparison commands return
nonzero for mismatches, including the known false replies on Core 1.8.0.
Diagnostics go to stderr. Save stdout even on failure.

Run `node Tests/sensor-conformance/test-replay.mjs` for a host-only check of
the comparator. It substitutes expected decisions to exercise the success
path, then mutates the rejection reason and revision separately. This
checks the comparison code only. It cannot establish Core conformance.

## Sensor payload encoding

Run `Tests/sensor-conformance/run.sh --encoding` to isolate the encoding
checks on the same Core and both profiles. The normal live driver runs
them before the observation suites. They write only to stderr.

The host compares the sensor against a two-pass object fixture at every
capacity from zero through 512 bytes. It checks byte order, guards on
both sides of the output, escaped and malformed names, and signed value
extremes. Sequences stay within the signed 32-bit range. The carrier spy
checks both Advertise publications and the Channel and Resolve bodies.
A short reply buffer and an invalid name must produce no publication,
preserve an unrelated pending request and allow a new Resolve in the same
storage. This tests the frame handler. A live session may still reconnect
on an unsuccessful reply.

The same command runs `Publishing.swift`. It drives the real session loop on
a simulated clock, once with synchronous publishing and once with an
experimental direct carrier. A failed synchronous send must end the session.
Direct refusals must be counted, must not slow the poll loop, and must end the
session only after 30 seconds without an accepted send.

## Discover

For [#200](https://github.com/phynics/axoloty-embedded/issues/200), each
profile has its own executable and module directory. Only MQTT links
`_JSONCore`. The driver omits the startup macro and compiles alongside the
private session functions. It calls the firmware frame handler directly,
first on a fresh runtime and then after the actual two-publication Advertise.
The first phase tests the decision before announcement. The stock session
normally advertises before it polls.

Each line records the complete request route and base64 payload, the
production inbound size validator's result, and the Resolve routes and
object IDs captured synchronously at the carrier ABI. The source and
correlation are checked as part of each complete route. A parallel static
runtime replays the same ingress and Advertise to observe protocol outcomes
and raw deliveries independently of the typed replies. No requester filters
the publications. B1 reuses the largest-frame probe's valid envelopes and
follows the one-byte overflow with a fresh short request.

## Synthetic roles

The [#201](https://github.com/phynics/axoloty-embedded/issues/201) rows use
the same binaries. The sensor does not subscribe to these roles. The driver
tests the locked portable processor and static runtime on the host.

* B1, B2 and B4 record static send admission, generated routes and outstanding
  requests. Independently inject the input at the outbound ABI (`sender`),
  the inbound size validator (`admitted`), the parser at 128, and a processor
  limited to 128 after parsing at 256. The receiver for the long namespace
  supports only Channel. Follow each oversized input on the same receiver
  with a fitting control.
* B3 fills two object slots with a local object and a peer, opens a request,
  then sends an Advertise through the bounded static runtime. Compare ordered publishes at
  the real firmware publish helper, action counts, retained identities and
  runtime state. The one-free-action control keeps the Discover queued
  and verifies that refusal preserves it.
* P6 compares secondary, primary and duplicate deliveries, including the
  legacy JSON behavior and a managed CBOR refresh. P7 limits pending requests
  to one to check immediate reuse after cancellation.

CBOR uses 40/41 namespace bytes and 59/60 type bytes. JSON uses two more
bytes in each to reach the same 128/129 route lengths with its shorter
prefix. The primary Advertise is 79 bytes on CBOR and 77 on JSON.

At firmware `11869a8` with Core 1.8.0, the 129-byte Discover leaves a
pending request despite ABI refusal. A 129-byte secondary Advertise yields
two actions but only one publication and displaces the peer. Both profiles
show these failures. Core 1.10.0 preflights roles at startup and both Advertise routes before changing state.
The host ABI spy does not run either transport queue or replace the device probe.

## Hosted comparison

Use the static driver's saved **observations** as input. Keep the same Core
checkout, revision and scratch settings used to generate the trace.

```sh
Tests/sensor-conformance/run-hosted.sh /tmp/sensor-actual.jsonl > /tmp/sensor-comparison.jsonl
node Tests/sensor-conformance/test-hosted.mjs
```

The runner prepares both profiles strictly, stages a Swift package in scratch
and uses the existing host peer's dependency pins. The runner enables
the experimental publication limits and peer snapshots on Core 1.10.0.
Set `AXOLOTY_HOSTED_PUBLICATION_LIMITS=0` for a 1.8.0 trace and checkout. The locked
firmware driver cannot generate a trace for an incompatible preview API.
In that case use a trace captured by the corresponding firmware port.

The comparator checks all 125 inputs, expectations and revisions against
the local fixtures and preparation report. Only stimuli go to the hosted
executable. Each output row preserves the static observation. `firmwareOK`
checks the full static decision, `hostOK` checks the supported hosted
observations, and `agree` compares their shared fields. Any mismatch exits
nonzero. The Node test exercises the comparator in isolation.

* A typed responder receives 102 Discover requests across both profiles,
  before and after a two-publication Advertise. A separate event stream
  counts raw deliveries. The loopback applies the 512-byte carrier limit.
* For the synthetic B1 and B2 controls, inject oversized frames directly
  into Core. Keep the same receiver through the short Discover retry and
  through the Channel recovery respectively. The latter receiver supports
  only Channel. It must produce zero Channel events for B2.over.
  Registering a Discover observer requires the disabled Discover role,
  so both pins mark that delivery check unsupported on the host. The
  static driver still counts all deliveries. The 128-byte Discover has
  its own namespace and receiver.
  Check pending requests, generated routes and the receiver's object count,
  pending count and generation on refusal.
* With publication limits enabled, B2.over must reject the Discover role
  at startup before transport callbacks or start. B3 checks the tracked
  peer identity and tests the outstanding correlation with a real Resolve.
  Without these APIs the affected rows list unsupported checks. The
  one-free-action B3 case is static-only on both profiles. Both rows still
  count toward static failures.
* P6 checks duplicate and refresh behavior. P7 checks replies across
  cancellation and reuse of a single pending slot. Count Complete as well
  as Resolve to catch a wrong-family delivery. Delivery counts use the
  input timestamp on each buffered event after the runtime closes.
