# Sensor dashboard controls

[Embedded #202](https://github.com/phynics/axoloty-embedded/issues/202)
starts with [W3 and L1](https://github.com/phynics/axoloty/blob/78a6d85c8b9629e0e73ac764a878ecf903a03551/docs/proposals/v2-conformance.md#host-observation-and-recovery).
These are focused controls for a dashboard that owns its runtime.
The [Swift fixture](../Tests/sensor-watch/Sources/WatchControls/WatchControls.swift)
uses Core's public scopes. An in-process transport supplies CBOR input and
a connection failure. There is no router, radio or sensor in this check.

Run from the repository root in the Swift 6.4 development container with
a writable scratch directory. Use the same mount paths for both commands.

```bash
export AXOLOTY_DEVCONTAINER=1 AXOLOTY_STRICT_CORE=1 AXOLOTY_WIRE_PROFILE=axoloty1CBOR
heavy Tools/prepare-core.sh
heavy Tests/sensor-watch/run.sh
```

The wrapper checks the prepared revision and local checkout, stages the
manifest and a copy of the host peer's dependency resolution in scratch
space and disables automatic resolution. It leaves the release peer alone.
The fixture uses source suffix 003 without identity metadata, no presence,
two objects, two pending requests, 512 payload bytes, 128 route bytes,
ingress, dispatch and stream capacities of eight and four available streams.

## Reading the output

- **W3** holds a completed one-reply collection and leaves the Advertise
  unread. The transport reports an interruption. The consumer observes
  reconnecting, invalidates once, reconnects the same runtime, finishes
  a new round and drains the old values. The two actual outbound Discovers
  must have different correlations. The application can fence a completed
  collection by the generation in which it started. The fixture knows
  that the only Advertise preceded the interruption. Its public event
  context identifies the source and binding receipt time, without an
  epoch or commit ordinal to establish that ordering for a general reader.
- **L1** pauses one loss-sensitive one-slot scope. A second scope observes
  both Channel deliveries. Before resuming the paused reader, the fixture
  waits for an executor snapshot and checks that dispatch saturation rose
  by one. It counts values visible before the overflow error
  reaches the caller. The independent reader must also receive a third
  value sent after the error. A buffered value exposed before the error
  is a gap in the proposed contract, even when this diagnostic succeeds.
- A [separate consumer queue](../Tests/sensor-watch/Sources/WatchControls/PausedReader.swift)
  checks atomic admission when a producer can supply a complete batch.
  It discards unread work, exposes one terminal gap and stays closed.
  It charges payload bytes and distinct unread keys. It uses the independent
  reader as input and also tests a two-change batch across the slot limit.
  This comparison cannot give the original scope a missing commit boundary.

A successful command verifies the scripted observations and the separate
consumer checks. It does not establish a general watch API. The full
persistent peer, remaining conformance cases, shared retention accounting,
timer and recovery policy, host comparison and physical runs remain open.
