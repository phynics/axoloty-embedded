// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const run = (...args) => spawnSync(process.execPath, ["check.mjs", ...args], {
  cwd: import.meta.dirname, encoding: "utf8",
});
const oracle = run("--oracle");
assert.equal(oracle.status, 0, oracle.stderr);
const rows = oracle.stdout.trim().split("\n").map(line => {
  const row = JSON.parse(line);
  return { ...row, core: "1".repeat(40), actual: { ...row.expected } };
});
assert.equal(rows.length, 125);
const dir = mkdtempSync(join(tmpdir(), "sensor-replay-"));
try {
  const file = join(dir, "control.jsonl");
  const replay = (status, message) => {
    writeFileSync(file, rows.map(row => JSON.stringify(row)).join("\n") + "\n");
    const result = run("--compare", file);
    assert.equal(result.status, status, result.stderr);
    assert.match(result.stderr, message);
  };
  replay(0, /0 mismatches in 125 observations/);
  const malformed = rows.find(row => row.name === "P3.truncated");
  assert.equal(malformed.expected.outcome, "malformedPayload");
  malformed.actual.outcome = "accepted";
  replay(1, /1 mismatches in 125 observations/);
  malformed.actual.outcome = malformed.expected.outcome;
  rows.at(-1).core = "2".repeat(40);
  replay(1, /mixed Core revisions/);
  console.log("sensor replay controls passed");
} finally {
  rmSync(dir, { recursive: true, force: true });
}
