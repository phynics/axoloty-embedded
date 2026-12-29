// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import fs from "node:fs";
import { checkLoadBuild, loadBuildReport, loadTiming } from "./recovery-load-timing.mjs";
import { evaluateLoad, offerWindow, parseBurst, pressure, scenarios } from "./recovery-load-validator.mjs";

const profile = JSON.parse(fs.readFileSync(new URL("../../Profiles/esp32c6-zenoh/profile.json", import.meta.url)));
for (const scenario of scenarios) {
  assert.deepEqual(profile.qualification.requiredChecks.find(x => x.check === scenario.check),
    { check: scenario.check, artifact: "variant", records: 1, units: 1 });
}
assert.throws(() => parseBurst("load:tx 1 16 1 0", 1));
assert.throws(() => parseBurst("load:tx 5 1", 1));

// The host must select the evidence destination before the first UART
// line. Losing USB at boot must not turn a diagnostic into qualification.
const provenance = { artifact: { sha256: "c".repeat(64) } };
const commands = timed => ["network_bootstrap.c", "zenoh_carrier_scenario_device.c"].map(file => ({
  file: "/src/" + file,
  command: "cc -DAXOLOTY_QUALIFICATION_CARRIER_SCENARIO=1" + (timed ? " -DAXOLOTY_LOAD_TIMING=1" : "")
}));
const diagnostic = loadBuildReport(commands(true), provenance);
const ordinary = loadBuildReport(commands(false), provenance);
assert.deepEqual(checkLoadBuild(diagnostic, "1"), { image: { sha256: provenance.artifact.sha256 }, timing: true });
assert.equal(checkLoadBuild(ordinary).timing, false);
assert.throws(() => checkLoadBuild(diagnostic));
assert.throws(() => checkLoadBuild(ordinary, "1"));
assert.throws(() => checkLoadBuild(ordinary, "yes"));
assert.throws(() => checkLoadBuild({ timing: false }));
assert.throws(() => loadBuildReport([], provenance));
assert.throws(() => loadBuildReport([commands(true)[0], commands(false)[1]], provenance));

// Original failure. Keep the adjacent report interval distinct from the
// interval clipped to the beginning of the hold.
const gap = [{ at: 9644 }, { at: 17752 }];
assert.equal(offerWindow(gap, 9644, 17753).maxOfferGapMs, 8108);
assert.equal(offerWindow(gap, 9666, 17753).maxOfferGapMs, 8086);

// Identical host gap, once with a stalled host and once with a slow publish.
// The retry overlaps the load task. Its time must not be subtracted again.
for (const hostStalled of [true, false]) {
  const timing = loadTiming();
  timing.onRead(1000, 1010);
  timing.burst(1, "2000000 5 5 5 5 0 0 0 0 0 0 0 0 0", 1100);
  if (!hostStalled) {
    for (let us = 26010; us < 8108000; us += 25000) timing.onRead(us, us + 10);
  }
  timing.onRead(8109000, 8109010);
  timing.retry("load:retry 1 2050000 35000");
  const end = hostStalled ? 2108000 : 10108000;
  const publish = hostStalled ? 1000 : 8001000;
  timing.burst(5, [end, publish, 100, 100, 100, 2, 200, 200, 0, 0, 5000, 100, 200, 100000].join(" "), 8109100);
  const { intervals, maximaUs, missingRetries } = timing.report(2);
  assert.equal(maximaUs.hostGap, 8108000);
  assert.equal(maximaUs.deviceGap, end - 2000000);
  assert.equal(maximaUs.publish, publish);
  assert.equal(maximaUs.readPause > 8000000, hostStalled);
  assert.equal(maximaUs.readCall, 10);
  assert.equal(maximaUs.readToLedger, 90);
  assert.equal(maximaUs.retry, 35000);
  assert.equal(missingRetries, 1);
  assert.equal(intervals[1].hostMinusDevice, hostStalled ? 8000000 : 0);
  assert.equal(intervals[1].remainder, 1000);
  assert.deepEqual(intervals[1].poll, [200, 200]);
  assert.throws(() => timing.retry("load:retry 1 2050000 35000"));
  assert.throws(() => timing.burst(9, "10 20", 8200000));
  assert.throws(() => timing.burst(9, "10 1 2 3 4 1 0 0 0 0 0 0 0 0", 8200000));
}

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
  for (const gapMs of [1000, 1001]) {
    const boundary = structuredClone(trace);
    for (const burst of boundary.bursts.slice(-3)) burst.at += gapMs - 100;
    for (const reply of boundary.replies.slice(-3)) reply.at += gapMs - 100;
    boundary.drain.at += gapMs - 100;
    const verdict = evaluateLoad(scenario, boundary);
    assert.equal(verdict.measurement.maxOfferGapMs, gapMs);
    assert.deepEqual(verdict.problems, gapMs === 1000 ? [] : ["no sustained load through recovery"]);
  }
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
assert.ok(!scenarios.some(s => s.check === pressure.check));
const paused = fixture(pressure);
Object.assign(paused.baseline, { backpressure: true, refused: 0 });
Object.assign(paused.before, { backpressure: true, receiveBuffer: 2304, queued: null, refused: 0 });
Object.assign(paused.after, { backpressure: true, receiveBuffer: 2304, queued: 1152, refused: 0, closed: 0 });
paused.final = { ...paused.after };
assert.ok(evaluateLoad(pressure, paused).passed);
for (const change of [{ active: 0 }, { opened: 2, closed: 1 }, { refused: 1 }]) {
  const late = { ...paused, final: { ...paused.final, ...change } };
  assert.ok(!evaluateLoad(pressure, late).passed);
}
for (const change of [{ queued: 0 }, { queued: null }, { closed: 1 }, { active: 0 }, { opened: 2 },
                      { backpressure: false }, { receiveBuffer: 0 }, { refused: 1 }, { discarded: 1 }]) {
  const bad = structuredClone(paused);
  Object.assign(bad.after, change);
  assert.ok(!evaluateLoad(pressure, bad).passed);
}
console.log("recovery-load validator tests passed");
