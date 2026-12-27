// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import { discoverPayload, shortDiscover, wireProfile } from "../embedded/frame-probe.mjs";

const type = "axoloty.sensor.Node";
const peer = "32400000-0000-4000-8000-0000000000f6";
const sensor = "32400000-0000-4000-8000-000000000101";
const object = "32400000-0000-4000-8000-000000000102";

// Literal CBOR fragments for these small fixtures. Keep invalid wire inputs
// representable even if a future public request builder refuses to emit them.
const bytes = (...parts) => Buffer.concat(parts.map(p => typeof p === "number" ? Buffer.of(p) : Buffer.from(p)));
const key = bytes(0x6b, "objectTypes");
const hit = bytes(0x73, type);
const exact = bytes(0x81, hit);
const core = bytes(0x69, "coreTypes", 0x81, 0x6b, "CoatyObject");
const id = bytes(0x68, "objectId");
const otherID = bytes(0x78, 36, peer);

// P1–P5 and B1. Counts come from the proposal, never from the responder.
function cases(encoding) {
  const rows = [];
  function add(name, replies, json, cbor) {
    rows.push([name, replies, encoding === "json" ? Buffer.from(JSON.stringify(json)) : cbor]);
  }
  function list(name, replies, value, cbor) {
    add(name, replies, { objectTypes: value }, bytes(0xa1, key, cbor));
  }
  list("P1.exact", 1, [type], exact);
  assert.deepEqual(rows[0][2], shortDiscover(encoding));
  if (encoding === "cbor") assert.equal(rows[0][2].length, 34);
  list("P1.repeated", 1, ["other", type, type], bytes(0x83, 0x65, "other", hit, hit));
  list("P2.empty", 0, [], 0x80);
  for (const [name, value] of [
    ["extension", type + "Extra"], ["prefix", type.slice(0, -1)], ["suffix", "X" + type],
    ["embedded", "X" + type + "Y"], ["case", type.toLowerCase()],
  ]) {
    const text = value.length === 24 ? bytes(0x78, 24, value) : bytes(0x60 + value.length, value);
    list("P2." + name, 0, [value], bytes(0x81, text));
  }
  list("P3.mixed", 0, [type, 42], bytes(0x82, hit, 0x18, 42));
  list("P3.nested", 0, [[type]], bytes(0x81, exact));
  list("P3.scalar", 0, type, hit);
  rows.push(["P3.truncated", 0, shortDiscover(encoding).subarray(0, -1)]);
  const invalid = shortDiscover(encoding);
  invalid[invalid.indexOf(type)] = 0xff;
  rows.push(["P3.invalidText", 0, invalid]);
  add("P4.missing", 0, {}, bytes(0xa0));
  list("P4.null", 0, null, 0xf6);
  add("P4.id", 0, { objectId: peer }, bytes(0xa1, id, otherID));
  add("P4.core", 0, { coreTypes: ["CoatyObject"] }, bytes(0xa1, core));
  for (const [name, count, field, cbor] of [
    ["withID", 0, { objectId: peer }, bytes(id, otherID)],
    ["withExternal", 0, { externalId: "X" }, bytes(0x6a, "externalId", 0x61, "X")],
    ["withCore", 0, { coreTypes: ["CoatyObject"] }, core],
    ["nullID", 1, { objectId: null }, bytes(id, 0xf6)],
    ["unknown", 1, { note: "X" }, bytes(0x64, "note", 0x61, "X")],
  ]) {
    add((name === "unknown" ? "P5." : "P4.") + name, count,
      { objectTypes: [type], ...field }, bytes(0xa2, key, exact, cbor));
  }
  if (encoding === "json") {
    rows.push(["P5.escaped", 1, Buffer.from(String.raw`{"objectTypes":["axoloty.sensor.\u004eode"]}`)]);
  }
  for (const size of [512, 513]) {
    const payload = discoverPayload(encoding, size);
    assert.equal(payload.length, size);
    if (encoding === "cbor") assert.equal(payload.readUInt16BE(35), size - 37);
    rows.push(["B1." + size, size === 512 ? 1 : 0, payload]);
  }
  rows.push(["B4.recovery", 1, shortDiscover(encoding)]);
  return rows;
}

export function discoverFixtures(transport) {
  const { prefix, encoding } = wireProfile(transport);
  const fixtures = [];
  for (const phase of ["before", "after"]) {
    for (const [name, replies, payload] of cases(encoding)) {
      const correlation = "32400000-0000-4000-8000-" + (0x1000 + fixtures.length).toString(16).padStart(12, "0");
      const topic = `${prefix}/axoloty-embedded/DSC/${peer}/${correlation}`;
      const reply = { topic: `${prefix}/axoloty-embedded/RSV/${sensor}/${correlation}`, object };
      // Preserve the locked raw dispatch separately from the narrow typed offer.
      const admitted = payload.length <= 512;
      const malformed = ["P3.scalar", "P3.invalidText", "P3.truncated"].includes(name);
      const outcome = !admitted ? "carrierRefused" : malformed ? "malformedPayload" : "accepted";
      fixtures.push({ transport, phase, name, topic, payload: payload.toString("base64"),
        expected: { admitted, outcome, deliveries: Number(admitted && !malformed), replies: Array(replies).fill(reply) } });
    }
  }
  return fixtures;
}
