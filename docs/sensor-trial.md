# Offline sensor recovery verdict

[Embedded #203](https://github.com/phynics/axoloty-embedded/issues/203)
checks the router series in the
[pinned trial](https://github.com/phynics/axoloty/blob/78a6d85c8b9629e0e73ac764a878ecf903a03551/docs/proposals/v2-sensor-trial.md).
The engineering runner uses Node 24 and writes only to a new directory.
It has no device, release-record or qualification mode.

```bash
out=$(mktemp -d)
trial=Tests/embedded/sensor-trial
heavy node "$trial/test-capture.mjs"
heavy node "$trial/run.mjs" controls "$out/controls"
heavy node "$trial/run.mjs" replay "$out/controls/baseline.json.gz"
```

Each control writes its full input as gzipped JSON. Keep the directory
with the run. Its `report.json` includes the checkout revision, file
digests, limits, trace digests, expectations, verdicts and first miss.
The controls command fails on any unexpected result, including a different
observer, cycle or reason. Replay also accepts plain JSON. A rejected
replay exits 1. The [control generator](../Tests/embedded/sensor-trial/controls.mjs)
is an executable example of the input. Replay and controls both call
[judgeTrial](../Tests/embedded/sensor-trial/verdict.mjs).

## Capture contract

Supply the initial exchange at index zero and 100 consecutive router
cycles. All host timestamps are nonnegative integer milliseconds relative
to a common monotonic origin. Keep the last receipt and ordinal across
cycle boundaries. Unwrap short binding clocks before normalization.
The [capture helper](../Tests/embedded/sensor-trial/capture.mjs)
drains decoded async iterables concurrently. It stamps serial arrival,
leaves device time intact and records when observer logs arrived separately
from when their events occurred. Supply bounded window iterators over the
same live A reader. The adapter owns cancellation, watchdogs, raw logs and
verification of the independent captures.

- `sizes` carries measured image, flash text, static RAM, DRAM BSS and
  application-state bytes. The initial window starts at zero and ends
  at `end`. A starts before the serial boot marker.
- For a cycle, record stop request, verified down time, start request,
  successful return `t0`, and gate release. Record whether forwarding was
  held closed until return. Include the delay in the shared 90-second
  window. Record resource settlement time and residual count. A must
  stay live to the 120-second boundary, even if both observers finish early.
  Assign A’s changes to windows by application time. Leave each sender
  record in its original ledger. An old-session reading can still be
  pending at the window boundary or reach A as the router shuts down.
  Measure at least seven seconds of silence from the last valid receipt
  to restoration. Both observers must advance beyond that sequence.
- Keep the complete serial stream of boot markers, serving session ends,
  announcements and metrics in arrival order. Use a fresh session ID
  at re-announcement. Include every sample, including the last one before
  each cut and at least two after each new announcement
  and strictly before the cycle ends. Counter deltas
  cover that last pre-cut sample through the final sample of each cycle.
  Totals cover this one boot through its last sample. The tail after it
  is unobserved. Unknown counters invalidate accounting. Two drops may
  share one report. No verdict asserts lossless delivery.
- Supply an independent publication ledger. Each sequence must have a
  unique sender record with device timestamp, boot, session, source, object,
  types, Channel and value. The entire send interval, computed as
  `deviceAt + clock.offset ± clock.uncertainty`, must be after restoration
  or exactly at release, and no later than receipt. Between cycles use
  the preceding release. Use one offset and
  a conservative uncertainty bound per window. Unattributable, repeated
  sender sequences cannot support this proof.
- Identify A and B by process instance, runtime and watch, plus source,
  absence of identity metadata, attachment and observed-through times.
  Each watch supplies its changes in local commit order, with receipt,
  commit, application, ordinal, recovery generation and transport epoch.
  Start both counters at zero. Advance the generation on stale or
  interruption and the epoch on interruption. A queued receipt preceding
  that boundary cannot enter the new generation. A stale transition does
  not require a link event. Only advancing readings count. Duplicate
  observations cannot reset age. Sequence gaps report missing values
  without attributing them to a particular queue.
- Record each Discover start, including admission result and lowercase
  UUID, and independently capture transmitted requests with source and
  timestamp. Supply one capture per admitted round. Keep link repetitions
  separate from the logical request ledger. Match Resolve by sensor and
  correlation. A Resolve has no requester field. Every new round uses
  a new UUID, including unanswered requests and across B restarts.
  The first reading after stale or an overdue first commit invalidates
  earlier answers. B’s six-second deadline runs from attachment even
  if an interruption discards earlier readings. Compare local ordinals on a tie. A later interruption
  clears partial progress without moving the shared deadline.

This checks normalized records. A hardware adapter still needs to establish
their provenance, complete capture and clock bounds. The current firmware
logs alone cannot establish publication time. The two extra physical faults,
per-boot splits, poll and admission instrumentation, run metadata and
application comparison remain part of
[the physical trial](https://github.com/phynics/axoloty-embedded/issues/204).
A synthetic control or a successful router replay cannot qualify that trial.
