# Ordered host reader experiment

[Embedded #202](https://github.com/phynics/axoloty-embedded/issues/202) compares
the [scope controls](sensor-watch-controls.md) with the
[experimental reader](https://github.com/phynics/axoloty/blob/4871f943c6ff524d28a89781b051729d473c7596/Source/Runtime/RuntimeOrderedReader.swift).
Only the host fixture imports the SPI. A completed run means its assertions
held, including assertions that reproduce limitations. It establishes no
device compatibility or physical recovery result.

## Reproduce

Use the Swift 6.4.4 development container. Run the locked controls as
[documented](sensor-watch-controls.md) first. For the preview use a separate
writable scratch root and the same mount paths for both commands. If using
a local checkout, set `AXOLOTY_SOURCE_DIR` to the clean candidate inside
the container instead of unsetting it.

```bash
(
    unset AXOLOTY_SOURCE_DIR
    export AXOLOTY_DEVCONTAINER=1 AXOLOTY_STRICT_CORE=1 AXOLOTY_WIRE_PROFILE=axoloty1CBOR
    export AXOLOTY_SCRATCH="$(mktemp -d)"
    export AXOLOTY_PREVIEW_CORE_REVISION=4871f943c6ff524d28a89781b051729d473c7596
    heavy Tools/prepare-core.sh
    heavy Tests/sensor-watch/run.sh --ordered-reader
)
```

Without the flag the wrapper still checks the lock. The flag requires the
exact preview in both the preparation report and the clean checkout. It
builds in `sensor-watch-ordered` under scratch, runs the ordinary controls
on the candidate too, then runs the [ordered cases](../Tests/sensor-watch/Sources/WatchControls/OrderedTrial.swift).
The manifest, peer dependency pins, shipping applications and CI default
are unchanged.

## Dashboard and stress cases

Both paths use the same in-process carrier, wire frames and runtime limits.
The normal ordered reader requests exactly the provisioned source and
object, sensor type and Channel. It admits one active Discover, eight
batches, eight unread changes and 8,192 logical envelope bytes including
the request. Separate stress cases widen filters or change quotas as
specified below. None changes the device.

- **W3.** Pause after the start marker. A diagnostic scope sees the first
  Resolve after the carrier sends Advertise. Interrupt, reconnect and admit
  a second round before the next read. The first start has ordinal 1. The
  interruption has ordinal 4 and increments generation once. Ordinals 2
  and 3 are gone. Resume brings no evidence. Round 6 has a different wire
  ID and supplies the only answer drained. The old marker fails
  `isCurrent`. A simultaneous second Discover was refused as busy.
  Both paths use `withRunning` for automatic reconnect. A diagnostic
  witness holds the test at the reconnect boundary while the dashboard
  stays paused. An additional, initially empty reader with one batch
  slot and eight changes gets one batch-limit gap and end before the
  second Discover. Interruption and resume each cost one batch.
- **L1.** The one-slot reader's next two reads are a batch-limit gap and
  end. No follow-up frame is needed. The independent reader gets both
  inputs and a third after termination. The [pressure cases](../Tests/sensor-watch/Sources/WatchControls/OrderedPressure.swift)
  also exceed the byte, key and change budgets by one. With two keys and
  one remaining change, withdrawal of three IDs including a duplicate
  removes two keys in wire order on the independent reader. The paused
  reader gets only the terminal change-limit gap. When a start marker
  fills the only slot, the answer causes a gap and the pending request
  count returns to zero before any further traffic.
- **W1/W8.** [Two-source checks](../Tests/sensor-watch/Sources/WatchControls/OrderedEvidence.swift)
  allow two keys for one object ID. The first marker precedes all four
  deliveries in both carrier orders. Three answers update two entries.
  Both raw payloads survive, including the extension field and unsupported
  version. A Resolve carries no tracking assertion.
- **W2/W4.** Before first announcement a withdrawal creates no entry.
  An unleased same-ID duplicate with another type produces no replacement.
  An explicit withdrawal fences a late same-round answer. A separate
  presence-enabled runtime receives a new owner epoch with another type
  and reports replacement. Each variant accepts the sibling and then
  answers for the original key in a new round. Receipt ticks tie at
  UInt32.max and wrap to zero. A managed one-second lease also exercises
  silent renewal after interruption, no replay to a fresh reader, real
  expiry and later return. The sensor itself remains unleased.
- **W5/W7.** The normal reader filters other senders, IDs and types. The
  application rejects a matching object with no data. A receipt eight
  seconds old is already stale at commit. The original application policy
  still drives one-second fixture ticks. Readings at 0 and 7,000 ms produce
  three actual publishes at fixture times 0, 6,000 and 11,000 ms. A Resolve
  at 6,000 leaves data stale. No transport link changed. The same pure
  policy tests cover the 45-second horizon, coalescing, offline skip,
  exhaustion and returns at 14,999 and 15,001 ms.
- **W5/W7 in complete silence.** Withhold the first reply. Without
  another frame or a call to `finish`, the reader returns a deadline
  marker for that round. One expiry and zero pending requests precede
  the retry. Hold the retry reply, finish the expired round again and
  check that one request is still pending. Inject the answer for the
  new wire ID and check that the retry receives it.
  Missing first data still becomes stale at fixture time 6,000 ms.
  Only the Discover deadline runs on the executor clock. The one-second
  policy ticks are simulated.
- **W6.** A separate 250 ms executor deadline expires in silence. A timely
  answer held past the deadline remains current. Resubmitting the same
  frame with the original receipt after expiry produces no answer before
  the next Channel commit. An interruption during application invalidates
  the held answer even after resume.
- **L2.** In the hosted six-reader variant, four filler readers retain
  31 reservations across eight frames. A ninth frame takes the last
  reservation for the older target. The newer gets a shared-limit gap.
  While full, one scoped collector loses its only reply and returns an
  empty deadline result with one drop. The older reader progresses and
  every filler drains. A separate diagnostic holds the first synchronous
  acceptance callback for up to five seconds. A witness paces nine more
  replies into an eight-slot collector. The collector reaches its limit
  of eight and still reports one lost reply. An unpaced burst on an
  unrelated Channel
  saturates running ingress and ends the reader with runtime failure.
- **L2/L3 reuse.** Drain a separate Channel marker after the eight
  filler frames to establish 31 held reservations. An unanswered
  34-byte Discover takes the last one. A second reader cannot start
  a round and a seventh reader cannot attach. Cancel only the task
  calling `next()`. Before leaving the enclosing scope the handle has
  ended, its start marker fails `isCurrent`, the request count is zero
  and the borrowed runtime is running. While still inside that scope,
  attach a replacement sixth reader and start a round without another
  inbound frame or draining a filler. The carrier
  supplies its wire ID for a diagnostic `runtime.cancel`. The first
  cancel succeeds, the second returns false and the reader gets
  `.ended(.cancelled)`. Each cancellation increments the counter once.
  The sixth registration and final reservation then serve the original
  shared-limit test.
- **L3.** [Teardown](../Tests/sensor-watch/Sources/WatchControls/OrderedTeardown.swift)
  covers scope return, cancellation after a link report, cancellation
  while awaiting another injected tick after servicing the first, a
  reply racing cancellation, stop, close and ingress failure with one open
  request. After scope exit the handle reads end. Each runtime returns to
  zero pending requests without another cleanup frame. Cancellation
  leaves the runtime running. The fixture samples sends at scope exit.
  A racing link repetition must use the same ID. The earlier 250 ms
  observation in #214 could not prove cache release.
- **L4/L5.** Only the [link fixture](../Tests/sensor-watch/Sources/WatchControls/OrderedLinks.swift)
  reports links. A witness paces 256 other sources, then the provisioned
  key answers. Repeating that Discover yields two deliveries for one
  sensor entry. In the wrong-type case a valid same-key answer after
  repetition is suppressed. A subsequent Channel delivery proves progress.
  A new round with a fresh ID succeeds. Counts are two sends for one round
  and three sends for two rounds respectively.

## Costs and missing observations

The timings below come from [#214](https://github.com/phynics/axoloty-embedded/pull/214)
on x86_64 Linux in debug mode with Swift 6.4.4, before the automatic
reconnect and silent-deadline controls. The baseline was
Embedded `f3354af575ffdb46afa2915a571e30cfdb0e1bb6` with locked Core
`5af91d0b15d71423c8db63ef00768813216399e1` (1.8.0). The preview used
Core `4871f943c6ff524d28a89781b051729d473c7596`. These observations are
specific to these pins.

Each row completed 20/20 focused runs in fresh processes. The two
preview rows ran in the same processes. Both scope builds on the lock
and the scopes on the preview exposed the queued W3 Advertise and one
L1 buffered value before overflow. The ordered reader discarded both
old W3 deliveries and yielded a gap first in L1.

Median milliseconds from immediately before Discover to projecting
the first valid reply and to checking both retained replies follow.
The scope measurement uses the keyed collection callback for the
first reply. The ordered path projects each answer on the reader task.

| Path | First, replies first | First, Advertise first | Both, replies first | Both, Advertise first |
| --- | ---: | ---: | ---: | ---: |
| Main, locked scopes | unmeasured | unmeasured | 3.281 | 2.140 |
| Instrumented locked scopes | 1.866 | 1.052 | 2.981 | 1.704 |
| Preview scopes | 1.913 | 1.300 | 3.114 | 2.013 |
| Preview ordered reader | 1.715 | 2.142 | 3.076 | 3.284 |

These measurements include the transport and decoding. They exclude
attachment, and the first reply can be replaced before collection ends.
The scopes ran before the ordered cases and replies first always ran
before Advertise first. Warm-up, scheduling and the extra work to finish
a collection prevent a speedup claim.

The coordination counts below include automatic reconnect. Round counts
refer to the paired W3 and three-send silent-loss traces.

| Per dashboard or exchange | Public scopes | Ordered reader |
| --- | --- | --- |
| Reader task in the scripted recovery loop | 1 | 1 |
| Recovery input sites | 2 (Channel iterator and collection) | 1 ordered reader |
| Operations per round | 1 collection, manual ordering with Channel | 2 (Discover and finish), no stream merge |
| Application-generated correlations | 0 | 0 |
| Application retry and age clock drivers | 1 | 1 |
| Application polling loops in W3 | 0 | 0 |
| W3 rounds / silent-loss rounds | 2 / 3 | 2 / 3 |
| W1 retained answers after replacement | 246 bytes | 246 bytes |

Both paths use three policy and decoding helpers.
`RecoveryControl` (112 bytes inline), `sequence` and `SourceEvidence`
remain. The candidate uses executor order and gap handling where the
controls had to supply order in `MembershipControl` (56 bytes per key)
and model atomic admission in `PausedReader`. Both reference helpers
remain as controls. No shipping code was removed. Automatic reconnect
removes the state wait from both paths. It provides no wakeup for a
silent sensor on a healthy host connection. Racing a timer against
`next()` and cancelling the losing read ends the attachment. The
application still has to service reading age, provisional expiry and
retry policy alongside the reader.

The ordered reader handle, key and returned batch have strides of 16, 32
and 216 bytes respectively. These are value layouts. The open request
charges 34 encoded bytes, the two W3 unread deliveries another 202. Each
Channel sample is 118 bytes. The 32 L2 logical reservations charge 3,776
bytes across nine distinct input frames. Do not add those charges to
physical frame sizes. The two reader helpers for starting and completing
a round and the two for checking reads and gaps are test assertions.
The carrier, witness scopes, stimulus vectors, clock controls, watchdog
and separate collector and cancellation tasks are diagnostic overhead.
They do not run on the device.

### Checks that still fail or remain unexecuted

- **W1 submission timing.** Call Discover, inject answers inside the
  transport callback, then read the start followed by all responses.
  Start precedes each answer. The API exposes no marker for return to
  the submitting task. This trace cannot force a reply before that return.
- **W2/W6 clock control.** Give two frames identical binding times and
  wrap the next receipt to zero. The executor chooses its own commit
  times. The external fixture cannot force both same-tick expiry orders
  or exact 4,999/5,000/5,001 ms commits. Those edges and a full wrap of
  delayed application remain supplied-order tests. A 32-bit receipt
  alone cannot disambiguate a full wrap.
- **L2/L3 retention.** Reusing the last registration and logical
  reservation proves there is capacity again. A retained repeat cache
  could still produce the same observations. No SPI snapshot
  reports the remaining reader registrations, keys, charged bytes,
  physical allocations, deadline tasks or repeat-cache entries. Complete
  release and return to the pre-watch memory baseline remain unproved.
- **L3 teardown races.** Cancellation races the final answer. Stop,
  close and ingress failure follow the send with a reply withheld. The
  runtime exposes no acknowledgment that a read has suspended. The
  cancelled clock stream refuses the next tick. This tests an injected
  retry wait. It cannot establish when a system timer actually slept.
- **L4/L5 loss visibility.** After key 257 a duplicate arrives with no
  cache-truncation notice. After a wrong-type answer the matching repeat
  disappears with no suppression notice. Only this carrier knows what it
  injected. The unchanged round ordinal and publish count are observable.
  The reader has no independent deadline query after a repeat.
- **Physical trial.** Unexecuted. The loopback has no device, radio,
  broker or router. Keep the controls for [#203](https://github.com/phynics/axoloty-embedded/issues/203)
  and the separate [#204](https://github.com/phynics/axoloty-embedded/issues/204)
  qualification.
