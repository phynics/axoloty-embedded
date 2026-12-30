// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import { discoverFixtures } from "./discover.mjs";
import { boundaryFixtures } from "./boundaries.mjs";
import { compare, probeInputs, validateTrace } from "./hosted.mjs";

// Unit tests only. No subprocess substitutes for either runtime.
const core = "1".repeat(40);
const report = { status: "prepared", core: { sha: core, dirty: false },
  selectedWireProfiles: ["coaty3JSON", "axoloty1CBOR"] };
const rows = ["zenoh", "mqtt"].flatMap(t => [...discoverFixtures(t), ...boundaryFixtures(t)])
  .map(row => ({ ...row, core, actual: {} }));
validateTrace(rows, report);
assert.throws(() => validateTrace(rows.slice(1), report), /incomplete/);
assert.throws(() => validateTrace(rows.with(-1, { ...rows.at(-1), core: "2".repeat(40) }), report), /revision/);
assert.throws(() => validateTrace(rows.with(0, { ...rows[0], payload: rows[1].payload }), report), /fixture mismatch/);
assert.throws(() => validateTrace(rows.with(0, { ...rows[0], expected: {} }), report), /fixture mismatch/);
const inputs = probeInputs(rows);
assert.equal(inputs.length, 123);
for (const input of inputs) {
  assert.ok(!("actual" in input || "expected" in input));
  assert.notEqual(input.name, "B3.128.1");
}

const fixture = name => rows.find(row => row.name === name && row.phase === "synthetic");
const control = (row, observed, limits = true) =>
  compare({ ...row, actual: row.expected }, { phase: row.phase, name: row.name, observed }, limits);
const sink = fixture("B3.128.1");
assert.equal(compare(sink, null, true).firmwareOK, false);
assert.equal(control(sink).firmwareOK, true);
assert.equal(control(sink).hostOK, undefined);

const long = fixture("B2.over");
const refusal = { outboundAccepted: false, generated: [], pending: 0, inbound: "capacityExceeded",
  noRefusalEffects: true, channelDeliveries: 0, startupRefusedBeforeTransport: true };
assert.equal(control(long, refusal).hostOK, true);
assert.deepEqual(control(long, refusal).unsupported, ["discoverDeliveries"]);
for (const change of [{ startupRefusedBeforeTransport: false }, { startupRefusedBeforeTransport: undefined },
  { inbound: "ignored" }, { pending: 1 }, { noRefusalEffects: false }, { channelDeliveries: 1 },
  { channelDeliveries: undefined }, { deliveries: 0 }]) {
  assert.equal(control(long, { ...refusal, ...change }).hostOK, false);
}
const locked = control(long, { ...refusal, startupRefusedBeforeTransport: false, inbound: "malformedFrame" }, false);
assert.deepEqual(locked.unsupported, ["discoverDeliveries", "startupRefusedBeforeTransport"]);
assert.throws(() => compare(long, { name: "B4.channel" }, true), /unexpected hosted case/);

const recovery = fixture("B4.next");
const retry = { outboundAccepted: true, generated: [recovery.topic], pending: 1, inbound: "accepted",
  noRefusalEffects: true, deliveries: 1 };
assert.equal(control(recovery, retry).hostOK, true);
assert.equal(control(recovery, { ...retry, deliveries: 0 }).hostOK, false);

const over = fixture("B3.129.2");
const advert = { accepted: false, publications: [], pendingPreserved: true, peerRetained: true };
assert.equal(control(over, advert).hostOK, true);
for (const change of [{ publications: ["leaked"] }, { pendingPreserved: false }, { peerRetained: false }]) {
  assert.equal(control(over, { ...advert, ...change }).hostOK, false);
}
const p6 = fixture("P6.managed"), p7 = fixture("P7.correlation");
assert.equal(control(p6, { ...p6.expected, deliveries: [0, 1, 1] }).hostOK, false);
assert.equal(control(p7, { ...p7.expected, reused: false }).hostOK, false);
assert.equal(control(p7, { ...p7.expected, deliveries: [1, 0, 1, 0] }).hostOK, false);
const first = rows[0];
const wrong = { ...first.expected, replies: [{ ...first.expected.replies[0], topic: "wrong correlation" }] };
assert.equal(control(first, wrong).agree, false);
const bothWrong = compare({ ...first, actual: wrong },
  { phase: first.phase, name: first.name, observed: wrong }, true);
assert.ok(bothWrong.agree && !bothWrong.firmwareOK && !bothWrong.hostOK);
console.log("hosted conformance comparator controls passed");
