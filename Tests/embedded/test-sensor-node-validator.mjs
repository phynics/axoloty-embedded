// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import assert from "node:assert/strict";
import { bootReasons, createRecordAssembler, evaluateSensorRun, judgeImageReport, judgeRecoveryObservers, parseSensorRecord } from "./sensor-node-validator.mjs";

const sample = (readings, overrides = {}) => ({
  event: "sensor-node-metrics", sessions: 0, readings, resolves: 1, rejected: 0, publishFailures: 0,
  readingLastUs: 1200, readingMaxUs: 1500, frameLastUs: 2400, frameMaxUs: 2400,
  freeHeap: 240000, minimumFreeHeap: 230000, stackRemaining: 20000, stackSize: 32768, ...overrides,
});
const advertised = { event: "sensor-node-advertised" };
const healthy = [advertised, sample(5), sample(10), sample(15)];

// Serial lines may carry a log prefix; other lines are not records.
assert.deepEqual(parseSensorRecord('I (12) app: {"event":"sensor-node-advertised"}\r'), advertised);
assert.equal(parseSensorRecord("I (12) wifi: connected"), null);
assert.equal(parseSensorRecord('{"event":"sensor-node-metrics",'), null);

let result = evaluateSensorRun(healthy);
assert.equal(result.passed, true);
assert.equal(result.metrics.samples, 3);
assert.equal(result.metrics.minimumFreeHeapBytes, 230000);
assert.equal(result.counts.passed, 3);

// The timings are reported: the last sample's last value, and the largest
// maximum across samples (a later sample may carry a smaller one).
result = evaluateSensorRun([
  advertised, sample(5, { readingMaxUs: 9000, frameMaxUs: 0, frameLastUs: 0 }),
  sample(10, { readingLastUs: 800, readingMaxUs: 7000, frameLastUs: 2500, frameMaxUs: 3100 }),
  sample(15, { readingLastUs: 1100, readingMaxUs: 1100, frameLastUs: 2600, frameMaxUs: 2600 }),
]);
assert.equal(result.passed, true);
assert.equal(result.metrics.readingLastUs, 1100);
assert.equal(result.metrics.readingMaxUs, 9000);
assert.equal(result.metrics.frameLastUs, 2600);
assert.equal(result.metrics.frameMaxUs, 3100);

// The lowest sample decides.
result = evaluateSensorRun([advertised, sample(5), sample(10, { stackRemaining: 900 }), sample(15)]);
assert.equal(result.metrics.stackRemainingBytes, 900);

// Each failure mode fails the run and is named.
const fails = (records, budgets, pattern) => {
  const verdict = evaluateSensorRun(records, budgets);
  assert.equal(verdict.passed, false);
  assert.match(verdict.reason, pattern);
  assert.equal(verdict.counts.passed, 0);
};
fails([sample(5), sample(10), sample(15)], null, /never advertised/);
fails([advertised, sample(5), sample(10)], null, /at least 3/);
fails([], null, /never advertised/);
fails([...healthy, { event: "sensor-node-session-ended", stage: "subscribe" }], null, /session-ended.*stage subscribe|stage subscribe/);
fails([...healthy, { event: "sensor-node-session-ended" }], null, /unknown stage/);
fails([...healthy, { event: "sensor-node-restart" }], null, /restart/);
fails([advertised, sample(5), sample(10), sample(15, { publishFailures: 1 })], null, /publish failures/);
fails([advertised, sample(5), sample(10), sample(15, { rejected: 2 })], null, /rejected/);
fails([advertised, sample(5, { resolves: 0 }), sample(10, { resolves: 0 }), sample(15, { resolves: 0 })], null, /no Discover/);
fails([advertised, sample(5), sample(5), sample(15)], null, /did not advance/);

// Every timing field must be a nonnegative integer in every sample.
for (const field of ["readingLastUs", "readingMaxUs", "frameLastUs", "frameMaxUs"]) {
  for (const bad of [-1, 1.5, "7", null, undefined, Number.NaN]) {
    fails([advertised, sample(5), sample(10, { [field]: bad }), sample(15)], null, new RegExp(`invalid ${field}`));
  }
  assert.equal(evaluateSensorRun([advertised, sample(5, { [field]: 0 }), sample(10), sample(15)]).passed, true);
  assert.equal(evaluateSensorRun([advertised, sample(5, { [field]: 4294967295 }), sample(10), sample(15)]).passed, true);
}
// A timing is never judged: a large one passes, and a budget cannot name it.
assert.equal(evaluateSensorRun([advertised, sample(5, { readingMaxUs: 4294967295 }), sample(10), sample(15)], { minimumFreeHeapBytes: 1 }).passed, true);
fails(healthy, { readingMaxUs: 1 }, /readingMaxUs, which is reported and never budgeted/);

// Runtime budgets are floors.
assert.equal(evaluateSensorRun(healthy, { minimumFreeHeapBytes: 230000, stackRemainingBytes: 20000 }).passed, true);
fails(healthy, { stackRemainingBytes: 20001 }, /stackRemainingBytes is 20000 B against a floor of 20001 B/);
fails(healthy, { minimumFreeHeapBytes: 240000 }, /minimumFreeHeapBytes/);
fails(healthy, { typo: 1 }, /unknown metric typo/);
fails([advertised, sample(5), sample(10, { stackRemaining: undefined }), sample(15)], { stackRemainingBytes: 1 }, /invalid stackRemaining/);
fails([advertised, sample(5, { publishFailures: 1 }), sample(10), sample(15)], null, /publish failures/);
fails([advertised, sample(5, { minimumFreeHeap: 250000 }), sample(10), sample(15)], null, /impossible heap/);
fails(healthy, { stackRemainingBytes: -1 }, /invalid runtime budget/);

// Recovery mode: the peer is away from 100 000 to 120 000 ms on the host clock.
const outage = { startMs: 100_000, endMs: 120_000 };
const at = (receivedAtMs, record) => ({ ...record, receivedAtMs });
const recovered = [
  at(10_000, advertised), at(20_000, sample(5)), at(90_000, sample(10)),
  at(101_000, { event: "sensor-node-session-ended", stage: "serving" }),
  at(110_000, { event: "sensor-node-session-ended", stage: "connect" }),
  at(131_000, advertised),
  at(140_000, sample(15, { sessions: 2, publishFailures: 1 })), at(150_000, sample(20, { sessions: 2, publishFailures: 1 })),
];
const recoveryOptions = { mode: "recovery", outage };
result = evaluateSensorRun(recovered, null, recoveryOptions);
assert.equal(result.passed, true, result.reason);
assert.equal(result.mode, "recovery");
assert.deepEqual(result.metrics.recovery, {
  outageMs: 20_000, sessionEndedAfterMs: 1_000, sessionEndedStages: ["serving", "connect"], readvertisedAfterMs: 11_000, sessions: 2,
});
// The same records are rejected in normal mode: a session ended.
assert.equal(evaluateSensorRun(recovered).passed, false);
assert.throws(() => evaluateSensorRun(recovered, null, { mode: "typo" }), /unknown sensor run mode/);

const recoveryFails = (records, pattern, options = recoveryOptions) => {
  const verdict = evaluateSensorRun(records, null, options);
  assert.equal(verdict.passed, false);
  assert.match(verdict.reason, pattern);
};
const without = predicate => recovered.filter(record => !predicate(record));
recoveryFails(without(record => record.event === "sensor-node-session-ended"), /did not report sensor-node-session-ended/);
recoveryFails(without(record => record.receivedAtMs === 131_000), /did not advertise again/);
recoveryFails(without(record => record.receivedAtMs > 131_000 && record.event === "sensor-node-metrics").concat([at(140_000, sample(15, { sessions: 2 }))]), /at least 2 required/);
recoveryFails([...recovered, at(160_000, { event: "sensor-node-restart" })], /node reported sensor-node-restart/);
recoveryFails([...recovered, at(160_000, { event: "sensor-node-unconfigured" })], /unconfigured/);
recoveryFails([at(50_000, { event: "sensor-node-session-ended", stage: "serving" }), ...recovered], /ended before the outage/);
recoveryFails(recovered.map(record => record.receivedAtMs === 140_000 ? at(140_000, sample(8, { sessions: 2, publishFailures: 1 })) : record), /did not advance/);
recoveryFails(recovered.map(record => record.receivedAtMs === 90_000 ? at(90_000, sample(18)) : record), /did not advance/);
recoveryFails(recovered.map(record => record.receivedAtMs === 150_000 ? at(150_000, sample(20, { sessions: 2, publishFailures: 3 })) : record), /publish failures/);
recoveryFails(recovered.map(record => record.receivedAtMs === 150_000 ? at(150_000, sample(20, { sessions: 2, publishFailures: 1, rejected: 1 })) : record), /rejected/);
recoveryFails(recovered.map(record => record.event === "sensor-node-session-ended" && record.stage === "connect" ? at(110_000, { ...record, stage: "elsewhere" }) : record), /unknown stage/);
recoveryFails(without(record => record.receivedAtMs <= 90_000 && record.event === "sensor-node-metrics"), /no metrics sample precedes/);
recoveryFails(recovered, /outage with a start before its end/, { mode: "recovery" });
recoveryFails(recovered, /outage with a start before its end/, { mode: "recovery", outage: { startMs: 5, endMs: 5 } });
recoveryFails(recovered.map(({ receivedAtMs, ...record }) => record), /host receive time/);
// Budgets hold across the outage: the lowest sample decides.
assert.equal(evaluateSensorRun(recovered, { stackRemainingBytes: 20000 }, recoveryOptions).passed, true);
assert.equal(evaluateSensorRun(recovered.map(record => record.receivedAtMs === 140_000 ? at(140_000, sample(15, { sessions: 2, publishFailures: 1, stackRemaining: 3000 })) : record), { stackRemainingBytes: 5000 }, recoveryOptions).passed, false);

// Several outages in one boot: every one must be reported, recovered and followed by samples.
const cycle = (base, readings, index, freeHeap = 240000) => [
  at(base + 1_000, { event: "sensor-node-session-ended", stage: "serving" }),
  at(base + 31_000, advertised),
  at(base + 40_000, sample(readings, { sessions: index + 1, publishFailures: index + 1, freeHeap })),
  at(base + 50_000, sample(readings + 5, { sessions: index + 1, publishFailures: index + 1, freeHeap })),
];
const outages = [0, 1, 2, 3, 4, 5].map(index => ({ startMs: 100_000 + index * 100_000, endMs: 120_000 + index * 100_000 }));
const manyBefore = [at(10_000, advertised), at(20_000, sample(1)), at(90_000, sample(2))];
const many = [...manyBefore, ...outages.flatMap((outageWindow, index) => cycle(outageWindow.startMs, 10 + index * 10, index, 240000 - index * 100))];
const manyOptions = { mode: "recovery", outages };
result = evaluateSensorRun(many, null, manyOptions);
assert.equal(result.passed, true, result.reason);
assert.equal(result.metrics.recovery.cycles, 6);
assert.equal(result.metrics.recovery.outages.length, 6);
assert.equal(result.metrics.recovery.freeHeapAfterEachCycleBytes[5], 239500);
assert.equal(result.metrics.recovery.maximumReadvertisedAfterMs, 11_000);
// Compare ten-cycle medians at either end of a long run. A single
// unusually low sample does not change the verdict. The absolute floors
// still apply to every sample.
const hundred = Array.from({ length: 100 }, (_, i) => ({ startMs: 100000 + i * 100000, endMs: 120000 + i * 100000 }));
function longRun(loss, transport = "zenoh-pico") {
  const records = hundred.flatMap((window, i) =>
    cycle(window.startMs, 10 + i * 10, i, i === 99 ? 232000 : 240000 - (i >= 90 ? loss : 0)));
  return evaluateSensorRun([...manyBefore, ...records], null, { mode: "recovery", transport, outages: hundred });
}
assert.equal(longRun(1024).passed, true);
assert.equal(longRun(1024).metrics.recovery.freeHeapLossBytes, 1024);
assert.match(longRun(1025).reason, /heap loss/);
assert.equal(longRun(1025, "mqtt-espidf").passed, true);
assert.equal(longRun(-100).passed, true);
// One cycle that never recovers fails the run and names the outage.
const dropped = many.filter(record => !(record.receivedAtMs === 331_000));
let verdict = evaluateSensorRun(dropped, null, manyOptions);
assert.equal(verdict.passed, false);
assert.match(verdict.reason, /did not advertise again after the outage \(outage 3\)/);
verdict = evaluateSensorRun(many.filter(record => !(record.receivedAtMs > 441_000 && record.receivedAtMs < 460_000)), null, manyOptions);
assert.match(verdict.reason, /outage 4/);
verdict = evaluateSensorRun([...many, at(255_000, { event: "sensor-node-session-ended", stage: "serving" })], null, manyOptions);
assert.match(verdict.reason, /a session ended after the node re-advertised \(outage 2\)/);
assert.equal(evaluateSensorRun(many, null, { mode: "recovery", outages: [{ startMs: 5, endMs: 9 }, { startMs: 7, endMs: 12 }] }).passed, false);

// Only an image that reads its settings from flash, the release image, is flashed.
assert.equal(judgeImageReport({ configuration: { networkConfigured: true, networkSettings: "flash" } }), null);
for (const configuration of [{ networkConfigured: true }, { networkConfigured: true, networkPlaceholder: true },
  { networkConfigured: false, networkSettings: "flash" }, { networkConfigured: false }, {}]) {
  assert.match(judgeImageReport({ configuration }), /does not read its network settings from flash/);
}
assert.match(judgeImageReport({}), /no configuration/);
assert.match(judgeImageReport(null), /no configuration/);

// The second observer of each recovery gates the run.
assert.deepEqual(judgeRecoveryObservers([{ code: 0, signal: null }, { code: 0, signal: null }]), []);
assert.match(judgeRecoveryObservers([{ code: 0 }, { code: 1, signal: null }])[0], /observer 2 exited/);
assert.match(judgeRecoveryObservers([{ code: null, signal: "SIGTERM" }])[0], /observer 1 exited/);
assert.match(judgeRecoveryObservers([null])[0], /observer 1 did not finish/);
assert.match(judgeRecoveryObservers([{ error: "spawn failed" }])[0], /observer 1 exited/);

// One ROM banner per run: a second one is a device restart.
const banner = "rst:0x15 (USB_UART_HPSYS),boot:0xc (SPI_FAST_FLASH_BOOT)";
assert.deepEqual(bootReasons(["ESP-ROM:esp32c6-20220919", banner, "I (23) boot: ESP-IDF"]), ["USB_UART_HPSYS"]);
assert.deepEqual(bootReasons([banner, "{}", "rst:0x7 (LP_WDT_SYS),boot:0xc (SPI_FAST_FLASH_BOOT)"]), ["USB_UART_HPSYS", "LP_WDT_SYS"]);
assert.deepEqual(bootReasons(["no banner here"]), []);

// A record cut in two by an interleaved log line is rejoined; other lines are not records.
const assembler = createRecordAssembler();
assert.equal(assembler.feed('{"event":E (65139) wifi:timeout when WiFi un-init, type=5'), null);
assert.deepEqual(assembler.feed('"sensor-node-session-ended","stage":"serving"}'), { event: "sensor-node-session-ended", stage: "serving" });
assert.deepEqual(assembler.feed('{"event":"sensor-node-advertised"}'), { event: "sensor-node-advertised" });
assert.equal(assembler.feed('{"event":E (1) wifi: x'), null);
assert.equal(assembler.feed("I (2) wifi: something else"), null);
assert.equal(assembler.feed('"stage":"serving"}'), null);
assert.equal(assembler.feed('{"event":E (1) wifi: x'), null);
assert.equal(assembler.feed('"other":1}'), null);

console.log("sensor-node-validator: all cases passed");
