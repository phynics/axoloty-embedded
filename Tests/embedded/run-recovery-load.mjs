// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// One flash, one independent receiver, one UART ledger. See docs/recovery-load.md.
import fs from "node:fs";
import path from "node:path";
import { spawn, execFile } from "node:child_process";
import { promisify } from "node:util";
import { createInterface } from "node:readline";
import { setTimeout as sleep } from "node:timers/promises";
import { flashFirmware, runFirmware } from "./esptool-tools.mjs";
import { drainSerial, captureSerial } from "./serial-tools.mjs";
import { writeEvidenceRecord } from "./evidence-record.mjs";
import { evaluateLoad, freshReplies, offerWindow, parseBurst, pressure, scenarios } from "./recovery-load-validator.mjs";
import { checkLoadBuild, loadTiming } from "./recovery-load-timing.mjs";
import { parseRouterLog } from "./router-session-analyzer.mjs";

const [device, root, frameIO, esptool, socket, endpoint, selection] = process.argv.slice(2);
const diagnostic = selection === pressure.check;
const selected = diagnostic ? [pressure] :
  scenarios.filter(s => selection === "sweep" ? s.mode !== "ap" : selection === s.check);
if (!device || !endpoint || !selected.length) {
  console.error("usage: run-recovery-load.mjs DEVICE ROOT FRAME_IO ESPTOOL CONTROL_SOCKET tcp/HOST:PORT sweep|CHECK");
  process.exit(64);
}
const { AXOLOTY_AP_UP_COMMAND: apUp, AXOLOTY_AP_DOWN_COMMAND: apDown, AXOLOTY_ROUTER_LOG: routerLog } = process.env;
if (selection === "wifi-unforced" && (!apUp || !apDown)) {
  console.error("wifi-unforced requires AXOLOTY_AP_DOWN_COMMAND and AXOLOTY_AP_UP_COMMAND");
  process.exit(69);
}
// Export AXOLOTY_LOAD_TIMING=1 for both the private build and this run.
// Timing logs stay in the unique run directory, including failed attempts.
const evidence = path.join(root, "working-evidence");
const build = checkLoadBuild(JSON.parse(fs.readFileSync(path.join(evidence, "recovery-load-build.json"), "utf8")),
  process.env.AXOLOTY_LOAD_TIMING);
const timing = build.timing ? loadTiming() : null;
const unit = JSON.parse(fs.readFileSync(path.join(evidence, "device-manifest.json"), "utf8"));
if (!unit.queried || !unit.mac || unit.device !== device || unit.chip !== "esp32c6") throw new Error("query this unit first");
const logs = fs.mkdtempSync(path.join(evidence, "recovery-load-"));
const target = path.resolve(import.meta.dirname, "../../docs/evidence");
const now = () => Math.floor(performance.now());
const execute = promisify(execFile);
async function control(mode, options = {}) {
  const { stdout } = await execute("python3",
    [path.join(import.meta.dirname, "tcp-relay.py"), "--control", socket, mode,
      "--loss", String(options.loss ?? 0), "--latency-ms", String(options.latencyMs ?? 0)],
    { encoding: "utf8", timeout: 8000 });
  return JSON.parse(stdout);
}
async function runAP(command) {
  try {
    await execute("sh", ["-c", command], { timeout: 30000 });
  } catch {
    throw new Error("AP control failed");
  }
}
const state = await control("status");
if (!state.zenoh || state.mode !== "up") throw new Error("start the isolated --zenoh relay in up mode");
if (diagnostic !== Boolean(state.backpressure) || (diagnostic && !build.timing)) {
  throw new Error("pressure-9s requires a dedicated --backpressure relay and a timing build");
}
if (!routerLog) {
  console.error("AXOLOTY_ROUTER_LOG must name the dedicated router debug log");
  process.exit(69);
}
fs.accessSync(routerLog, fs.constants.R_OK);
// flashFirmware compares the staged image digest to build.image.sha256
// before invoking esptool, even if USB never delivers a boot marker.
const provenance = flashFirmware(esptool, device, root, build);
// Flashing leaves the board in its bootloader. A previous boot's TCP stream
// can still be waiting for router lease expiry, even after a successful flash.
// Keep it out of this run's relay counters and lease-expiry window.
const idleDeadline = now() + 20000;
for (;;) {
  const idle = await control("status");
  if (!idle.zenoh || idle.mode !== "up") throw new Error("relay changed during flash");
  if (idle.active === 0) break;
  if (now() >= idleDeadline) throw new Error("prior relay connection did not close before boot");
  await sleep(250);
}
const base = {
  schemaVersion: 1, profile: "esp32c6-zenoh", tier: "device",
  device: `${unit.chipDescription}, MAC ${unit.mac}`,
  firmwareSHA256: provenance.artifact.sha256, firmwareRevision: provenance.firmware.revision,
  coreRevision: provenance.core.sha,
};

let failure, nonce, ready = false, pendingCut, restoreAP = false;
const bursts = [], replies = [], received = [];
let nextChallenge = 0x80000000, challenge;
const controller = new AbortController();
const fail = message => { failure ??= message; };
for (const signal of ["SIGINT", "SIGTERM"]) process.on(signal, () => fail(signal));

async function waitFor(condition, timeout, label) {
  const deadline = now() + timeout;
  while (!failure && !condition()) {
    if (now() >= deadline) throw new Error(label);
    await sleep(25);
  }
  if (failure) throw new Error(failure);
}

function serial(line) {
  fs.appendFileSync(path.join(logs, "serial.log"), `${now()} ${line}\n`);
  if (line.startsWith("load:boot ")) {
    const boot = /^load:boot ([0-9a-f]{8})( timing)?$/.exec(line);
    if (nonce || !boot) fail("bad boot marker or reboot");
    else if (Boolean(boot[2]) !== build.timing) fail("AXOLOTY_LOAD_TIMING differs from firmware");
    else nonce = boot[1];
  } else if (timing && line.startsWith("load:retry ")) {
    timing.retry(line);
  } else if (line.startsWith("load:tx ")) {
    const split = timing ? line.indexOf(" time ") : -1;
    const burst = parseBurst(split < 0 ? line : line.slice(0, split), now());
    if (timing) timing.burst(burst.first, split < 0 ? undefined : line.slice(split + 6), Math.floor(performance.now() * 1000));
    if (!nonce || burst.first !== 1 + bursts.length * 4) fail("serial gap or reboot");
    bursts.push(burst);
  } else if (/^load:rx \d+$/.test(line)) {
    const id = Number(line.slice(8));
    if (id < 0x80000000) {
      replies.push({ id, at: now() });
    } else if (id === challenge?.id && challenge.through === undefined) {
      // The board polls replies after reporting each four-request burst.
      // Serial order gives an exact upper bound on all earlier requests,
      // even if many lines arrived in one buffered read.
      challenge.through = bursts.at(-1).first + 3;
      challenge.acknowledgedAt = now();
    }
  } else if (nonce && /ESP-ROM:|Guru Meditation|panic'ed|^load:/.test(line)) {
    fail("reboot, panic or malformed UART record");
  }
  return Boolean(failure);
}

const peer = spawn(frameIO, [endpoint, "bench/ax107/request"], { stdio: ["pipe", "pipe", "inherit"] });
peer.on("error", error => fail(error.message));
peer.stdin.on("error", error => fail(error.message));
peer.on("exit", () => fail("receiver exited"));
createInterface({ input: peer.stdout }).on("line", async line => {
  if (line === "ready") { ready = true; return; }
  const match = /^rx bench\/ax107\/request \S+ (4158313037([a-f0-9]{8})([a-f0-9]{8}))$/.exec(line);
  if (!match || received.length >= 50000) { fail("unexpected sample or receiver limit"); return; }
  const id = parseInt(match[3], 16);
  received.push({ id, nonce: match[2], at: now() });
  if (id % 4 !== 1) return;
  if (pendingCut) {
    // Defer just this reply until the cut completes. Keep draining both
    // the observer and the UART while the control command runs.
    const trace = pendingCut;
    pendingCut = null;
    trace.cut = id;
    try {
      trace.before = await control("down");
    } catch (error) { fail(error.message); return; }
  }
  peer.stdin.write(`put bench/ax107/reply ${match[1]}\n`);
});

async function measure(scenario, trace) {
  const begin = bursts.length;
  await waitFor(() => replies.filter(r => r.id > begin * 4).length >= 4, 30000, "no baseline echoes");
  if (received.some(r => r.nonce !== nonce)) throw new Error("foreign boot nonce on the relay");
  trace.nonce = nonce;
  trace.baseline = await control("status");
  const routerOffset = fs.statSync(routerLog).size;
  if (scenario.mode === "ap") {
    trace.before = trace.baseline;
    restoreAP = true;
    await runAP(apDown);
  } else if (scenario.mode === "down") {
    pendingCut = trace;
    await waitFor(() => trace.before, 10000, "no request cut");
  } else {
    trace.before = await control(scenario.mode, scenario);
  }
  trace.start = now();
  await waitFor(() => now() >= trace.start + scenario.seconds * 1000, scenario.seconds * 1000 + 5000, "hold timed out");
  if (restoreAP) {
    trace.restoreRequested = now();
    await runAP(apUp);
    restoreAP = false;
  }
  trace.end = now();
  trace.after = await control("up");
  if (scenario.mode !== "ap") trace.end = now();
  // A reserved ID sent only after restoration cannot already be in either
  // receive buffer. Repeat until the device has a working subscription.
  trace.challenge = challenge = { id: nextChallenge++, sentAt: now() };
  let nextSend = 0;
  await waitFor(() => {
    if (challenge.through !== undefined) return freshReplies(replies, challenge).length >= 3;
    if (now() >= nextSend) {
      peer.stdin.write(`put bench/ax107/reply 4158313037${nonce}${challenge.id.toString(16)}\n`);
      nextSend = now() + 250;
    }
    return false;
  }, 62000, "no fresh replies after return");
  challenge = undefined;
  const stop = bursts.length;
  await sleep(1000); // collect late arrivals without counting another offer
  if (failure) throw new Error(failure);
  // The board samples Wi-Fi before reading replies. The next burst has
  // the first counter snapshot guaranteed to follow the third fresh echo.
  trace.drain = bursts[stop];
  trace.final = await control("status");
  {
    const log = fs.readFileSync(routerLog);
    const delta = log.subarray(routerOffset).toString().replace(/\x1b\[[0-9;]*m/g, "");
    const expiries = delta.split("\n").filter(line => line.includes("expired after") &&
      trace.final.peers.some(peer => line.includes(`=> tcp/${peer}:`))).length;
    const { version, sessions, routerStarts } = parseRouterLog(log.toString());
    if (version !== "1.10.2" || routerStarts.length !== 1 ||
        !sessions.some(session => trace.final.peers.includes(session.peer) && session.openedAt !== null)) {
      throw new Error("expected a dedicated zenohd 1.10.2 debug log with a relayed session");
    }
    trace.router = { routerVersion: version, leaseExpiries: expiries };
  }
  trace.bursts = bursts.slice(begin, stop);
  trace.received = received.filter(r => r.id > begin * 4 && r.id <= stop * 4);
  trace.replies = replies.filter(r => r.id > begin * 4 && r.id <= stop * 4);
  if (received.some(r => r.nonce !== nonce)) throw new Error("foreign boot nonce");
  return evaluateLoad(scenario, trace);
}

let capture;
try {
  await drainSerial(device);
  capture = captureSerial(device, 900, serial, controller.signal,
    timing ? { onRead: timing.onRead, maxBytes: 4 * 1024 * 1024 } : {}).then(() => fail("monitor ended"), e => fail(e.message));
  await waitFor(() => ready, 20000, "receiver readiness deadline");
  runFirmware(esptool, device);
  for (const scenario of selected) {
    const { check } = scenario;
    const trace = { scenario };
    let result;
    console.log(`recovery-load: starting ${check}`);
    try {
      result = await measure(scenario, trace);
    } catch (error) {
      result = { passed: false, problems: [error.message] };
      if (trace.start !== undefined) {
        const { maxOfferGapMs } = offerWindow(bursts, trace.start, now());
        result.measurement = { maxOfferGapMs };
      }
      fail(error.message);
    }
    const record = { ...base, check, recordedAt: new Date().toISOString().slice(0, 10),
      protocol: "Zenoh carrier, four numbered requests per burst, one host echo per burst, one boot",
      impairment: scenario, measurement: result.measurement, status: result.passed ? "passed" : "failed",
      result: result.passed ? `three fresh round trips, first in ${result.measurement.recoveryMs} ms` : result.problems.join(", ") };
    if (!result.passed) { record.reason = record.result; process.exitCode = 1; }
    fs.writeFileSync(path.join(logs, `${check}.json`), JSON.stringify({ trace, result }));
    if (build.timing) {
      fs.writeFileSync(path.join(logs, "diagnostic-" + check + ".json"), JSON.stringify(record));
    } else {
      writeEvidenceRecord(record, path.join(target, `${base.profile}-${check}.json`));
    }
    console.log(`${check}: ${JSON.stringify(result)}`);
    if (failure) break;
  }
} finally {
  controller.abort();
  if (peer.exitCode === null && !peer.signalCode) peer.kill("SIGTERM");
  if (capture) await capture;

  try {
    if (restoreAP) await runAP(apUp);
  } finally {
    try {
      await control("up");
    } finally {
      fs.writeFileSync(path.join(logs, "ledgers.json"), JSON.stringify({ bursts, received, replies }));
      if (timing) {
        const report = timing.report(bursts.at(-1)?.retries ?? 0);
        fs.writeFileSync(path.join(logs, "timing.json"), JSON.stringify(report));
        console.log("recovery-load timing maxima (us)", report.maximaUs);
      }
      console.log(`recovery-load logs: ${logs}`);
    }
  }
}
