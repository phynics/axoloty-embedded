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
Each observation carries the selected SHA. Both comparison commands return
nonzero for mismatches, including the known false replies on Core 1.8.0.
Diagnostics go to stderr. Save stdout even on failure.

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
