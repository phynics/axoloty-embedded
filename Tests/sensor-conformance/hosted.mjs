// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { isDeepStrictEqual as equal } from "node:util";
import { pathToFileURL } from "node:url";
import { discoverFixtures } from "./discover.mjs";
import { boundaryFixtures } from "./boundaries.mjs";

const profiles = ["zenoh", "mqtt"];
const staticOnly = row => row.name === "B3.128.1";
const lines = text => text.trim().split("\n").map(line => JSON.parse(line));

export function validateTrace(rows, report) {
  assert.equal(report.status, "prepared");
  assert.equal(report.core.dirty, false);
  assert.match(report.core.sha, /^[0-9a-f]{40}$/);
  assert.deepEqual(report.selectedWireProfiles.toSorted(), ["axoloty1CBOR", "coaty3JSON"]);
  const fixtures = profiles.flatMap(t => [...discoverFixtures(t), ...boundaryFixtures(t)]);
  assert.equal(rows.length, fixtures.length, "incomplete or extra static rows");
  for (const [i, { core, actual, ...input }] of rows.entries()) {
    assert.equal(core, report.core.sha, "trace does not match the prepared Core revision");
    assert.deepEqual(input, fixtures[i], `fixture mismatch at row ${i + 1}`);
    assert.ok(actual && typeof actual === "object", `missing observation at row ${i + 1}`);
  }
}

// Send only the stimulus. The one-slot action sink belongs to the static driver.
export function probeInputs(rows) {
  return rows.filter(row => !staticOnly(row)).map(({ phase, name, topic, type, payload }) =>
    ({ phase, name, topic, type, payload }));
}

// Compare only the observations shared by both APIs. The static processor,
// parser and carrier have distinct admission points and rejection codes.
function shared(row, record, limits) {
  if (row.phase !== "synthetic" || row.name.startsWith("P")) return record;
  if (row.name.startsWith("B3.")) {
    const { accepted, publications, pendingPreserved, peerRetained } = record;
    return { accepted, publications, pendingPreserved, ...(limits && { peerRetained }) };
  }
  const { staticAccepted, generated, pending, admitted, deliveries, noRefusalEffects } = record;
  return { outboundAccepted: staticAccepted, generated, pending, inboundAccepted: admitted,
    ...(row.name !== "B2.over" && { deliveries }), noRefusalEffects };
}

export function compare(row, result, limits) {
  const firmwareOK = equal(row.actual, row.expected);
  if (staticOnly(row)) {
    return { ...row, firmwareOK, hostedSkipped: "static action sink only" };
  }
  assert.equal(result?.name, row.name, "unexpected hosted case");
  assert.equal(result.phase, row.phase, "unexpected hosted phase");
  const hosted = result.observed;
  const unsupported = [];
  let decision = hosted;
  let controlsOK = true;
  if (row.phase === "synthetic" && row.topic) {
    const { inbound, startupRefusedBeforeTransport, channelDeliveries, ...rest } = hosted;
    const startup = row.name === "B2.over";
    // The locked parser sees the long route. Preflight-enabled Core rejects
    // the same frame earlier, at ingress. Neither may dispatch it.
    const refusal = startup && !limits ? "malformedFrame" : "capacityExceeded";
    controlsOK = inbound === (row.expected.admitted ? "accepted" : refusal);
    if (startup) {
      // Discover observation requires the disabled role on this receiver.
      // Check its actual Channel output separately from static deliveries.
      unsupported.push("discoverDeliveries");
      controlsOK &&= channelDeliveries === 0;
      if (limits) controlsOK &&= startupRefusedBeforeTransport === true;
      else unsupported.push("startupRefusedBeforeTransport");
    }
    decision = { ...rest, inboundAccepted: inbound === "accepted" };
  } else if (!limits && row.name.startsWith("B3.")) {
    unsupported.push("peerRetained");
  }
  const hostOK = controlsOK && equal(decision, shared(row, row.expected, limits));
  const agree = equal(decision, shared(row, row.actual, limits));
  return { ...row, hosted, unsupported, hostOK, firmwareOK, agree };
}

function run(trace, report, binary) {
  const rows = lines(readFileSync(trace, "utf8"));
  validateTrace(rows, JSON.parse(readFileSync(report, "utf8")));
  const limits = process.env.AXOLOTY_HOSTED_PUBLICATION_LIMITS === "1";
  let hostErrors = 0, firmwareErrors = 0, differences = 0, skipped = 0, unsupported = 0;
  for (const transport of profiles) {
    const group = rows.filter(row => row.transport === transport);
    const inputs = probeInputs(group);
    const result = spawnSync(binary, [transport], {
      encoding: "utf8", stdio: ["pipe", "pipe", "inherit"], timeout: 60_000,
      input: inputs.map(row => JSON.stringify(row)).join("\n") + "\n",
    });
    if (result.error) throw result.error;
    assert.equal(result.status, 0, `${transport} hosted probe failed`);
    const observations = lines(result.stdout);
    assert.equal(observations.length, inputs.length, "wrong number of hosted observations");
    for (const row of group) {
      const check = compare(row, staticOnly(row) ? null : observations.shift(), limits);
      if (!check.firmwareOK) firmwareErrors++;
      if (check.hostOK === false) hostErrors++;
      if (check.agree === false) differences++;
      if (check.hostedSkipped) skipped++;
      unsupported += check.unsupported?.length ?? 0;
      console.log(JSON.stringify(check));
    }
  }
  console.error(`Hosted conformance: ${rows.length} static, ${rows.length - skipped} hosted, ${skipped} static-only, ` +
    `${unsupported} unsupported host controls, ${hostErrors} host mismatches, ${firmwareErrors} static mismatches, ` +
    `${differences} host/static differences`);
  if (hostErrors || firmwareErrors || differences) process.exitCode = 1;
}

if (import.meta.url === pathToFileURL(process.argv[1]).href) run(...process.argv.slice(2));
