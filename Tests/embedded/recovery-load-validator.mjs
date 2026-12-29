// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Engineering comparison only. Never include this in the qualification sweep.
export const pressure = { check: "pressure-9s", mode: "pressure", seconds: 9 };
export const scenarios = [
  { check: "wifi-unforced", mode: "ap", seconds: 90 },
  ...[2, 8, 15, 30, 90].map(seconds => ({ check: `blackhole-${seconds}s`, mode: "blackhole", seconds })),
  ...[1, 5, 10].map(loss => ({ check: `loss-${loss}pct`, mode: "impair", seconds: 20, loss, latencyMs: 10 })),
  { check: "mid-exchange", mode: "down", seconds: 2 },
];

export function parseBurst(line, at) {
  const match = /^load:tx (\d+) (\d+) (\d+) (\d+)$/.exec(line);
  if (!match) throw new Error("malformed load burst");
  const [first, failures, ips, retries] = match.slice(1).map(Number);
  if (![first, failures, ips, retries].every(Number.isSafeInteger) || first % 4 !== 1 || failures > 15 || !ips) {
    throw new Error("invalid load burst");
  }
  return { first, failures, ips, retries, at };
}

// A completed burst normally appears every 100 ms. Include both edges of
// the impairment so either early silence or a late start counts as a gap.
export function offerWindow(bursts, start, stop) {
  const during = bursts.filter(b => b.at >= start && b.at < stop);
  let previous = start, maxGap = 0;
  for (const burst of during) {
    maxGap = Math.max(maxGap, burst.at - previous);
    previous = burst.at;
  }
  return { during, maxOfferGapMs: Math.max(maxGap, stop - previous) };
}

// The device reports its last completed burst before it acknowledges a
// challenge. Require sequence order as well as time, as UART reads can batch.
export function freshReplies(replies, challenge) {
  return replies.filter(r => r.id > challenge.through && r.at >= challenge.acknowledgedAt);
}

// Use the serial stream as the offer ledger and the independent subscriber
// as the delivery ledger. A batch discarded by the relay is a known loss only
// for the marked requests it actually contained. Other missing OKs stay missing.
export function evaluateLoad(scenario, trace) {
  const { bursts, received, replies, before, after, final, start, end, cut, nonce } = trace;
  const problems = [];
  const require = (condition, message) => { if (!condition) problems.push(message); };
  const initial = bursts[0];
  const last = bursts.at(-1);
  if (!initial || !last) throw new Error("missing offer ledger");
  require(before.zenoh && after.zenoh && !after.overflow, "missing or truncated relay observations");
  const mode = scenario.mode === "ap" ? "up" : scenario.mode;
  require(before.mode === mode && after.previous === mode && after.mode === "up" && final.mode === "up",
    "wrong relay state");
  require(trace.baseline.active === 1 && final.active >= 1, "missing relay connection");
  const stop = scenario.mode === "ap" ? trace.restoreRequested : end;
  require(stop <= end && stop - start >= scenario.seconds * 1000, "incomplete impairment window");
  const elapsedMs = scenario.mode === "ap" ? stop - start : after.monotonicMs - before.monotonicMs;
  require(elapsedMs >= scenario.seconds * 1000 && elapsedMs <= scenario.seconds * 1000 + 5000, "wrong duration");
  const discardedBatches = after.discarded - before.discarded;
  const delayedBatches = after.delayed - before.delayed;
  if (mode === "pressure") {
    // A queued FIN can become visible only after resume. A new session
    // must not supply the fresh echoes for this single-stream control.
    const snapshots = [trace.baseline, before, after, final];
    require(snapshots.every(s => s.backpressure === true && s.active === 1) &&
      ["opened", "closed", "refused", "discarded", "delayed"].every(key =>
        Number.isSafeInteger(before[key]) && snapshots.every(s => s[key] === before[key])) &&
      after.droppedRequests.length === 0, "device stream changed during pressure or recovery");
    require(Number.isSafeInteger(before.receiveBuffer) && before.receiveBuffer > 0 &&
      before.receiveBuffer === after.receiveBuffer && before.queued === null &&
      Number.isSafeInteger(after.queued) && after.queued > 0, "no queued device data at resume");
  }
  if (mode === "impair") {
    require(before.loss === scenario.loss && before.latencyMs === scenario.latencyMs && delayedBatches > 0,
      "loss or latency was not applied");
  }
  if (mode === "impair" || mode === "blackhole") require(discardedBatches > 0, "no batches discarded");
  const ipAcquisitions = last.ips - initial.ips;
  const retries = last.retries - initial.retries;
  const { during } = offerWindow(bursts, start, stop);
  require(during.length >= 2, "no load during impairment");
  if (scenario.mode === "ap") {
    require(during.some(b => b.retries > initial.retries + 5), "no extended unforced Wi-Fi retry");
    require(bursts.every(b => b.at >= stop || b.ips === initial.ips), "IP reacquired before AP restoration");
    require(ipAcquisitions >= 1 && bursts.some(b => b.at >= stop && b.ips > initial.ips),
      "no IP reacquisition after AP restoration");
    // A delayed reply to a pre-cut request is possible. Only a request
    // offered during the hold can prove a fresh round trip in the hold.
    const heldIDs = new Set(during.map(b => b.first));
    require(!replies.some(r => r.at < stop && heldIDs.has(r.id)), "fresh echo before AP restoration");
  } else {
    require(retries === 0 && ipAcquisitions === 0, "Wi-Fi changed during a relay-only check");
  }
  const failed = new Set();
  for (const [index, burst] of bursts.entries()) {
    require(burst.first === initial.first + index * 4, "serial gap or restart");
    if (index > 0) {
      const previous = bursts[index - 1];
      require(burst.at >= previous.at && burst.ips >= previous.ips && burst.retries >= previous.retries,
        "non-monotonic burst ledger");
    }
    for (let i = 0; i < 4; i++) if (burst.failures & (1 << i)) failed.add(burst.first + i);
  }
  const inRange = id => id >= initial.first && id < last.first + 4;
  const delivered = new Set();
  for (const { id } of received) {
    if (!inRange(id)) continue;
    require(!delivered.has(id) && !failed.has(id), "duplicate or failed delivery");
    delivered.add(id);
  }
  const dropped = new Set();
  for (const marker of after.droppedRequests) {
    require(marker.length === 16 && marker.startsWith(nonce), "foreign dropped request");
    const id = parseInt(marker.slice(8), 16);
    require(inRange(id) && !dropped.has(id) && !failed.has(id) && !delivered.has(id), "inconsistent relay drop");
    dropped.add(id);
  }
  const echoes = replies.filter(r => inRange(r.id));
  require(new Set(echoes.map(r => r.id)).size === echoes.length &&
    echoes.every(r => r.id % 4 === 1 && delivered.has(r.id)), "duplicate or unmatched echo");
  require(echoes.some(r => r.at < start), "no completed exchange before the cut");
  const challenge = trace.challenge;
  const boundary = bursts.findIndex(b => b.first + 3 === challenge?.through);
  const validBoundary = boundary >= 0 && Number.isInteger(challenge.id) &&
    challenge.id >= 0x80000000 && challenge.id <= 0xffffffff &&
    challenge.sentAt >= end && challenge.acknowledgedAt >= challenge.sentAt &&
    bursts[boundary].at <= challenge.acknowledgedAt && bursts[boundary + 1]?.at >= challenge.acknowledgedAt;
  require(validBoundary, "missing post-restoration sequence boundary");
  const returns = validBoundary ? freshReplies(echoes, challenge) : [];
  require(returns.length >= 3, "no sustained two-way recovery");
  const through = returns[2]?.at ?? Math.max(last.at, end);
  if (scenario.mode !== "ap") {
    const drain = trace.drain;
    require(drain?.first === last.first + 4 && drain.at >= Math.max(last.at, through) &&
      drain.retries === last.retries && drain.ips === last.ips,
      "missing or changed Wi-Fi counters after relay recovery");
  }
  const { maxOfferGapMs } = offerWindow(bursts, start, through);
  require(maxOfferGapMs <= 1000, "no sustained load through recovery");
  const recoveryMs = returns.length ? returns[0].at - end : null;
  require(recoveryMs !== null && recoveryMs <= 60000, "recovery deadline missed");
  if (mode === "down") {
    require(delivered.has(cut) && !echoes.some(r => r.id === cut) && after.closed > trace.baseline.closed,
      "the cut did not interrupt an exchange");
  }
  if (mode === "blackhole") {
    require(dropped.size > 0, "no successful publish seen in the blackhole");
    require(after.forwarded === before.forwarded, "traffic escaped the blackhole");
  }
  const offered = bursts.length * 4;
  const accounting = { offered, during: during.length * 4, delivered: delivered.size,
    dropped: dropped.size, failed: failed.size,
    unaccounted: offered - delivered.size - dropped.size - failed.size };
  return {
    passed: !problems.length, problems: [...new Set(problems)],
    measurement: { elapsedMs, recoveryMs, maxOfferGapMs, retries, ipAcquisitions, accounting, discardedBatches, delayedBatches,
      seed: before.seed, newConnections: final.opened - before.opened, ...trace.router },
  };
}
