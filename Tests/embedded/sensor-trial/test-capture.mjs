// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import { drainWindow } from "./capture.mjs";
import { synthetic } from "./controls.mjs";
import { judgeTrial } from "./verdict.mjs";

// No source can finish before the other four have entered their read.
// A serial-first or B-after-A implementation cannot finish this replay.
const trace = synthetic();
const original = trace.cycles[0];
const window = { ...original, A: { ...original.A, events: [] }, B: { ...original.B, events: [] },
  serial: [], publications: [], captures: [] };
const ready = Promise.withResolvers();
let started = 0, tick = original.stop - 100;
async function* stream(name) {
  if (++started === 5) ready.resolve();
  await ready.promise;
  const records = original[name].events ?? original[name];
  for (const record of records) {
    if (name === "serial") {
      tick = record.at;
      yield { ...record, at: -1 };
    } else yield record;
  }
}
const streams = Object.fromEntries(["A", "B", "serial", "publications", "captures"].map(k => [k, stream(k)]));
trace.cycles[0] = await drainWindow(window, streams, () => tick);
assert.deepEqual(window.serial, original.serial);
assert.ok(window.A.events.every(e => Number.isSafeInteger(e.arrival)));
assert.equal(judgeTrial(trace).passed, true);
console.log("concurrent observer, serial and capture replay passed");
