// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Write new directories only. A failed control still has a complete input
// and outcome. Never write a release record or overwrite an earlier series.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync, gunzipSync } from "node:zlib";
import { controls, generate } from "./controls.mjs";
import { captureFixture } from "./fixture.mjs";
import { faults, judgeTrial, limits, routerSeries } from "./verdict.mjs";

function replay(path, declared) {
  const bytes = readFileSync(path);
  const trace = JSON.parse(path.endsWith(".gz") ? gunzipSync(bytes) : bytes);
  return judgeTrial(trace, declared);
}

const usage = "usage: node run.mjs controls NEW_DIRECTORY | replay TRACE.json[.gz] [--fault " +
  faults.join("|") + "] [--cycles 1.." + limits.cycles + "]";
// The caller states the claim. Without options a replay demands the router
// series of 100 cycles, whatever the trace says about itself.
function declaredBy(options) {
  const declared = { ...routerSeries };
  for (let i = 0; i < options.length; i += 2) {
    if (options[i] === "--fault" && faults.includes(options[i + 1])) declared.fault = options[i + 1];
    else if (options[i] === "--cycles" && /^[1-9][0-9]*$/.test(options[i + 1]) &&
             Number(options[i + 1]) <= limits.cycles) declared.cycles = Number(options[i + 1]);
    else {
      // Keep a bad claim apart from a rejected trace, which exits 1.
      console.error(usage);
      process.exit(64);
    }
  }
  return declared;
}

const [mode, path, ...options] = process.argv.slice(2);
if (mode === "replay" && path) {
  const outcome = replay(path, declaredBy(options));
  console.log(JSON.stringify(outcome));
  if (!outcome.passed) process.exitCode = 1;
} else if (mode === "controls" && path && !options.length) {
  mkdirSync(path, { mode: 0o700 });
  const revision = execFileSync("git", ["rev-parse", "HEAD"], { cwd: import.meta.dirname, encoding: "utf8" }).trim();
  const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
  const files = ["run.mjs", "controls.mjs", "fixture.mjs", "capture.mjs", "verdict.mjs",
    "../../../Platforms/esp32c6-idf/tools/recovery-heap.mjs"];
  const runner = Object.fromEntries(files.map(file => [file, sha256(readFileSync(join(import.meta.dirname, file)))]));
  const report = { kind: "synthetic-router-controls", revision, runner, limits, outcomes: [] };
  let accepted = 0;
  for (const control of controls()) {
    const { name, expected } = control;
    const captured = await captureFixture(generate(control));
    const bytes = gzipSync(JSON.stringify(captured), { level: 1 });
    const file = name + ".json.gz";
    writeFileSync(join(path, file), bytes);
    const result = replay(join(path, file));
    const matches = expected.passed ?
      result.passed && result.cycles.length === limits.cycles && result.heapLoss === expected.heapLoss &&
        result.framesDropped === expected.drops && result.framesOversized === 0 &&
        result.observedQueueReports === expected.observedQueueReports &&
        result.conversionFailures === expected.conversionFailures &&
        result.outsideCycleDrops === expected.outsideCycleDrops &&
        result.cycles.reduce((total, c) => total + c.drops, 0) === expected.drops - expected.outsideCycleDrops :
      !result.passed && result.cycle === expected.cycle && result.observer === expected.observer &&
        result.reason === expected.reason && result.cycles.length === expected.completed &&
        result.framesDropped === null && result.framesOversized === null && result.conversionFailures === null;
    if (result.passed) accepted++;
    if (!matches) {
      console.error(name, { expected, actual: { ...result, cycles: result.cycles.length } });
      process.exitCode = 1;
    }
    report.outcomes.push({ file, sha256: sha256(bytes), expected, matches, result });
  }
  writeFileSync(join(path, "report.json"), JSON.stringify(report, null, 2) + "\n");
  console.log(report.outcomes.length, "synthetic controls,", accepted, "accepted,",
    report.outcomes.length - accepted, "rejected,", report.outcomes.filter(o => !o.matches).length, "unexpected");
} else {
  throw new Error(usage);
}
