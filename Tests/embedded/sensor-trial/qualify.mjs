// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Offline half of the Zenoh sensor's recovery check. Nothing in the private
// run selects the candidate revision, the required claim or the expected unit.
import { execFileSync } from "node:child_process";
import { createHash } from "node:crypto";
import { createReadStream, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { createInterface } from "node:readline";
import { isDeepStrictEqual as same } from "node:util";
import { gunzipSync } from "node:zlib";
import { gaps } from "./rig/trace.mjs";
import { hosts, judgeTrial, limits, routerSeries } from "./verdict.mjs";

const profile = "esp32c6-sensor-node-zenoh";
const digest = bytes => createHash("sha256").update(bytes).digest("hex");
const read = (...parts) => readFileSync(join(...parts));
const json = (...parts) => JSON.parse(read(...parts));
class Refusal extends Error {}
function need(ok, reason) {
  if (!ok) throw new Refusal("persistent router trial: " + reason);
}

// Match the exact inputs pinned by rig/drive.mjs. Never use paths supplied
// by the manifest to locate sources or executables.
export function pins(root, tools, sizes) {
  const files = ["serial-tools.mjs", "sensor-trial/capture.mjs", "sensor-trial/verdict.mjs",
    ...["drive", "trial", "network", "children", "tty", "trace", "wifi", "serial"]
      .map(name => "sensor-trial/rig/" + name + ".mjs")];
  const result = { sizes: digest(sizes) };
  for (const file of files) {
    const path = "Tests/embedded/" + file;
    result[path] = digest(read(root, path));
  }
  for (const role of ["zenohd", "subscriber", "observer", "observerBinary"])
    result["tool:" + role] = digest(read(tools[role]));
  return result;
}

function checkBuild(proof, build, image, sizes, revision, core) {
  const bin = read(proof, "build/axoloty-swift.bin");
  const size = json(proof, "build/size.json");
  const flags = read(proof, "build/CMakeCache.txt").toString().split(/\r?\n/);
  need(/^[a-f0-9]{40}$/.test(revision) && /^[a-f0-9]{40}$/.test(core) &&
    build.schemaVersion === 1 && build.status === "passed" && build.firmware?.dirty === false &&
    build.firmware.revision === revision && build.core?.dirty === false && build.core.sha === core &&
    build.toolchain?.target === "esp32c6" && same(build.selectedWireProfiles, ["axoloty1CBOR"]),
    "wrong or dirty build");
  const flag = (name, value) => same(flags.filter(line => line.startsWith(name + ":")), [name + ":" + value]);
  need(flag("AXOLOTY_SENSOR_PROBES", "BOOL=ON") && flag("AXOLOTY_EXPERIMENTAL_PUBLISHING", "STRING=off") &&
    read(proof, "working-evidence/sensor-probes.txt").toString() === "on\n", "wrong probe configuration");
  // The pressure experiment sets a source-specific definition outside the
  // CMake cache. Its send policy cannot establish ordinary router recovery.
  const tcp = json(proof, "build/compile_commands.json").filter(row => row.file.endsWith("/tcp_deadline.c"));
  need(tcp.length === 1 && typeof tcp[0].command === "string" && tcp[0].command.includes("tcp_deadline.c") &&
    !tcp[0].command.includes("AXOLOTY_PROBE_SEND_TIMEOUT"), "missing or experimental TCP build");
  need(size.profile === profile && size.application === "sensor-node" && size.transport === "zenoh-pico" &&
    size.platform === "esp32c6-idf" && size.coreRevision === core && size.enforcement?.status === "passed" &&
    size.configuration?.name === "production" && size.configuration.networkConfigured === true &&
    size.configuration.networkSettings === "flash" &&
    size.configuration.sdkconfigSha256 === digest(read(proof, "build/sdkconfig")), "wrong size report");
  const sha = digest(bin);
  need(image.toString() === sha + "\n" && build.artifact?.sha256 === sha && build.firmwareSha256 === sha &&
    size.image?.sha256 === sha && build.artifact.byteCount === bin.length && size.image.bytes === bin.length &&
    sizes.image === bin.length && size.metrics?.imageBytes === sizes.image &&
    size.metrics.flashTextBytes === sizes.flashText && size.metrics.staticRamBytes === sizes.staticRAM &&
    size.metrics.dramBssBytes === sizes.dramBSS, "probe image or sizes differ");
  return sha;
}

// The normalized trace only carries relay captures. Read subscriber samples
// independently from the live journal, including startup and unanswered rounds.
// Stream the journal: four hours of clock probes dwarf the trace.
async function checkJournal(file, trace, report) {
  const { origin } = report;
  const windows = [trace.initial, ...trace.cycles];
  const byId = new Map();
  for (const w of windows) for (const c of w.captures) {
    need(c.source === hosts[c.role], "wrong relay role");
    byId.set(c.id, { ...c, index: w.index });
  }
  const samples = [], captures = [], boots = [], attachments = [], origins = [];
  const stream = createReadStream(file);
  const hash = createHash("sha256");
  stream.on("data", chunk => hash.update(chunk));
  try {
    for await (const line of createInterface({ input: stream })) {
      const { type, record: r } = JSON.parse(line);
      need(type !== "problem", "live driver reported a problem");
      if (type === "origin") origins.push(r);
      if (type === "serial" && r.kind === "boot") boots.push({ ...r, at: r.at - origin });
      if (type === "observer" && r.row.kind === "attached") {
        const { kind, ...identity } = r.row;
        attachments.push({ role: r.role, index: r.index, ...identity, attached: identity.attached - origin });
      }
      if (type === "capture") captures.push({ ...r, at: r.at - origin });
      if (type !== "sample" || !r.line.startsWith("rx axoloty/1/axoloty-embedded/DSC/")) continue;
      const match = /^rx axoloty\/1\/axoloty-embedded\/DSC\/([^/ ]+)\/([^ ]+) [^ ]+ (?:[\da-fA-F]{2})+$/.exec(r.line);
      need(match, "malformed subscriber Discover");
      const [, source, id] = match;
      const wire = byId.get(id);
      need(wire && wire.source === source && wire.index === r.index && Number.isSafeInteger(r.arrival) &&
        r.arrival >= origin + wire.at, "subscriber without matching relay capture");
      samples.push({ source, id, index: r.index, arrival: r.arrival });
    }
  } finally {
    stream.destroy();
  }
  need(hash.digest("hex") === report.eventsSHA256, "journal digest");
  need(same(origins, [{ origin, ...routerSeries, sizes: trace.sizes }]), "journal origin");
  need(same(boots, trace.initial.serial.filter(s => s.kind === "boot")), "journal boot");
  need(same(attachments, windows.map(w => {
    const role = w.index ? "B" : "A";
    const { events, through, ...identity } = w[role];
    return { role, index: w.index, ...identity };
  })), "journal attachments");
  need(same(captures, windows.flatMap(w => w.captures)), "journal relay captures");
  const requests = gaps(trace, samples);
  need(!requests.unobserved.length && !requests.unmatchedSamples.length && !requests.missing.length &&
    !requests.orphan.length, "incomplete independent request evidence");
  return requests;
}

export async function replaySeries(root, revision, env) {
  const { SENSOR_TRIAL_RUN: run, SENSOR_TRIAL_PROOF: proof, SENSOR_TRIAL_TOOLS: tools,
    SENSOR_TRIAL_SHA256: expected, SENSOR_EXPECTED_MAC: mac } = env;
  need(run && proof && tools && expected && mac,
    "set SENSOR_TRIAL_RUN, SENSOR_TRIAL_PROOF, SENSOR_TRIAL_TOOLS, SENSOR_TRIAL_SHA256 and SENSOR_EXPECTED_MAC");
  const dir = join(run, "trial");
  const inputs = [read(dir, "report.json"), read(dir, "manifest.json"), read(run, "board/original.json"),
    read(run, "image.sha256"), read(proof, "working-evidence/build-provenance.json")];
  need(digest(Buffer.concat(inputs)) === expected, "run digest");
  const [report, manifest, original] = inputs.slice(0, 3).map(bytes => JSON.parse(bytes));
  const image = inputs[3], build = JSON.parse(inputs[4]);
  need(/^(?:[\da-f]{2}:){5}[\da-f]{2}$/i.test(mac) &&
    same(original.board, { chip: "ESP32-C6", mac: mac.toLowerCase(), span: 2097152 }) &&
    read(run, "board/restored").toString() === "2097152 bytes identical to the saved flash\n", "board or restoration");
  const core = json(root, "axoloty-core.lock.json").core.revision;
  const sizeBytes = read(run, "sizes.json");
  const sizes = JSON.parse(sizeBytes);
  const probeSHA256 = checkBuild(proof, build, image, sizes, revision, core);
  need(manifest.kind === "engineering-series" && same(manifest.declared, routerSeries) &&
    same(manifest.limits, limits) && same(manifest.sizes, sizes) &&
    /\bzenohd v1\.10\.2\b/.test(manifest.router) && same(manifest.pins, pins(root, json(tools), sizeBytes)),
    "rig manifest or pins");
  const bytes = read(dir, "trace.json.gz");
  need(report.traceSHA256 === digest(bytes), "trace digest");
  const trace = JSON.parse(gunzipSync(bytes));
  need(trace.origin === "linux-monotonic" && same(trace.declared, routerSeries) &&
    same(trace.sizes, manifest.sizes), "trace declaration or sizes");
  const verdict = judgeTrial(trace, routerSeries);
  need(verdict.passed, "cycle " + verdict.cycle + " failed (" + verdict.reason + ")");
  need(same(verdict, json(dir, "verdict.json")), "saved verdict differs from replay");
  need(report.kind === manifest.kind && report.qualification === false && same(report.declared, routerSeries) &&
    report.ok === true && report.verdictPassed === true && report.completed === verdict.cycles.length &&
    !("reason" in report || "failedAt" in report || "observer" in report) &&
    Number.isSafeInteger(report.origin) && report.origin >= 0 && same(report.problems, []), "failed live report");
  const requests = await checkJournal(join(dir, "events.ndjson"), trace, report);
  need(same(requests, json(dir, "requests.json")) && report.attempts === requests.attempts.length &&
    same(report.missing, []) && same(report.unanswered, requests.unanswered) &&
    report.unobserved === 0 && report.unmatchedSamples === 0, "saved request accounting differs");
  return { ...routerSeries, firmwareRevision: revision, coreRevision: core, probeSHA256,
    bundleSHA256: expected, traceSHA256: report.traceSHA256, eventsSHA256: report.eventsSHA256,
    admitted: requests.attempts.filter(a => a.admitted).length };
}

export function matchesRelease(trial, provenance, root) {
  const flags = read(root, "build/CMakeCache.txt").toString().split(/\r?\n/);
  return same(flags.filter(line => line.startsWith("AXOLOTY_SENSOR_PROBES:")), ["AXOLOTY_SENSOR_PROBES:BOOL=OFF"]) &&
    provenance.status === "passed" && provenance.firmware?.dirty === false &&
    provenance.core?.dirty === false && trial.firmwareRevision === provenance.firmware.revision &&
    trial.coreRevision === provenance.core.sha && trial.probeSHA256 !== provenance.artifact.sha256;
}

export async function qualifySeries(root) {
  const git = (...args) => execFileSync("git", args, { cwd: root, encoding: "utf8" }).trim();
  need(!git("status", "--porcelain", "--", ":(exclude)docs/evidence"), "dirty candidate checkout");
  try {
    return await replaySeries(root, git("rev-parse", "HEAD"), process.env);
  } catch (error) {
    if (error instanceof Refusal) throw error;
    throw new Refusal("persistent router trial: missing or malformed private inputs");
  }
}

if (process.argv[1] && resolve(process.argv[1]) === import.meta.filename) {
  try {
    console.log(JSON.stringify(await qualifySeries(process.cwd())));
  } catch (error) {
    console.error(error.message);
    process.exitCode = 1;
  }
}
