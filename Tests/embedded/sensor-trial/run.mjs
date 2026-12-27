// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Write new directories only. A failed control still has a complete input
// and outcome. Never write a release record or overwrite an earlier series.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { gzipSync, gunzipSync } from "node:zlib";
import { controls, generate } from "./controls.mjs";
import { judgeTrial, limits } from "./verdict.mjs";

const [mode, path] = process.argv.slice(2);
if (mode === "replay" && path) {
  const bytes = readFileSync(path);
  const trace = JSON.parse(path.endsWith(".gz") ? gunzipSync(bytes) : bytes);
  const outcome = judgeTrial(trace);
  console.log(JSON.stringify(outcome));
  if (!outcome.passed) process.exitCode = 1;
} else if (mode === "controls" && path) {
  mkdirSync(path, { mode: 0o700 });
  const revision = execFileSync("git", ["rev-parse", "HEAD"], { cwd: import.meta.dirname, encoding: "utf8" }).trim();
  const sha256 = bytes => createHash("sha256").update(bytes).digest("hex");
  const files = ["run.mjs", "controls.mjs", "verdict.mjs", "../../../Platforms/esp32c6-idf/tools/recovery-heap.mjs"];
  const runner = Object.fromEntries(files.map(file => [file, sha256(readFileSync(join(import.meta.dirname, file)))]));
  const report = { kind: "synthetic-router-controls", revision, runner, limits, outcomes: [] };
  let accepted = 0;
  for (const control of controls()) {
    const { name, expected } = control;
    const bytes = gzipSync(JSON.stringify(generate(control)), { level: 1 });
    const file = name + ".json.gz";
    writeFileSync(join(path, file), bytes);
    const result = judgeTrial(JSON.parse(gunzipSync(bytes)));
    const matches = expected.passed ?
      result.passed && result.framesDropped === expected.drops && result.cycles.length === limits.cycles &&
        result.cycles.reduce((total, c) => total + c.drops, 0) === expected.drops :
      !result.passed && result.cycle === expected.cycle && result.observer === expected.observer &&
        result.reason === expected.reason && result.framesDropped === null;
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
  throw new Error("usage: node run.mjs controls NEW_DIRECTORY | replay TRACE.json[.gz]");
}
