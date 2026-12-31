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

The program has four parts: `controls`, `persistent`, `scope-cycles` and
`scope-runtimes`. The wrapper runs them side by side, each in its own process,
and prints their logs in order. `REPEAT=20` runs the set twenty times. A part
that takes longer than a minute fails. The message of `persistent` names the
simulated second where it stopped.

The wrapper checks the prepared revision and local checkout, stages the
manifest and a copy of the host peer's dependency resolution in scratch
space and disables automatic resolution. It leaves the release peer alone.
The fixture uses source suffix 003 without identity metadata, no presence,
two objects, two pending requests, 512 payload bytes, 128 route bytes,
ingress, dispatch and stream capacities of eight and four available streams.
The persistent dashboard and the resource checks use eight streams and the
hosted limits, because the fault script needs scopes of its own.

## Reading the output

- **W3** holds a completed one-reply collection and leaves the Advertise
  unread. The transport reports an interruption. `withRunning` reconnects
  the same runtime. The fixture waits for the reconnect diagnostic before
  advancing its own generation, finishing a new round and draining the
  old values. The two actual outbound Discovers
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

## Silent loss and cancellation

[RecoveryControl](../Tests/sensor-watch/Sources/WatchControls/RecoveryControl.swift)
keeps the clock and retry policy in the application. The fixture supplies
the order and extended monotonic milliseconds. The public scopes cannot
establish a common commit order across streams. These checks use the
[trial policy](https://github.com/phynics/axoloty/blob/2dc631d18bae5c4fafbf42051071d93b7950faee/docs/proposals/v2-sensor-trial.md)
and the following two kinds of evidence.

- **W5 and W7 with a live scope.** Keep one Channel observation on the
  same runtime. Inject readings at 0 and 7,000 ms with no host link
  change. Service the clock once per simulated second. Three actual
  Discover publications at 0, 6,000 and 11,000 ms must receive matching
  replies. At 6,000 the answer establishes provisional knowledge while
  the reading remains stale. The return at 7,000 requires a later round.
  The scripted peer answers immediately. These times come from the
  fixture clock. The sender, object, type, sequence and value checks also
  run on negative inputs outside the stream.
- **Policy controls with no transport.** Hold receipt at 5,999 ms and
  application at 6,001 ms. Only the first reading committed at 6,000 ms
  needs another round. The one committed at 5,999 ms was on time.
  Apply an old reading after eight seconds and again after
  one clock wrap. Expire provisional knowledge at 45 seconds. Skip
  unsendable work, coalesce triggers, exhaust three or twenty attempts,
  and return just before or just after a round ends. A reset invalidates
  an outstanding request. Only the first fresh reading after a stale
  interval requests another round.

**L3** cancels a live collection after the transport sees a Discover. The
fixture withholds its reply, checks one cancellation outcome and verifies
that pending requests return to zero before any further traffic. That
counter cannot establish release of every cached payload or timer. The
`scope-cycles` and `scope-runtimes` parts count the live heap instead. See
[Release of resources](sensor-watch-ordered-reader.md#release-of-resources).

The fixture prints the fixed policy stride separately. There is one
application timer driver and at most one open collection. The transport's
test history, input vectors and runtime allocations are outside that
stride. This fixture still needs caller-side coordination. A successful
run does not establish a general watch API, complete retention accounting
or a physical recovery result.

## Immediate replies and source identity

**W1 and W8** use two fresh runtimes. The scripted transport supplies an
Advertise before the replies on one run and after them on the other. It
answers inside the transport's publication callback. The exact submission
instant inside `collect` is private. The test observes Advertise before
starting the request, but the two registrations are separate operations.

Each request gets three Resolve frames. The first source updates its own
answer. A second source reports the same object ID with a conflicting
schema. The keyed collection must see all three and retain two entries in
first-arrival order. [SourceEvidence](../Tests/sensor-watch/Sources/WatchControls/SourceEvidence.swift)
checks both payloads byte for byte, including an unknown field. Only
version 1 projects successfully. The fixture makes no choice of authority
and gives the second source no power to refresh the provisioned sensor.

The timer starts just before collection and ends after checking both
answers. It includes dispatch and decoding. The reported byte count sums
the two encoded answers. Neither number measures physical recovery or
total runtime storage.

## Ordering boundaries

- **W2 and W4** use one [membership control](../Tests/sensor-watch/Sources/WatchControls/MembershipControl.swift)
  per source/object pair. Feed the same-tick expiry and return in both
  orders, including across a 32-bit wrap. Ignore an obsolete timer and
  delayed end. Honor a later withdrawal. Also try a boot-time end before
  the first announcement. A replacement of another type or a withdrawal
  invalidates an older round for that key alone. A later round may
  provide provisional knowledge.
- **W6** supplies receipt, commit and application times separately. For
  receipt at 4,999 ms and application at 5,001 ms only a commit before
  5,000 ms qualifies. A reset during decoding invalidates that reply even
  if a new round is already open.

These controls supply the local order and generation that a reliable
reader would need. They cannot derive them from public stream delivery.

## Shared saturation

The **L2** variant uses the public hosted retention policy with 512-byte
payloads. It raises only the test runtime's observation count from four to
six to create contention without raising the eight-value limit per scope.
Four paused filler scopes share eight Channel frames. After draining one
value, 31 of the 32 logical reservations remain in use. Two empty sensor
scopes compete for the final reservation. The older receives the value
and the next one after draining. The newer ends with one overflow despite
having local room. The test drains all remaining filler values in order.

This checks shared admission and independent progress. The overflow
reports the local capacity. The fixture knows the shared pool was full
from the input counts. Public diagnostics alone cannot distinguish the
cause or count physical allocations. Collector and ingress overload need
separate checks.

## Persistent dashboard

`persistent` keeps one [dashboard on the public scopes](../Tests/sensor-watch/Sources/WatchControls/ScopeDashboard.swift)
running through 380 simulated seconds of outages, silence, a departure, a
stalled application and a full shared pool. It checks what the dashboard
shows after each fault and the second of all 49 Discovers. The
[ordered reader experiment](sensor-watch-ordered-reader.md#persistent-dashboard)
describes the script and runs it a second time on the reader, alongside
these controls, on a pinned, host-only Core preview.
