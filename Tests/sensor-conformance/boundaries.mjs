// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from "node:assert/strict";
import { discoverPayload, shortDiscover, wireProfile } from "../embedded/frame-probe.mjs";

const peer = "32400000-0000-4000-8000-0000000000f6";
const sensor = "32400000-0000-4000-8000-000000000101";
const request = "32400000-0000-4000-8000-000000002000";
const ns = "axoloty-embedded";

export function boundaryFixtures(transport) {
  const { prefix, encoding } = wireProfile(transport);
  const rows = [];
  // coaty/3 is two bytes shorter. Exercise both the literal CBOR case
  // dimensions and the exact same total route lengths on JSON.
  const delta = transport === "mqtt" ? 2 : 0;
  const namespace = n => "n".repeat(n + delta);
  const discover = n => `${prefix}/${namespace(n)}/DSC/${peer}/${request}`;
  const channel = `${prefix}/${namespace(41)}/CHN:x/${peer}`;
  function inbound(name, topic, length, payload, accepted, processor) {
    assert.equal(Buffer.byteLength(topic), length);
    rows.push({ transport, phase: "synthetic", name, topic, payload: payload?.toString("base64") ?? null,
      expected: { staticAccepted: accepted, generated: accepted ? [topic] : [],
        pending: Number(accepted && topic.includes("/DSC/")), sender: accepted, admitted: accepted, deliveries: Number(accepted),
        parse: length > 128 ? "malformedFrame" : "parsed", processor, actions: Number(accepted), noRefusalEffects: true } });
  }
  const short = shortDiscover(encoding);
  inbound("B2.fit", discover(40), 128, short, true, "accepted");
  inbound("B2.over", discover(41), 129, short, false, "capacityExceeded");
  inbound("B4.channel", channel, 94, null, true, "accepted");
  const route = `${prefix}/${ns}/DSC/${peer}/${request}`;
  inbound("B1.fit", route, 104 - delta, discoverPayload(encoding, 512), true, "accepted");
  inbound("B1.over", route, 104 - delta, discoverPayload(encoding, 513), false, "capacityExceeded");
  inbound("B4.next", route, 104 - delta, short, true, "accepted");
  for (const [length, slots] of [[59, 2], [60, 2], [59, 1]]) {
    const type = "t".repeat(length + delta);
    const primary = `${prefix}/${ns}/ADV:CoatyObject/${sensor}`;
    const secondary = `${prefix}/${ns}/ADV::${type}/${sensor}`;
    assert.equal(primary.length, 79 - delta);
    assert.equal(secondary.length, length + 69);
    const fits = length === 59 && slots === 2;
    rows.push({ transport, phase: "synthetic", name: `B3.${secondary.length}.${slots}`, type, slots, payload: short.toString("base64"),
      expected: { accepted: fits, publications: fits ? [primary, secondary] : [],
        peerRetained: !fits, pendingPreserved: true, actions: fits ? 2 : 0, stateValid: true } });
  }
  const duplicate = encoding === "cbor" ? "duplicate" : "accepted";
  for (const managed of encoding === "cbor" ? [false, true] : [false]) {
    rows.push({ transport, phase: "synthetic", name: managed ? "P6.managed" : "P6.unleased",
      expected: { outcomes: ["ignored", "accepted", managed ? "accepted" : duplicate],
        deliveries: [0, 1, managed || duplicate === "duplicate" ? 0 : 1], objects: 1 } });
  }
  rows.push({ transport, phase: "synthetic", name: "P7.correlation", payload: short.toString("base64"),
    expected: { outcomes: ["correlationMismatch", "correlationMismatch", "accepted", "duplicate"],
      deliveries: [0, 0, 1, 0], reused: true } });
  return rows;
}
