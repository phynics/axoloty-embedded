// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Run the public CLI once and keep its output for inspection.
import assert from "node:assert/strict";
import { execFileSync, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { gunzipSync } from "node:zlib";
import { controls, generate } from "./controls.mjs";

const directory = process.argv[2];
assert.ok(directory, "usage: node test-runner.mjs NEW_DIRECTORY");
const runner = join(import.meta.dirname, "run.mjs");
execFileSync(process.execPath, [runner, "controls", directory], { stdio: "inherit" });
const report = JSON.parse(readFileSync(join(directory, "report.json")));
const digest = bytes => createHash("sha256").update(bytes).digest("hex");
assert.equal(report.kind, "synthetic-router-controls");
for (const file of ["fixture.mjs", "capture.mjs", "run.mjs", "controls.mjs", "verdict.mjs"]) {
  assert.equal(report.runner[file], digest(readFileSync(join(import.meta.dirname, file))));
}

// Dropping, duplicating or reordering even an unused input is a fixture
// failure. Only log arrival times may differ from the scripted records.
const cases = controls();
assert.equal(report.outcomes.length, cases.length);
const resultFor = name => report.outcomes.find(o => o.file === name + ".json.gz").result;
assert.equal(resultFor("two-drops").cycles[36].drops, 2);
assert.deepEqual(resultFor("answer-89999").worst, {
  A: { cycle: 37, elapsed: 89999 }, B: { cycle: 1, elapsed: 5999 },
});
for (const [i, control] of cases.entries()) {
  const outcome = report.outcomes[i];
  assert.equal(outcome.file, control.name + ".json.gz");
  assert.equal(outcome.matches, true, control.name);
  const bytes = readFileSync(join(directory, outcome.file));
  assert.equal(digest(bytes), outcome.sha256);
  const trace = JSON.parse(gunzipSync(bytes));
  for (const w of [trace.initial, ...trace.cycles]) {
    for (const feed of [w.A.events, w.B?.events ?? [], w.publications, w.captures]) {
      let previous = 0;
      for (const e of feed) {
        assert.ok(Number.isSafeInteger(e.arrival) && e.arrival >= previous &&
          e.arrival >= (e.applied ?? e.at ?? 0), control.name);
        previous = e.arrival;
        delete e.arrival;
      }
    }
  }
  assert.deepEqual(trace, JSON.parse(JSON.stringify(generate(control))), control.name);
}

function replay(path, expected) {
  const run = spawnSync(process.execPath, [runner, "replay", path], { encoding: "utf8" });
  assert.equal(run.status, expected.passed ? 0 : 1, run.stderr);
  assert.deepEqual(JSON.parse(run.stdout), expected);
}
// Explicit resource management needs Node 24. The development image carries
// Node 22, so remove the scratch directory by hand.
const scratch = mkdtempSync(join(tmpdir(), "sensor-trial-"));
try {
  for (const name of ["baseline", "late-answer-good-serial"]) {
    const { file, result } = report.outcomes.find(o => o.file === name + ".json.gz");
    const gz = join(directory, file);
    replay(gz, result);
    const plain = join(scratch, name + ".json");
    writeFileSync(plain, gunzipSync(readFileSync(gz)));
    replay(plain, result);
  }
} finally {
  rmSync(scratch, { recursive: true, force: true });
}
console.log("saved capture contents, digests and accepted/rejected gzip and JSON replays passed");
