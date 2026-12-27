// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { isDeepStrictEqual } from "node:util";
import { discoverFixtures } from "./discover.mjs";
import { boundaryFixtures } from "./boundaries.mjs";

const [mode, path, report] = process.argv.slice(2);
const lines = text => text.trim().split("\n").map(line => JSON.parse(line));
const saved = mode === "--compare" ? lines(readFileSync(path, "utf8")) : [];
const core = report && JSON.parse(readFileSync(report, "utf8")).core.sha;
let total = 0, failures = 0;
let traceCore;
for (const transport of ["zenoh", "mqtt"]) {
  for (const [suite, fixtures] of [["discover", discoverFixtures(transport)], ["boundaries", boundaryFixtures(transport)]]) {
    if (mode === "--oracle") {
      for (const fixture of fixtures) console.log(JSON.stringify(fixture));
      continue;
    }
    let observations;
    if (mode === "--run") {
      const result = spawnSync(`${path}/${transport}/probe`, [transport, suite], {
        encoding: "utf8", stdio: ["pipe", "pipe", "inherit"],
        input: fixtures.map(row => JSON.stringify(row)).join("\n") + "\n",
      });
      assert.equal(result.status, 0, `${transport} probe failed`);
      observations = lines(result.stdout);
      assert.equal(observations.length, fixtures.length);
    }
    for (const [index, fixture] of fixtures.entries()) {
      const row = observations ? { ...fixture, core, actual: observations[index] } : saved.shift();
      const { actual, expected, core: revision, ...input } = row;
      assert.deepEqual({ ...input, expected }, fixture);
      assert.match(revision, /^[0-9a-f]{40}$/);
      traceCore ??= revision;
      assert.equal(revision, traceCore, "mixed Core revisions in one trace");
      if (observations) console.log(JSON.stringify(row));
      const mismatch = !isDeepStrictEqual(actual, expected);
      total++;
      if (mismatch) {
        failures++;
        console.error(`${transport} ${fixture.phase} ${fixture.name}: expected ${JSON.stringify(expected)}, got ${JSON.stringify(actual)}`);
      }
    }
  }
}
assert.equal(saved.length, 0);
if (mode !== "--oracle") {
  console.error(`sensor conformance: ${failures} mismatches in ${total} observations`);
  if (failures) process.exitCode = 1;
}
