// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.
// Diagnostic only. Run alongside an independent serial capture of the probe image.
import assert from "node:assert/strict";
import { randomUUID } from "node:crypto";
import { createConnection } from "node:net";
import { setTimeout as sleep } from "node:timers/promises";
import { openZenohBus, shortDiscover } from "../embedded/frame-probe.mjs";

const [helper, endpoint, path] = process.argv.slice(2);
if (!path) throw new Error("usage: node pressure.mjs FRAME_IO tcp/HOST:PORT RELAY_SOCKET");
const now = () => Number(process.hrtime.bigint() / 1000000n);
const log = row => console.log(JSON.stringify({ at: now(), ...row }));
async function control(mode) {
  const socket = createConnection(path);
  socket.setTimeout(3000, () => socket.destroy(new Error("relay timeout")));
  socket.write(JSON.stringify({ mode }) + "\n");
  let text = "";
  for await (const chunk of socket) text += chunk;
  const state = JSON.parse(text);
  log({ event: mode, state });
  assert.equal(state.mode, mode === "status" ? "up" : mode);
  return state;
}

const baseline = await control("status");
assert(baseline.zenoh && baseline.backpressure && baseline.active === 1);
const prefix = "axoloty/1/axoloty-embedded";
const source = randomUUID();
const requests = new Map();
const bus = await openZenohBus({
  helper, endpoint, filter: prefix + "/**",
  onMessage(topic) {
    const id = topic.split("/").at(-1);
    if (topic.startsWith(prefix + "/RSV/") && requests.has(id)) {
      requests.get(id).answered = true;
      log({ event: "resolve", id });
    } else if (topic.startsWith(prefix + "/CHN:sensor-readings/")) {
      log({ event: "reading", source: id });
    }
  },
});
const payload = shortDiscover("cbor");
async function load(phase, seconds) {
  const start = now();
  for (let n = 0; n < seconds * 15; ++n) {
    await sleep(Math.max(0, start + n * 1000 / 15 - now()));
    const id = randomUUID();
    requests.set(id, { phase, answered: false });
    bus.publish(prefix + "/DSC/" + source + "/" + id, payload);
    log({ event: "discover", phase, id });
  }
  await sleep(Math.max(0, start + seconds * 1000 - now()));
}

try {
  await load("baseline", 5);
  assert([...requests.values()].some(r => r.answered), "no baseline Resolve");
  let before, after;
  try {
    before = await control("pressure");
    await load("pressure", 9);
  } finally {
    after = await control("up");
  }
  await load("recovery", 25);
  await sleep(2000);
  for (const phase of ["baseline", "pressure", "recovery"]) {
    const rows = [...requests.values()].filter(r => r.phase === phase);
    log({ event: "summary", phase, offered: rows.length, answered: rows.filter(r => r.answered).length });
  }
  log({ event: "window", pauseMs: after.monotonicMs - before.monotonicMs, queued: after.queued,
    closed: after.closed - before.closed, refused: after.refused - before.refused });
} finally {
  bus.close();
}
