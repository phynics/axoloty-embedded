// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import fs from "node:fs";
import { evaluateLoad, parseBurst, scenarios } from "./recovery-load-validator.mjs";

const profile = JSON.parse(fs.readFileSync(new URL("../../Profiles/esp32c6-zenoh/profile.json", import.meta.url)));
for (const scenario of scenarios) {
  assert.deepEqual(profile.qualification.requiredChecks.find(x => x.check === scenario.check),
    { check: scenario.check, artifact: "variant", records: 1, units: 1 });
}
assert.throws(() => parseBurst("load:tx 1 16 1 0", 1));
assert.throws(() => parseBurst("load:tx 5 1", 1));

function fixture(scenario) {
  const { mode, seconds, loss, latencyMs } = scenario;
  const dropping = mode === "blackhole" || mode === "impair";
  const start = 50, end = start + seconds * 1000;
  const baseline = { active: 1, opened: 1, closed: 0, discarded: 0, delayed: 0, forwarded: 10, zenoh: true, mode: "up" };
  const before = { ...baseline, mode: mode === "ap" ? "up" : mode, loss, latencyMs, monotonicMs: start };
  const after = { ...baseline, previous: before.mode, monotonicMs: end, discarded: dropping ? 1 : 0,
    droppedRequests: dropping ? ["0abcdef000000006"] : [], delayed: mode === "impair" ? 2 : 0, closed: 1 };
  const ap = mode === "ap";
  const times = Array.from({ length: seconds * 10 + 5 }, (_, i) => i * 100);
  const bursts = times.map((at, index) =>
    parseBurst(`load:tx ${index * 4 + 1} ${index === 1 ? 4 : 0} ${ap && at > end ? 2 : 1} ${ap && index > 0 ? 8 : 0}`, at));
  const recovered = bursts.slice(-3).map(b => b.first);
  const received = [1, 2, 3, 4, 5, ...recovered].map(id => ({ id }));
  const replies = [1, ...recovered].map((id, index) => ({ id, at: index ? end + index * 100 + 100 : 10 }));
  const challenge = { id: 0x80000000, sentAt: end + 30, acknowledgedAt: end + 60, through: bursts.at(-4).first + 3 };
  return { baseline, before, after, final: after, nonce: "0abcdef0", bursts, received, replies, challenge,
    drain: { ...bursts.at(-1), first: bursts.at(-1).first + 4, at: end + 500 },
    start, end, restoreRequested: end, cut: 5 };
}
for (const scenario of scenarios) {
  const trace = fixture(scenario);
  const result = evaluateLoad(scenario, trace);
  assert.equal(result.passed, true, result.problems.join(", "));
  const dropped = trace.after.droppedRequests.length;
  const offered = trace.bursts.length * 4;
  assert.deepEqual(result.measurement.accounting,
    { offered, during: scenario.seconds * 40, delivered: 8, dropped, failed: 1, unaccounted: offered - 9 - dropped });
  assert.equal(result.measurement.maxOfferGapMs, 100);
  function refuses(change) {
    const invalid = structuredClone(trace);
    change(invalid);
    assert.equal(evaluateLoad(scenario, invalid).passed, false);
  }
  if (scenario.mode !== "ap") {
    refuses(t => { delete t.drain; });
    refuses(t => { t.drain.at = t.replies.at(-1).at - 1; });
    refuses(t => { t.drain.retries++; });
    refuses(t => { t.drain.ips++; });
  }
  refuses(t => t.bursts.splice(1, 1));
  refuses(t => t.received.push({ id: 2 }));
  refuses(t => t.received.push({ id: 7 }));
  refuses(t => t.after.droppedRequests.push("0abcdef000000002"));
  refuses(t => t.replies.pop());
  refuses(t => t.replies.splice(0, 1));
  refuses(t => { t.after.previous = "wrong"; });
  refuses(t => { delete t.challenge; });
  refuses(t => { t.challenge.sentAt = t.end - 1; });
  // Multiple bursts can be buffered at restoration. Even a delayed echo
  // read after the challenge is stale if its sequence precedes the boundary.
  const buffered = structuredClone(trace);
  buffered.challenge.through = buffered.bursts.at(-3).first + 3;
  buffered.challenge.acknowledgedAt = trace.end + 170;
  const stale = evaluateLoad(scenario, buffered);
  assert.deepEqual(stale.problems, ["no sustained two-way recovery"]);
  assert.equal(stale.measurement.recoveryMs, 300);
  // A long pause just after the return must fail even within the 60 s
  // deadline. Check the gap before the first and before the third echo.
  for (const count of [3, 1]) {
    const delayed = structuredClone(trace);
    for (const burst of delayed.bursts.slice(-count)) burst.at += 50000;
    for (const reply of delayed.replies.slice(-count)) reply.at += 50000;
    if (delayed.drain) delayed.drain.at += 50000;
    const verdict = evaluateLoad(scenario, delayed);
    assert.deepEqual(verdict.problems, ["no sustained load through recovery"]);
    assert.equal(verdict.measurement.maxOfferGapMs, 50100);
  }
  // Preserve contiguous IDs while moving the same offers to the edges.
  // Neither a long tail, a late start nor an interior gap may count as load.
  for (const offset of [0, 0.5, 1]) {
    const stalled = structuredClone(trace);
    for (const b of stalled.bursts.slice(1, -4)) {
      b.at = b.at < trace.end * offset ? trace.start + 100 : trace.end - 100;
    }
    const verdict = evaluateLoad(scenario, stalled);
    assert.ok(verdict.problems.includes("no sustained load through recovery"));
    assert.equal(verdict.measurement.maxOfferGapMs, scenario.seconds * 1000 - (offset === 0.5 ? 200 : offset === 1 ? 50 : 100));
  }
  if (scenario.mode === "ap") {
    refuses(t => { for (const b of t.bursts) b.ips = 1; });
    refuses(t => { for (const b of t.bursts.slice(2)) b.ips = 2; });
    refuses(t => { for (const b of t.bursts.slice(2)) b.ips = b.at < t.end ? 2 : 3; });
    refuses(t => { t.replies.push({ id: 5, at: t.restoreRequested - 1 }); });
    refuses(t => { for (const b of t.bursts.slice(3, -4)) b.at = 200; });
    const restored = structuredClone(trace);
    // The up command may complete after the rejoin.
    restored.end += 25;
    restored.bursts.at(-5).at = restored.restoreRequested + 10;
    restored.bursts.at(-5).ips = 2;
    assert.ok(evaluateLoad(scenario, restored).passed);
  } else {
    for (const counter of ["ips", "retries"]) {
      const disrupted = structuredClone(trace);
      for (const burst of disrupted.bursts.slice(2)) burst[counter]++;
      disrupted.drain[counter]++;
      assert.deepEqual(evaluateLoad(scenario, disrupted).problems, ["Wi-Fi changed during a relay-only check"]);
    }
  }
  // A previous boot can leave a live TCP stream behind until lease expiry.
  refuses(t => { t.baseline.active = 2; });
  if (scenario.mode === "blackhole") refuses(t => { t.after.droppedRequests = []; });
  if (scenario.mode === "impair") refuses(t => { t.before.loss = 0; });
  if (scenario.mode === "down") refuses(t => { t.cut = 1; });
}
console.log("recovery-load validator tests passed");
