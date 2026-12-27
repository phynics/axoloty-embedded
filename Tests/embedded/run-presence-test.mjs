// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import fs from "node:fs";
import path from "node:path";
import { execFileSync } from "node:child_process";
import { setTimeout as sleep } from "node:timers/promises";
import { captureSerial, drainSerial } from "./serial-tools.mjs";
import { flashFirmware, runFirmware } from "./esptool-tools.mjs";
import { evaluatePresence, parsePresence, presenceMetrics, presenceOutcome, presenceTraffic } from "./presence-validator.mjs";
import { writeDeviceEvidence } from "./write-device-evidence.mjs";

const [esptool, rootA, rootB] = process.argv.slice(2);
const profile = "esp32c6-zenoh";
const check = "presence-expiry";
const repo = path.resolve(import.meta.dirname, "../..");
const read = file => JSON.parse(fs.readFileSync(file));
const lock = read(path.join(repo, "axoloty-core.lock.json")).core.revision;
const preview = process.env.AXOLOTY_PREVIEW_CORE_REVISION;
const mode = process.env.PRESENCE_MODE ?? "qualification";
const seconds = Number(process.env.SENSOR_OUTAGE_SECONDS ?? 8);
const { SENSOR_OUTAGE_STOP_COMMAND: stop, SENSOR_OUTAGE_START_COMMAND: start } = process.env;
if (!["qualification", "measure"].includes(mode) || !stop || !start ||
    !Number.isSafeInteger(seconds) || seconds < 1 || seconds > (mode === "measure" ? 120 : 30)) {
  throw new Error("invalid presence mode, outage duration or relay commands");
}
function unit(root) {
  const evidence = path.join(root, "working-evidence");
  const device = read(path.join(evidence, "device-manifest.json"));
  const size = read(path.join(root, "build/size.json"));
  if (size.profile !== profile || !size.configuration?.networkConfigured || size.coreRevision !== (preview || lock) ||
      !device.mac || !device.chipDescription) throw new Error("unexpected device, image or Core revision");
  return { root, evidence, device, size, records: [], lines: [] };
}
const a = unit(rootA), b = unit(rootB);
if (a.device.mac === b.device.mac) throw new Error("two distinct units required");
let phase = "steady", failure, validation;
let started = false;
const outage = { seconds, kind: mode === "measure" ? (process.env.PRESENCE_IMPAIRMENT ?? "relay-down") : "relay-down" };
function boot(u) {
  const controller = new AbortController();
  u.controller = controller;
  u.capture = captureSerial(u.device.device, 600, line => {
    u.lines.push(line);
    const record = parsePresence(line);
    if (record) {
      u.records.push({ ...record, phase, receivedAtMS: Date.now() });
      console.log(u === a ? "A" : "B", phase, line);
      if (u === b && record.presence === "offline") throw new Error("observer disconnected");
    }
    return false;
  }, controller.signal).then(() => {
    if (!controller.signal.aborted) failure = "serial deadline";
  }, error => { failure = error.message; });
  runFirmware(esptool, u.device.device);
}
async function stopCapture(u) {
  u.controller?.abort();
  await u.capture;
}
const count = (u, event) => u.records.filter(r => r.phase === phase && r.presence === event).length;
async function waitFor(condition, message, timeout = 65_000) {
  const deadline = Date.now() + timeout;
  while (!condition()) {
    if (failure || Date.now() >= deadline) throw new Error(failure || message);
    await sleep(50);
  }
}
function command(script) {
  execFileSync("sh", ["-c", script], { stdio: "inherit", timeout: 120_000 });
}
async function interrupt() {
  // Reset without giving the application a chance to withdraw. Leave the
  // chip in the loader until B reports expiry, without competing for A's tty.
  await stopCapture(a);
  execFileSync("python3", [esptool, "--chip", "esp32c6", "--port", a.device.device,
    "--before", "default_reset", "--after", "no_reset", "chip_id"], { stdio: "inherit", timeout: 20_000 });
  await drainSerial(a.device.device);
}
function identity(u) {
  return { device: u.device.chipDescription + ", MAC " + u.device.mac, firmwareSHA256: u.provenance?.artifact.sha256,
    firmwareRevision: u.provenance?.firmware.revision, coreRevision: u.provenance?.core.sha, firmwareImageBytes: u.size.image.bytes };
}
try {
  for (const u of [a, b]) {
    u.provenance = flashFirmware(esptool, u.device.device, u.root, u.size);
    if (u.provenance.core.sha !== (preview || lock) || !/^[0-9a-f]{40}$/.test(u.provenance.firmware?.revision)) {
      throw new Error("unexpected provenance");
    }
    await drainSerial(u.device.device);
  }
  if (a.provenance.firmware.revision !== b.provenance.firmware.revision) throw new Error("different firmware revisions");
  started = true;
  boot(b);
  await waitFor(() => count(b, "online"), "observer did not subscribe");
  boot(a);
  await waitFor(() => count(b, "associated") && count(b, "renewed") >= 2 && count(a, "sent") >= 2, "no steady state");

  phase = "down";
  outage.requestMS = Date.now();
  try {
    command(stop);
    outage.startMS = Date.now();
    await sleep(seconds * 1000);
  } finally {
    outage.endMS = Date.now();
    if (outage.startMS) outage.durationMS = outage.endMS - outage.startMS;
    phase = "recovery";
    command(start);
  }
  await waitFor(() => count(b, "renewed") >= 2 && count(a, "sent"), "no refresh after outage", 120_000);
  if (mode === "qualification") {
    phase = "silent";
    await interrupt();
    await waitFor(() => count(b, "expired"), "no lease expiry");
    phase = "return";
    boot(a);
    await waitFor(() => count(b, "announced") && count(b, "renewed") && count(a, "sent"), "no slot reuse");
    await interrupt();
    phase = "replace";
    boot(a);
    await waitFor(() => count(b, "released") && count(b, "renewed") && count(a, "sent"), "no live epoch release");
    validation = evaluatePresence({ a: a.records, b: b.records, outage });
  }
} catch (error) {
  failure = error.message || "presence run failed";
} finally {
  try {
    await Promise.all([stopCapture(a), stopCapture(b)]);
    const result = { mode, failure, outage, validation, traffic: presenceTraffic(a.records, b.records) };
    for (const [role, u] of [["a", a], ["b", b]]) {
      fs.writeFileSync(path.join(u.evidence, "presence-serial.log"), u.lines.join("\n") + "\n");
      result[role] = { ...identity(u), metrics: presenceMetrics(u.records), records: u.records };
    }
    const output = path.join(b.evidence, "presence-" + Date.now() + ".json");
    fs.writeFileSync(output, JSON.stringify(result, null, 2) + "\n");
    console.log("presence run", output, result.traffic);
  } catch (error) {
    // A failed private trace must not leave a previous pass certifiable.
    failure ??= error.message || "could not retain the presence trace";
  }
}
// Never publish command diagnostics or private settings in tracked evidence.
const outcome = presenceOutcome({ mode, started, failure, validation });
if (outcome) {
  for (const [role, u] of [["a", a], ["b", b]]) {
    const record = { schemaVersion: 1, profile, check, tier: "device", ...outcome,
      recordedAt: new Date().toISOString().slice(0, 10), ...identity(u), role, otherUnit: identity(u === a ? b : a),
      protocol: "axoloty/1 CBOR, relay reconnect, unclean reset, lease expiry, unleased control and two reboots",
      outage, validation };
    const dir = preview ? u.evidence : path.join(repo, "docs/evidence");
    console.log("presence evidence", writeDeviceEvidence(record, path.join(dir, profile + "-" + check + "-" + role + ".json")));
  }
}
if (failure != null || outcome?.status === "failed") throw new Error(failure ?? outcome.result);
