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
  then sends an Advertise through the processor. Compare ordered publishes at
  the real firmware publish helper, action counts, retained identities and
  processor state. The one-action control uses a smaller sink for just that
  operation.
* P6 compares secondary, primary and duplicate deliveries, including the
  legacy JSON behavior and a managed CBOR refresh. P7 limits pending requests
  to one to check immediate reuse after cancellation.

CBOR uses 40/41 namespace bytes and 59/60 type bytes. JSON uses two more
bytes in each to reach the same 128/129 route lengths with its shorter
prefix. The primary Advertise is 79 bytes on CBOR and 77 on JSON.

At firmware `11869a8` with Core 1.8.0, the 129-byte Discover leaves a
pending request despite ABI refusal. A 129-byte secondary Advertise yields
two actions but only one publication and displaces the peer. Both profiles
show these failures. The locked API cannot preflight roles at startup.
A future Core candidate still needs the hosted runtime comparison, startup
checks, transport queue counters and device resource measurements. The
host ABI spy does not run either transport queue or replace the device probe.
