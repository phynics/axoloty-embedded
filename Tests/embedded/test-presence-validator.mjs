// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { writeDeviceEvidence } from "./write-device-evidence.mjs";
import { failureSidecarPath } from "./evidence-record.mjs";
import { test } from "node:test";
import { evaluatePresence, parsePresence, presenceOutcome, presenceTraffic } from "./presence-validator.mjs";

function fixture() {
  const a = [], b = [];
  function owner(phase, epoch, presence, ms) {
    a.push({ phase, epoch, presence, ms, next: ms - ms % 5000 + 5000, slots: 6, rows: 0, peer: 0 });
  }
  function observer(phase, peer, presence, ms, slots, rows) {
    b.push({ phase, epoch: 100, presence, ms, next: 5000, peer, slots, rows });
  }
  owner("steady", 1, "boot", 0);
  owner("steady", 1, "online", 100);
  owner("steady", 1, "sent", 5000);
  owner("down", 1, "offline", 5500);
  owner("recovery", 1, "online", 14000);
  owner("recovery", 1, "sent", 15000);
  observer("steady", 0, "boot", 0, 0, 0);
  observer("steady", 0, "online", 100, 1, 0);
  observer("steady", 0, "control", 2100, 3, 0);
  observer("steady", 1, "announced", 2101, 7, 0);
  observer("steady", 1, "associated", 2102, 7, 1);
  observer("steady", 1, "renewed", 7000, 7, 1);
  observer("recovery", 1, "control", 16000, 7, 1);
  observer("recovery", 1, "renewed", 16001, 7, 1);
  observer("recovery", 1, "renewed", 17000, 7, 1);
  observer("silent", 1, "expired", 62005, 3, 1);
  for (const [phase, epoch, time] of [["return", 2, 67000], ["replace", 3, 79000]]) {
    owner(phase, epoch, "boot", 0);
    owner(phase, epoch, "online", 100);
    owner(phase, epoch, "sent", 5000);
    observer(phase, epoch - 1, "control", time, epoch === 2 ? 3 : 7, 1);
    observer(phase, epoch, epoch === 2 ? "announced" : "released", time + 1, 7, epoch === 2 ? 1 : 0);
    observer(phase, epoch, "renewed", time + 5000, 7, epoch === 2 ? 1 : 0);
  }
  for (const r of [...a, ...b]) Object.assign(r, { queueGaps: 0, heapMin: 7000, stackMin: 800, interval: 5000, lease: 45000 });
  return { a, b, outage: { durationMS: 8000 } };
}

test("the complete trace uses observer time and counts one publication per envelope", () => {
  const run = fixture();
  const result = evaluatePresence(run);
  assert.equal(result.expiryAgeMS, 45005);
  assert.equal(result.reconnectGapMS, 9001);
  assert.equal(result.traffic.unobservedAdvertisements, 0);
  assert.equal(result.traffic.missedPeriods, 1);
  assert.equal(result.residualAfterExpiryMS, 16996);
  assert.equal(parsePresence("boot"), null);
  assert.equal(parsePresence('log {"presence":"sent"}').presence, "sent");
  assert.throws(() => parsePresence('{"presence":"sent"'));
  run.b.pop();
  assert.equal(presenceTraffic(run.a, run.b).unobservedAdvertisements, 1);
});
for (const [label, mutate] of Object.entries({
  "missing disconnect": ({ a }) => a.splice(3, 1),
  "re-anchored schedule": ({ a }) => a[4].next++,
  "unobserved refresh": ({ a }) => a.splice(5, 1),
  "reset while reconnecting": ({ a }) => a[4].epoch++,
  "premature expiry": ({ b }) => b[9].ms -= 6,
  "late expiry": ({ b }) => b[9].ms += 100,
  "expiry during short reconnect": ({ b }) => b[6].presence = "expired",
  "control gone": ({ b }) => b[9].slots = 1,
  "delivery without tracking": ({ b }) => b[11].slots = 3,
  "wrong incarnation": ({ b }) => b[11].peer--,
  "row gone at expiry": ({ b }) => b[9].rows = 0,
  "no live release": ({ b }) => b.at(-2).rows = 1,
  "observer reboot": ({ b }) => b.at(-2).epoch++,
  "no metrics": ({ b }) => delete b[1].heapMin,
  "no outage": ({ outage }) => outage.durationMS = 0,
})) test("rejects " + label, () => {
  const run = fixture();
  mutate(run);
  assert.throws(() => evaluatePresence(run));
});

test("an attempted failure blocks an earlier presence pass until a new pass", t => {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), "presence-evidence-"));
  t.after(() => fs.rmSync(root, { recursive: true, force: true }));
  const run = { mode: "qualification", started: true, validation: evaluatePresence(fixture()) };
  assert.equal(presenceOutcome({ ...run, mode: "measure" }), null);
  assert.equal(presenceOutcome({ ...run, started: false }), null);
  assert.equal(presenceOutcome({ ...run, validation: undefined }).status, "failed");
  const failed = presenceOutcome({ ...run, failure: "private command output" });
  assert.equal(failed.status, "failed");
  assert.ok(failed.result);
  assert.ok(!JSON.stringify(failed).includes("private command output"));
  for (const role of ["a", "b"]) {
    const file = path.join(root, "presence-expiry-" + role + ".json");
    const sidecar = failureSidecarPath(file);
    writeDeviceEvidence(presenceOutcome(run), file);
    assert.equal(writeDeviceEvidence(failed, file), sidecar);
    assert.equal(JSON.parse(fs.readFileSync(file)).status, "passed");
    assert.equal(JSON.parse(fs.readFileSync(sidecar)).status, "failed");
    writeDeviceEvidence(presenceOutcome(run), file);
    assert.equal(fs.existsSync(sidecar), false);
  }
});
