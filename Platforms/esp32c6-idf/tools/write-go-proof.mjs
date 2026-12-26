// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import crypto from "node:crypto";
import fs from "node:fs";
import path from "node:path";

const [provenancePath, smokePath, deviceManifestPath, outputPath, artifactPath] = process.argv.slice(2);
if (![provenancePath, smokePath, deviceManifestPath, outputPath, artifactPath].every(Boolean)) {
  console.error("usage: write-go-proof.mjs build-provenance smoke-result device-manifest output flashed-artifact");
  process.exit(64);
}
const provenance = JSON.parse(fs.readFileSync(provenancePath, "utf8"));
const smoke = JSON.parse(fs.readFileSync(smokePath, "utf8"));
const device = JSON.parse(fs.readFileSync(deviceManifestPath, "utf8"));
// The flashed copy. The flash step checked that the provenance names the build it
// was copied from, so only the bytes are compared here.
const artifactHash = crypto.createHash("sha256").update(fs.readFileSync(artifactPath)).digest("hex");
if (provenance.status !== "passed" || smoke.validation?.passed !== true ||
    device.chip !== "esp32c6" || device.queried !== true) {
  throw new Error("cannot write a GO proof from failed provenance or smoke evidence");
}
// The smoke protocol follows the build's wire profile: v2 for JSON, v3 for CBOR.
const smokeRunId = provenance.selectedWireProfiles?.length === 1 &&
  provenance.selectedWireProfiles[0] === "axoloty1CBOR"
  ? "embedded-swift-smoke-v3" : "embedded-swift-smoke-v2";
if (typeof provenance.firmware?.revision !== "string" || !/^[0-9a-f]{40}$/.test(provenance.firmware.revision) ||
    provenance.artifact?.sha256 !== artifactHash ||
    provenance.firmwareSha256 !== artifactHash ||
    smoke.runId !== smokeRunId) {
  throw new Error("proof evidence has mismatched firmware revision, artifact bytes, or smoke identities");
}
const output = {
  schemaVersion: 1,
  result: "passed",
  proof: provenance.proof,
  proofRunId: provenance.proofRunId,
  core: provenance.core,
  firmware: provenance.firmware,
  artifact: provenance.artifact,
  preparationManifest: provenance.preparationManifest,
  cleanRoomEvidence: provenance.cleanRoomEvidence,
  deviceManifest: deviceManifestPath,
  smokeEvidence: smokePath,
  coreSha: provenance.core.sha,
  contractSHA256: provenance.core.contractSHA256,
  firmwareSha256: artifactHash,
  device: device.chip,
  smoke: {
    runId: smoke.runId,
    device: smoke.device,
    validation: smoke.validation,
    linesCaptured: smoke.linesCaptured,
    ...(smoke.monitor ? { monitor: smoke.monitor } : {}),
  },
  checks: {
    ...provenance.checks,
    chip: device.chip,
    smokeProtocol: smoke.runId,
    artifactFlashed: true,
  },
};
const temporary = `${outputPath}.tmp-${process.pid}`;
fs.mkdirSync(path.dirname(outputPath), { recursive: true });
fs.writeFileSync(temporary, `${JSON.stringify(output, null, 2)}\n`, { mode: 0o644 });
fs.renameSync(temporary, outputPath);
