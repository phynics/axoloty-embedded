# Offline sensor recovery verdict

[Embedded #203](https://github.com/phynics/axoloty-embedded/issues/203)
checks the router series in the
[pinned trial](https://github.com/phynics/axoloty/blob/78a6d85c8b9629e0e73ac764a878ecf903a03551/docs/proposals/v2-sensor-trial.md).
The engineering runner needs Node 22 or later and writes only to a new directory.
It has no device, release-record or qualification mode.

```bash
out=$(mktemp -d)
trial=Tests/embedded/sensor-trial
heavy node "$trial/test-capture.mjs"
heavy node "$trial/test-runner.mjs" "$out/controls"
heavy node "$trial/run.mjs" replay "$out/controls/baseline.json.gz"
```

The [runner test](../Tests/embedded/sensor-trial/test-runner.mjs) runs
`run.mjs controls NEW_DIRECTORY` once. Each
[control](../Tests/embedded/sensor-trial/controls.mjs) scripts decoded
events. The [fixture](../Tests/embedded/sensor-trial/fixture.mjs) keeps
one A iterator, starts a new B feed per cycle and drains them concurrently
with serial, publication and request records through `drainWindow`. It
advances a simulated host clock when every active input has a pending
read. Only the head of each input can advance. The fixture withholds
serial arrival times so the capture helper has to stamp them.

The runner saves the captured trace as gzipped JSON, reads it back and
calls [judgeTrial](../Tests/embedded/sensor-trial/verdict.mjs) through
the same path as replay. Keep the directory with the run. Its `report.json`
includes the checkout revision, runner and trace digests, limits, expectations,
verdicts and first miss. The command fails on any unexpected result,
including a different observer, cycle, reason or completed cycle count.
The test also compares every saved feed with its script, including records
after a failure. It checks accepted and rejected replays as both gzip and
plain JSON. A rejected replay exits 1.

## Fixture coverage for [#204](https://github.com/phynics/axoloty-embedded/issues/204)

The 96 scripted controls include 22 expected passes and 74 expected failures.
The 83 original #203 cases cover startup and 100 outages, observer identity,
admitted and unanswered requests, stale and interruption boundaries, ordinal
ties, publication provenance, shared deadlines, continued service, metrics
and resource limits. Additional cases check the following.

- A second end marker for the same serving session fails. A request sent
  after B closes fails even if B already qualified. An orphan request
  invalidates its own cycle before it enters the completed list. B must
  remain open until A also qualifies. Observer `elapsed` is in simulated
  milliseconds from the common `t0`, including gate delay. `worst` gives
  the first slowest cycle per observer in a successful series.
- In `two-drops` the scripted poll emits one `queue-full` report before
  A retries. The admission counter records two drops. `observedQueueReports`
  counts reports present in the trace. Each report requires at least one
  refusal by the last sample in the window. An earlier sample can lag the
  report. Drops recorded before the current session cannot explain a new
  report. A report after the final sample lies outside the measured total.
  Zero reports cannot establish zero losses.
  `outsideCycleDrops` accounts for differences between the boot
  total and the sum of the cycle deltas, including drops before the pre-cut
  sample and at the exclusive end boundary.
- A separate `conversionFailures` counter on metrics is available only
  when supplied by carrier diagnostics. The fixture exercises a counted
  failure and missing, decreasing and saturated samples. The latter three
  leave the boot total `null` (unavailable), as does stock sensor serial
  output. A router recovery can pass while this measurement is unavailable.
  Never infer this count from queue drops or oversize refusals.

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

## Physical trial

**Status `unexecuted`.** The fixture supplies decoded inputs, watch ordering,
clock alignment, gate times, sender records, sizes and metrics. It exercises
no physical router, device, transport or dashboard. A successful replay
cannot qualify a candidate.

The live adapter still needs complete independent captures, a bounded
clock alignment, an observed forwarding boundary and proof of each
publication's boot, session and time. Firmware logs alone cannot date a
Channel publication. Record the board, candidate pins, versions, image
digest and flags. Measure poll gaps including blocked calls, admission
peaks, residuals, attempts, transport observations, accepted messages and
carrier diagnostics, including conversion failures where available.
The #202 application comparison, the real 100-cycle series and the separate
Wi-Fi and power cuts with per-boot accounting remain open. Keep this
engineering evidence separate from release checks.
