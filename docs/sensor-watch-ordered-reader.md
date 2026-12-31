# Ordered host reader experiment

[Embedded #202](https://github.com/phynics/axoloty-embedded/issues/202) compares
the [scope controls](sensor-watch-controls.md) with the
[experimental reader](https://github.com/phynics/axoloty/blob/fb5530baf98abb8c9b139462b66f79a40578a53d/Source/Runtime/RuntimeOrderedReader.swift).
Only the host fixture imports the SPI. A completed run means its assertions
held, including assertions that reproduce limitations. It establishes no
device compatibility or physical recovery result.

The preview is Core `fb5530ba`. Release 1.10.0 has the same runtime sources.
It changes only documents, version numbers and two command tests. The earlier
runs of this experiment used Core `4871f943`. The release lock stays on Core
1.8.0.

## Reproduce

Use the Swift 6.4 development container. Run the locked controls as
[documented](sensor-watch-controls.md) first. For the preview use a separate
writable scratch root and the same mount paths for both commands. If using
a local checkout, set `AXOLOTY_SOURCE_DIR` to the clean candidate inside
the container instead of unsetting it.

```bash
(
    unset AXOLOTY_SOURCE_DIR
    export AXOLOTY_DEVCONTAINER=1 AXOLOTY_STRICT_CORE=1 AXOLOTY_WIRE_PROFILE=axoloty1CBOR
    export AXOLOTY_SCRATCH="$(mktemp -d)"
    export AXOLOTY_PREVIEW_CORE_REVISION=fb5530baf98abb8c9b139462b66f79a40578a53d
    heavy Tools/prepare-core.sh
    heavy Tests/sensor-watch/run.sh --ordered-reader
)
```

Without the flag the wrapper still checks the lock. The flag requires the
exact preview in both the preparation report and the clean checkout. It
builds in `sensor-watch-ordered` under scratch and runs every part that the
lock runs. It adds the [ordered cases](../Tests/sensor-watch/Sources/WatchControls/OrderedTrial.swift),
the ordered dashboard and its resource checks. `REPEAT=20` repeats all parts
in fresh processes. The manifest, peer dependency pins, shipping applications and CI default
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
- **L2.** Four filler scopes hold all 32 values that the scopes of a
  runtime share. A fifth registration is an ordered reader. It still gets
  every reading, its start marker and its answer. While the pool is full,
  one scoped collector loses its only reply and returns an empty deadline
  result with one drop. Every filler then drains in order. A separate
  diagnostic holds the first synchronous acceptance callback for up to
  five seconds. A witness paces nine more replies into an eight-slot
  collector. The collector reaches its limit of eight and still reports
  one lost reply. An unpaced burst on an unrelated Channel saturates
  running ingress and ends the reader with runtime failure.
- **L2 between readers.** Two wide readers hold 512 keys each, which is the
  limit of 1,024 keys for all readers of a runtime. The first reading for a
  third reader gives it one shared-limit gap. The two full readers continue
  and both report a later withdrawal. A dashboard for one sensor allows one
  key, eight changes and 8,192 bytes. A runtime admits eight registrations
  here, so such dashboards cannot reach the shared limit.
- **L2/L3 reuse.** With the pool still full, a sixth registration starts a
  round and a seventh reader cannot attach. Cancel only the task
  calling `next()`. Before leaving the enclosing scope the handle has
  ended, its start marker fails `isCurrent`, the request count is zero
  and the borrowed runtime is running. While still inside that scope,
  attach a replacement sixth reader and start a round without another
  inbound frame or draining a filler. The carrier
  supplies its wire ID for a diagnostic `runtime.cancel`. The first
  cancel succeeds, the second returns false and the reader gets
  `.ended(.cancelled)`. Each cancellation increments the counter once.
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

## Persistent dashboard

One dashboard runs through 380 simulated seconds on the
[public 1.x scopes](../Tests/sensor-watch/Sources/WatchControls/ScopeDashboard.swift).
Another runs through the same seconds on the
[ordered reader](../Tests/sensor-watch/Sources/WatchControls/ReaderDashboard.swift).
Both use the same [model](../Tests/sensor-watch/Sources/WatchControls/Dashboard.swift),
retry policy, runtime limits, clock and [fault script](../Tests/sensor-watch/Sources/WatchControls/PersistentTrial.swift).
Each may hold eight unread values. The script compares what they show after
every second, and the second of every Discover that reaches the carrier.
The expected seconds were derived from the policy before the first run.

| Seconds | Fault | Result |
| --- | --- | --- |
| 52 to 95 | Four reported outages. The last one cuts an open round, whose answer arrives after the reconnect. | Both drop the sensor, ask nothing while offline and recover after each. The old answer changes nothing. |
| 110 to 126 | Silence with no link event. An eight-second-old reading arrives. | Both ask at 114, 119 and 124. The old reading changes nothing. |
| 126 to 140 | The sensor returns during a round. | The answer to that round does not confirm it. The round at 129 does. |
| 140 to 150 | The sensor answers, but its readings are lost. | Both show it as present with stale data. |
| 160 to 290 | Silence. | Both ask twenty times from 164 to 259, then stop. The next reading starts the round at 291. |
| 305 to 320 | A last will that names only the peer, then a late answer from before it. | Both show it as gone and keep asking. |
| 320 to 330 | The sensor announces itself and sends again. | Both show it as present with fresh data. The round at 324 confirms it. |
| 330 to 340 | The late last will of an earlier start. The sensor still sends. | Both show it as gone, ask at once and recover within that second. |
| 341 | The application stalls during twelve more readings. | Both lose input once. The scopes first show four old readings. The reader shows none. |
| 350 to 360 | Other scopes hold all 32 shared values. | The scopes lose input five times and show no fresh data. The reader is not affected. |
| 371 | The connection is lost and back between two timers, then a reading arrives. | The scopes discard that reading, because they notice the outage later. The reader keeps it. |

The two dashboards show the same state in 368 of 380 seconds. They differ at
341, 350 to 359 and 371. The scopes need 49 Discovers and the reader 44. Four
of the five extra ones come from the full pool and one from the short outage
at 371.

Simulated time may not run ahead of the reader. Every round that ends without
an answer costs two of its eight unread batches, one for the start and one for
the end. The first version of the script did not wait for them. In 4 of 720 runs
the reader then fell four rounds behind and ended with a batch-limit gap, or
Core refused the next round. The script now waits for the start of every round.

The connection faults are failures that the scripted carrier reports, and the
silent loss is a pause in its script. No radio was involved.

## Release of resources

Each check is a process of its own. An
[allocation counter](../Tests/sensor-watch/Sources/AllocationCounter/AllocationCounter.c)
replaces the allocator of glibc and counts every live block of the process,
including those of Core and the Swift runtime. As a control it must see 200
timers that nobody cancels. The limit is 20 blocks that stay.

- **Cycles on one runtime.** Create a dashboard, confirm the sensor, lose
  the connection, ask again and cancel with that request open. Repeat 200
  times after 100 warm-up cycles. Sample at once and again after 11 quiet
  seconds.
- **Whole runtimes.** Do the same with 200 runtimes. In every second one
  the runtime stops under the dashboard.
- **Room.** After the cycles the runtime still admits eight observations,
  32 shared values and two requests. That is the full configured limit.
- **Repeat cache.** On a carrier that reports links, take 256 answers and
  cancel. The 1.x request leaves a cache that stays past its deadline, until
  the runtime sends another Discover. The reader removes it at once. The
  check must first see at least 8 KiB of answers while the request is open.

The table shows what is left after the quiet period, as the median and range of
20 runs on `fb5530ba`. Two runs went side by side.

| Left behind | 1.x scopes | Ordered reader |
| --- | ---: | ---: |
| 200 cycles, blocks | 3 (1 to 5) | 3 (1 to 5) |
| 200 cycles, bytes | 5,240 (4,584 to 5,944) | 5,240 (4,648 to 5,912) |
| 200 runtimes, blocks | 2 (0 to 4) | 2 (0 to 4) |
| 200 runtimes, bytes | 4,144 (3,456 to 4,848) | 4,120 (3,840 to 4,816) |
| One cancelled request with 256 answers, bytes | 16,576 (15,904 to 16,880) | 0 (-288 to 240) |

On Core 1.8.0 the scopes leave 6 blocks (4 to 8) after the cycles and 2 (-1 to
4) after the runtimes, also in 20 runs. In 12 of these runs the blocks left
after the cycles hold about 16 KiB more than in the other eight. One retained
block per cycle would be 200. Where the few remaining blocks come from was not traced.

Right after the last cycle or runtime, 2,800 to 6,100 blocks are still alive. A
trace of the largest groups led to one allocation site in libdispatch. A cancelled request leaves its
timer there until the original deadline of five seconds. The timer then wakes
a worker thread, which caches finished work items until it has been idle for
five more seconds. The second sample comes after both periods.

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

### Application code for each version

Both persistent dashboards share the retry policy
([RecoveryControl](../Tests/sensor-watch/Sources/WatchControls/RecoveryControl.swift),
184 lines) and the decoding and view state (94 lines). The table counts what
is left, which is the code that joins the inputs. Lines exclude comments,
blank lines and the `#if` around the reader.

| Per dashboard | 1.x scopes | Ordered reader |
| --- | ---: | ---: |
| Lines that coordinate | 91 | 53 |
| Long-lived tasks | 5 | 2 |
| Further tasks per round | 1 | 0 |
| Input sites | 5 | 1 |
| Values that only fence inputs against each other | 3 | 1 |
| Application-owned correlations | 0 | 0 |
| Recovery timers | 1 | 1 |
| Polling loops | 1 | 0 |
| Manual stream merges | 1 | 0 |
| Discovers in the 380-second script | 49 | 44 |
| Heap of an attached dashboard, median of 20 | 37,384 bytes | 18,340 bytes |
| Start of the watch to a present sensor, median of 20 | 6.8 ms | 2.0 ms |
| Start of the watch to a fresh reading, median of 20 | 9.9 ms | 4.1 ms |

The two times are no speed comparison. The scopes always run first in the
process and pay for its first use of each path. The heap includes the shared
model and is measured with a present, fresh sensor.

The scopes need three observations, one collection for each round and a
diagnostics snapshot every second. The snapshot is the polling loop: no 1.x
scope reports an interruption, and the diagnostics stream allows only one
consumer. Their three fences are the failure count of the last snapshot, the
receipt time of the last interruption and a count of departures.

The 38 lines that the reader saves are not a reduction of the whole system.
The merge moved into Core, where the experimental reader has 555 lines. What
the application gains is a commit order that it cannot build itself.

**The target is missed.** The reader dashboard has one reader, no correlation,
no polling loop and no stream merge. It still owns one recovery timer in a
second task, because cancelling a waiting `next()` ends the attachment.

### Fixed sizes and earlier timings

The ordered reader handle, key and returned batch have strides of 16, 32
and 216 bytes respectively. These are value layouts. The open request
charges 34 encoded bytes, the two W3 unread deliveries another 202. Each
Channel sample is 118 bytes. Do not add those charges to physical frame
sizes. The two reader helpers for starting and completing
a round and the two for checking reads and gaps are test assertions.
The carrier, witness scopes, stimulus vectors, clock controls, watchdog
and separate collector and cancellation tasks are diagnostic overhead.
They do not run on the device.

### What Core #1405 changed

[Core #1405](https://github.com/phynics/axoloty/pull/1405) removes one
limitation that this experiment had recorded. Unread batches of a reader no
longer use the 32 values that all scopes share. A full pool no longer ends a
reader that has room, and a reader can use its own limits beyond 32.

It also fixes a gap that the Gnostic comparison had found. A last will that
names only the peer now removes every object of that peer that the reader
knows. A late last will still removes the objects of a peer that has already
started again, so the application must ask again. The persistent script covers
both cases.

The limitations below remain.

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
- **L2/L3 retention.** The heap returns to within eight blocks of its baseline
  after teardown, as shown above. The number of registrations, charged bytes, deadline tasks
  and repeat-cache entries still cannot be read from outside Core. The heap
  check needs glibc and proves nothing about the device allocator.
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

## What Core would have to provide

1. **A read with a time limit.** `next()` can only be ended by cancelling it,
   and that ends the attachment. A read that returns at a given commit time
   and keeps the reader attached would remove the second task and the timer.
   This is the only item between the reader dashboard and the target.
2. **A departure before the first evidence.** The reader does not report the
   last will of a peer of which it knows nothing. A late answer then shows
   that peer as present. The `unseenDeparture` case reproduces it. The same
   case shows a second effect: after a last will the key stays closed until
   the open round ends, and readings in that time are dropped without a
   notice.
3. **A replaceable clock.** The executor clock can only be injected inside the
   Core package. The dashboards therefore finish the old round themselves
   before they start the next one.
4. **A snapshot of what is retained.** Registrations, charged bytes, timers
   and repeat-cache entries are internal.
5. **Notices for the repeat cache.** Neither the end of the cache at 256
   answers nor a suppressed repeat is visible.

## Acceptance list of #202

| Item | State | Evidence |
| --- | --- | --- |
| W3 and L1: reset with queued input, one invalidation, terminal gap, independent reader | Met | W3 and L1 above, on both versions as far as each can express it. The 1.x scopes still deliver old values first. The controls print that count and do not assert it. |
| Immediate replies | Met, one part not observable | Start precedes every answer. A reply before the submitting call returns cannot be forced. |
| Commit order with ties and wrap | Met in part | Receipt ties and wrap run against Core. Two expiries in the same tick and a full wrap of a delayed application are only checked with supplied order. |
| Source and object identity, epochs, stale answers, wrong types | Met | W1/W8, W2/W4 and W6 above. |
| Withdrawal | Met for a known peer, not met for an unknown one | `unseenDeparture` is the trace. |
| A Resolve cannot make a reading fresh. Identity, presence and data age are independent. | Met | Persistent script, seconds 140 to 150. |
| Silent loss without a link event, rounds five seconds apart, 20 attempts, coalescing, skipped work | Met on the host | Persistent script, seconds 52 to 290, in simulated time. The policy controls check coalescing and skipped work. |
| A fresh reading after a stale one needs a later round | Met | Persistent script, second 126, and the policy controls. |
| Bounds of one watch, fixed sizes reported separately | Met | Reader limits and the pressure cases. The 1.x scopes bound values, not bytes. |
| Shared saturation, independent readers, repeat suppression, cancellation, teardown | Met | L2 to L5 above and seconds 350 to 360. |
| Return to baseline | Met on the host within the limit of 20 blocks | Release of resources. Up to eight blocks stay and were not traced. Core offers no figure of its own. |
| Comparison of helpers, tasks, sites, requests, bytes and time | Met | Table above. |
| Target of one reader and no application-owned correlation, timer, polling or merge | Not met | One recovery timer remains. |

Physical recovery is not part of this list. It belongs to
[#204](https://github.com/phynics/axoloty-embedded/issues/204).
