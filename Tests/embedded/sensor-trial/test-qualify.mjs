// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// A temporary, entirely synthetic rig output. Exercise the same file reader,
// live accounting and replay used before the release image reaches a board.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { gzipSync } from "node:zlib";
import { synthetic } from "./controls.mjs";
import { matchesRelease, pins, replaySeries } from "./qualify.mjs";
import { gaps } from "./rig/trace.mjs";
import { hosts, judgeTrial, limits, routerSeries } from "./verdict.mjs";

const root = resolve(import.meta.dirname, "../../..");
const dir = mkdtempSync(join(tmpdir(), "trial-qualification-"));
const sha = bytes => createHash("sha256").update(bytes).digest("hex");
const revision = "a".repeat(40);
const core = JSON.parse(readFileSync(join(root, "axoloty-core.lock.json"))).core.revision;
const mac = "02:00:00:00:00:01";
const env = { SENSOR_EXPECTED_MAC: mac, SENSOR_TRIAL_RUN: dir, SENSOR_TRIAL_PROOF: dir,
  SENSOR_TRIAL_TOOLS: join(dir, "tools.json") };
const write = (name, bytes) => writeFileSync(join(dir, name), bytes);
const json = (name, value) => write(name, JSON.stringify(value));
const replay = overrides => replaySeries(root, revision, { ...env, ...overrides });
const trace = { ...synthetic(), origin: "linux-monotonic", declared: routerSeries };
const { sizes } = trace;
const origin = 10000;
const events = [{ type: "origin", record: { origin, ...routerSeries, sizes } }];
const samples = [];
for (const w of [trace.initial, ...trace.cycles]) {
  const role = w.index ? "B" : "A";
  const { events: changes, through, ...identity } = w[role];
  events.push({ type: "observer", record: { role, index: w.index,
    row: { ...identity, kind: "attached", attached: identity.attached + origin } } });
  if (!w.index) events.push({ type: "serial", record: { ...w.serial[0], at: w.serial[0].at + origin } });
  for (const c of w.captures) {
    c.role = c.source === hosts.A ? "A" : "B";
    const at = c.at + origin;
    events.push({ type: "capture", record: { ...c, at } });
    const line = `rx axoloty/1/axoloty-embedded/DSC/${c.source}/${c.id} application/cbor a0`;
    events.push({ type: "sample", record: { index: w.index, line, arrival: at } });
    samples.push({ index: w.index, source: c.source, id: c.id, arrival: at });
  }
}
const requests = gaps(trace, samples);
const report = { kind: "engineering-series", declared: routerSeries, origin, qualification: false,
  completed: 100, attempts: requests.attempts.length, ok: true, verdictPassed: true, problems: [],
  missing: [], unanswered: requests.unanswered, unobserved: 0, unmatchedSamples: 0 };
const bin = Buffer.alloc(sizes.image);
const build = { schemaVersion: 1, status: "passed", core: { sha: core, dirty: false },
  firmware: { revision, dirty: false }, selectedWireProfiles: ["axoloty1CBOR"], toolchain: { target: "esp32c6" },
  artifact: { sha256: sha(bin), byteCount: bin.length }, firmwareSha256: sha(bin) };
const size = { profile: "esp32c6-sensor-node-zenoh", platform: "esp32c6-idf", application: "sensor-node",
  transport: "zenoh-pico", coreRevision: core, enforcement: { status: "passed" },
  image: { bytes: bin.length, sha256: sha(bin) },
  configuration: { name: "production", networkConfigured: true, networkSettings: "flash", sdkconfigSha256: sha("fixture") },
  metrics: { imageBytes: sizes.image, flashTextBytes: sizes.flashText, staticRamBytes: sizes.staticRAM,
    dramBssBytes: sizes.dramBSS } };
const tools = Object.fromEntries(["zenohd", "observer", "observerBinary", "subscriber"].map(k => [k, join(dir, k)]));
const save = ({ rows = events, data = trace, live = report, provenance = build } = {}) => {
  const journal = rows.map(row => JSON.stringify(row) + "\n").join("");
  const bytes = gzipSync(JSON.stringify(data), { level: 1 });
  write("trial/events.ndjson", journal);
  write("trial/trace.json.gz", bytes);
  json("trial/report.json", { ...live, eventsSHA256: sha(journal), traceSHA256: sha(bytes) });
  json("working-evidence/build-provenance.json", provenance);
  env.SENSOR_TRIAL_SHA256 = sha(Buffer.concat(["trial/report.json", "trial/manifest.json", "board/original.json",
    "image.sha256", "working-evidence/build-provenance.json"].map(file => readFileSync(join(dir, file)))));
};
try {
  for (const name of ["board", "trial", "build", "working-evidence"]) mkdirSync(join(dir, name));
  for (const name of Object.keys(tools)) write(name, name);
  json("tools.json", tools);
  json("board/original.json", { board: { chip: "ESP32-C6", mac, span: 2097152 } });
  write("board/restored", "2097152 bytes identical to the saved flash\n");
  write("build/axoloty-swift.bin", bin);
  write("build/sdkconfig", "fixture");
  const tcp = { file: "/src/tcp_deadline.c", command: "cc -c /src/tcp_deadline.c" };
  json("build/compile_commands.json", [tcp]);
  write("build/CMakeCache.txt", "AXOLOTY_SENSOR_PROBES:BOOL=ON\nAXOLOTY_EXPERIMENTAL_PUBLISHING:STRING=off\n");
  write("working-evidence/sensor-probes.txt", "on\n");
  write("image.sha256", sha(bin) + "\n");
  json("build/size.json", size);
  json("sizes.json", sizes);
  json("trial/manifest.json", { kind: report.kind, declared: routerSeries, sizes, limits, router: "zenohd v1.10.2",
    pins: pins(root, tools, JSON.stringify(sizes)) });
  json("trial/requests.json", requests);
  json("trial/verdict.json", judgeTrial(trace));
  save();
  // A missing series must reach the actual gate before flashFirmware. This
  // fixture has no flash inputs, port or executable peer. Keep Git's config
  // paths for the CI checkout's safe.directory entry, but no trial inputs.
  const runner = spawnSync(process.execPath, [join(root, "Tests/embedded/run-sensor-node.mjs"),
    "no-device", dir, "no-peer", "no-esptool", join(root, "Profiles", size.profile, "profile.json")], {
    encoding: "utf8", env: { PATH: process.env.PATH, HOME: process.env.HOME,
      XDG_CONFIG_HOME: process.env.XDG_CONFIG_HOME, GIT_CONFIG_GLOBAL: process.env.GIT_CONFIG_GLOBAL,
      SENSOR_MODE: "recovery", SENSOR_OUTAGE_CYCLES: "100",
      SENSOR_OUTAGE_START_COMMAND: "true", SENSOR_OUTAGE_STOP_COMMAND: "true" },
  });
  assert.equal(runner.status, 1);
  assert.match(runner.stderr, /persistent router trial:/);
  const result = await replay();
  assert.equal(result.cycles, 100);
  assert.equal(result.probeSHA256, sha(bin));
  assert.equal(result.admitted, samples.length);
  const release = { ...build, artifact: { sha256: sha("release") } };
  const accepts = staged => matchesRelease(result, staged, dir);
  assert.equal(accepts(release), false);
  write("build/CMakeCache.txt", "AXOLOTY_SENSOR_PROBES:BOOL=OFF\n");
  assert.equal(accepts(release), true);
  assert.equal(accepts(build), false);
  assert.equal(accepts({ ...release, status: "failed" }), false);
  assert.equal(accepts({ ...release, firmware: { revision, dirty: true } }), false);
  assert.equal(accepts({ ...release, firmware: { revision: "b".repeat(40), dirty: false } }), false);
  assert.equal(accepts({ ...release, core: { sha: "b".repeat(40), dirty: false } }), false);
  write("build/CMakeCache.txt", "AXOLOTY_SENSOR_PROBES:BOOL=ON\nAXOLOTY_EXPERIMENTAL_PUBLISHING:STRING=off\n");
  await assert.rejects(replay({ SENSOR_TRIAL_SHA256: "" }), /set SENSOR_TRIAL_RUN/);
  await assert.rejects(replay({ SENSOR_TRIAL_SHA256: "b".repeat(64) }), /run digest/);
  await assert.rejects(replay({ SENSOR_EXPECTED_MAC: "02:00:00:00:00:02" }), /board/);
  await assert.rejects(replaySeries(root, "b".repeat(40), env), /wrong or dirty build/);
  for (const rows of [[], [tcp, tcp], [{ ...tcp, command: "cc -DAXOLOTY_PROBE_SEND_TIMEOUT=1 -c /src/tcp_deadline.c" }]]) {
    json("build/compile_commands.json", rows);
    await assert.rejects(replay(), /TCP build/);
  }
  json("build/compile_commands.json", [tcp]);
  write("subscriber", "another tool");
  await assert.rejects(replay(), /pins/);
  write("subscriber", "subscriber");
  write("trial/events.ndjson", "");
  await assert.rejects(replay(), /journal digest/);

  // Recompute the outer digests so these checks reach the evidence itself.
  for (const [edit, reason] of [
    [t => delete t.declared, /declaration/],
    [t => t.declared.cycles = 1, /declaration/],
    [t => t.declared.fault = "wifi", /declaration/],
    [t => t.cycles.pop(), /incomplete series/],
    [t => t.cycles[30].A.process = "replacement", /replaced process/],
    [t => t.cycles[30].B.watch = t.cycles[0].B.watch, /reused watch/],
    [t => t.cycles[30].serial[0].boot = "another boot", /serial boot/],
    [t => t.cycles[30].captures.pop(), /request capture/],
  ]) {
    const data = structuredClone(trace);
    edit(data);
    save({ data });
    await assert.rejects(replay(), reason);
  }
  save({ live: { ...report, ok: false } });
  await assert.rejects(replay(), /failed live report/);
  save({ provenance: { ...build, core: { sha: "b".repeat(40), dirty: false } } });
  await assert.rejects(replay(), /wrong or dirty build/);
  save({ provenance: { ...build, firmware: { revision, dirty: true } } });
  await assert.rejects(replay(), /wrong or dirty build/);
  const sample = events.find(e => e.type === "sample");
  save({ rows: events.filter(e => e !== sample) });
  await assert.rejects(replay(), /independent request/);
  save({ rows: [...events, { type: "sample", record: { ...sample.record, index: 1 } }] });
  await assert.rejects(replay(), /subscriber without matching/);
  save({ rows: events.filter(e => e.type !== "capture") });
  await assert.rejects(replay(), /journal relay/);
  save();
  json("trial/requests.json", { ...requests, attempts: [] });
  await assert.rejects(replay(), /request accounting/);
  write("build/axoloty-swift.bin", "wrong image");
  await assert.rejects(replay(), /probe image/);
  console.log("Zenoh persistent router trial: synthetic series, provenance and independent capture checks passed");
} finally {
  rmSync(dir, { recursive: true, force: true });
}
