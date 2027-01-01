// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// A declared fault kind and cycle count. The router series keeps its 100
// cycles unless the caller states another claim. Synthetic records only.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { synthetic } from "./controls.mjs";
import { captureFixture } from "./fixture.mjs";
import { declaration, judgeTrial, limits, routerSeries } from "./verdict.mjs";

const capture = options => captureFixture(synthetic(null, options));
const pilot = { fault: "router", cycles: 1 }, cut = { fault: "wifi", cycles: 1 };
function rejected(verdict, reason, cycle, observer = null) {
  assert.deepEqual([verdict.passed, verdict.reason, verdict.cycle, verdict.observer], [false, reason, cycle, observer]);
}

// The default is unchanged and a trace cannot shorten it.
assert.deepEqual(declaration(), routerSeries);
assert.deepEqual(routerSeries, { fault: "router", cycles: limits.cycles });
const full = await capture();
assert.deepEqual(judgeTrial(full).declared, routerSeries);
assert.equal(judgeTrial(full).passed, true);
const one = await capture(pilot);
rejected(judgeTrial(one), "incomplete series", 2);
rejected(judgeTrial({ ...one, declared: pilot }), "declaration", 0);
rejected(judgeTrial({ ...full, declared: pilot }), "declaration", 0);

// One declared router cycle. No median exists for fewer than 100 cycles.
const short = judgeTrial({ ...one, declared: pilot }, pilot);
assert.equal(short.passed, true);
assert.deepEqual(short.declared, pilot);
assert.equal(short.cycles.length, 1);
assert.equal(short.heapLoss, null);
assert.deepEqual(short.worst, { A: { cycle: 1, elapsed: 5999 }, B: { cycle: 1, elapsed: 5999 } });
rejected(judgeTrial(full, pilot), "cycle order", 2);
rejected(judgeTrial(await capture({ cycles: 2 }), { fault: "router", cycles: 3 }), "incomplete series", 3);
rejected(judgeTrial({ ...one, declared: routerSeries }, pilot), "declaration", 0);
const lowHeap = await capture(pilot);
lowHeap.cycles[0].serial.at(-1).minimumFreeHeap = limits.freeHeap - 1;
rejected(judgeTrial(lowHeap, pilot), "heap floor", 1);

// One access point cut. The fault kind belongs to the claim, not the trace.
const wifi = await capture(cut);
const accepted = judgeTrial(wifi, cut);
assert.equal(accepted.passed, true, JSON.stringify(accepted));
assert.deepEqual(accepted.declared, cut);
const w0 = wifi.cycles[0];
assert.equal(w0.start - w0.down, limits.wifiHold);
assert.equal(accepted.cycles[0].A.elapsed, 5999);
assert.equal(accepted.cycles[0].A.budgetElapsed, 5999 + w0.t0 - w0.start);
assert.ok(w0.A.events.filter(e => e.kind === "discover" && e.committed < w0.t0).length >= 3);
rejected(judgeTrial(wifi), "fault kind", 1);
rejected(judgeTrial(wifi, pilot), "fault kind", 1);
rejected(judgeTrial(one, cut), "fault kind", 1);
rejected(judgeTrial(await capture({ fault: "wifi", cycles: 2 }), cut), "cycle order", 2);
assert.equal(judgeTrial(await capture({ fault: "wifi", cycles: 2 }), { fault: "wifi", cycles: 2 }).passed, true);

const edits = {
  "short hold": [w => w.down++, "access point interval"],
  "return after the budget": [w => { w.start = w.t0 - limits.deadline; w.down = w.start - limits.wifiHold; w.stop = w.down; },
    "access point interval"],
  "unsettled": [w => w.residual = 1, "resource settlement"],
  "no clock": [w => w.clock = null, "clock alignment"],
  "announcement before return": [w => w.serial.find(s => s.kind === "announced").at = w.t0 - 1, "session announcement"],
  "no session end": [w => w.serial = w.serial.filter(s => s.kind !== "ended"), "session announcement"],
  "oversize": [w => w.serial.at(-1).framesOversized = 1, "oversize"],
  "missing stale": [w => { w.A.events = w.A.events.filter(e => e.kind !== "stale");
    for (const e of w.A.events) e.generation--; }, "missing stale", "A"],
  "request without capture": [w => w.captures.shift(), "request capture", "A"],
  "capture without request": [w => w.captures.push({ ...w.captures[0], id: "50000000-0000-4000-8000-999999999999" }),
    "unmatched request capture", "A"],
  "send before return": [w => w.publications[0].deviceAt = w.t0 - w.clock.offset, "publication time", "A"],
  "late B": [w => w.B.attached = w.start + limits.deadline, "attachment", "B"],
  "early B": [w => w.B.attached = w.t0 - 1, "attachment", "B"],
  "unanswered B": [w => w.B.events = w.B.events.filter(e => e.kind !== "resolve"), "missing qualifying round", "B"],
  "replaced A": [w => w.A.watch = "other", "replaced watch", "A"],
};
for (const [name, [edit, reason, observer]] of Object.entries(edits)) {
  const trace = await capture(cut);
  edit(trace.cycles[0]);
  rejected(judgeTrial(trace, cut), reason, 1, observer ?? null);
}
// The budget runs from the up request. A slow activation spends it, and
// the exchange is reported against both boundaries.
const slow = await capture(cut);
const sw = slow.cycles[0];
sw.start -= 400; sw.down -= 400; sw.stop -= 400;
sw.serial[0].at -= 350;
const measured = judgeTrial(slow, cut);
assert.equal(measured.passed, true, JSON.stringify(measured));
assert.deepEqual([measured.cycles[0].A.elapsed, measured.cycles[0].A.budgetElapsed], [5999, 5999 + 490]);

for (const bad of [null, {}, { fault: "router" }, { fault: "power", cycles: 1 }, { fault: "wifi", cycles: 0 },
  { fault: "router", cycles: 101 }, { fault: "router", cycles: 1.5 }]) {
  assert.throws(() => judgeTrial(one, bad), RangeError);
}

// The command line states the same claim.
const scratch = mkdtempSync(join(tmpdir(), "sensor-trial-declared-"));
const runner = join(import.meta.dirname, "run.mjs");
function replay(trace, options, status) {
  const path = join(scratch, "trace.json");
  writeFileSync(path, JSON.stringify(trace));
  const run = spawnSync(process.execPath, [runner, "replay", path, ...options], { encoding: "utf8" });
  assert.equal(run.status, status, run.stderr);
  return status > 1 ? null : JSON.parse(run.stdout);
}
try {
  assert.equal(replay(one, [], 1).reason, "incomplete series");
  assert.equal(replay(one, ["--cycles", "1"], 0).passed, true);
  assert.equal(replay(wifi, ["--fault", "wifi", "--cycles", "1"], 0).passed, true);
  assert.equal(replay(wifi, ["--cycles", "1"], 1).reason, "fault kind");
  replay(one, ["--cycles", "0"], 64);
  replay(one, ["--cycles", "101"], 64);
  replay(one, ["--fault", "power"], 64);
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
console.log("declared router and Wi-Fi claims:", Object.keys(edits).length, "Wi-Fi rejections, default series unchanged");
