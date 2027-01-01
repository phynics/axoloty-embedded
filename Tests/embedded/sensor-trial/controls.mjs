// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import { hosts, sensor } from "./verdict.mjs";

const boot = "synthetic-boot";
const clock = { offset: 5, uncertainty: 1 };
const id = n => "50000000-0000-4000-8000-" + String(n).padStart(12, "0");
function reader(name, index, attached, through) {
  return {
    process: name + index, runtime: name + index, watch: name + index,
    source: hosts[name], identityMetadata: false, attached, through, events: [],
  };
}

function metrics(at) {
  return { kind: "metrics", boot, at, freeHeap: 260000, minimumFreeHeap: 250000,
    stackRemaining: 6500, framesDropped: 0, framesOversized: 0 };
}

// Each observer commits locally. The capture, serial stream and device
// publication stamps are separate inputs, including the unanswered Discover.
// `fault: "wifi"` scripts an access point cut: no gate, a 90 s hold and
// requests that A keeps sending while the sensor is unreachable.
export function synthetic(extendedCycle = null, { fault = "router", cycles = 100 } = {}) {
  const wifi = fault === "wifi";
  const hold = wifi ? 90000 : 10000;
  let end = 0, sequence = 0, previousReceipt, ordinalA = 0;
  const trace = {
    origin: "synthetic",
    sizes: { image: 810000, flashText: 640000, staticRAM: 150000, dramBSS: 38000, application: 8000 },
    cycles: [],
  };
  for (let index = 0; index <= cycles; index++) {
    const stop = end + 500 + (index === extendedCycle ? 8000 : 0);
    const t0 = index ? stop + hold + 100 : 0;
    end = t0 + (index ? 120000 : 7000);
    const session = "session-" + index;
    const w = { index, t0, clock: { ...clock }, A: reader("A", 0, 0, end),
      serial: [], captures: [], publications: [] };
    const emit = (who, kind, at, fields = {}) => {
      const events = w[who].events;
      const ordinal = who === "A" ? (ordinalA += 10) : (events.length + 1) * 10;
      events.push({ kind, received: at, committed: at, applied: at, ordinal,
        generation: who === "A" ? index : 0, epoch: 0, ...fields });
    };
    const discover = (who, at, n) => {
      emit(who, "discover", at, { admitted: true, id: id(n) });
      w.captures.push({ source: hosts[who], id: id(n), at: at + 1 });
    };
    if (index) {
      trace.cycles.push(w);
      Object.assign(w, { stop, down: stop + 10, start: stop + hold + 10 }, wifi ? { fault } :
        { startSucceeded: true, gateClosed: true, release: t0 + 1 }, { settled: end, residual: 0,
        B: reader("B", index, t0, t0 + 10000) });
      w.serial.push(metrics(stop - 100), { kind: "ended", boot, at: stop + 100,
        session: "session-" + (index - 1) });
      if (index === extendedCycle) {
        // A keeps receiving while the harness waits for a metrics sample.
        const previous = trace.cycles.at(-2);
        const last = previous.A.events.at(-1);
        for (let i = 0; i < 4; i++) {
          previousReceipt += 2000;
          sequence++;
          const fields = { sequence, value: sequence % 100 };
          w.publications.push({ ...previous.publications.at(-1), ...fields, deviceAt: previousReceipt - 10 });
          const event = { ...last, ...fields, ordinal: ordinalA += 10 };
          time(event, previousReceipt);
          w.A.events.push(event);
        }
      }
      emit("A", "stale", previousReceipt + 6000);
      if (wifi) for (let at = stop + 20000, n = 0; at < t0 - 5000; at += 20000) discover("A", at, 9000 + index * 10 + n++);
      discover("A", t0 + 10, index * 3);
      discover("B", t0 + 20, index * 3 + 1);
      emit("B", "resolve", t0 + 100, { ...sensor, id: id(index * 3 + 1) });
    } else {
      trace.initial = w;
      w.end = end;
      w.serial.push({ kind: "boot", at: 10, boot, reason: "POWERON" });
      discover("A", 1, 1);
      emit("A", "advertise", 50, { ...sensor, primary: true });
    }
    w.serial.push({ kind: "announced", at: t0 + 40, boot, session },
      metrics(t0 + 3000), metrics(end - 100));
    for (let at = t0 + 1999; at < end; at += 2000) {
      if (at === t0 + 5999) {
        discover("A", t0 + 5010, index * 3 + 2);
        emit("A", "resolve", t0 + 5100, { ...sensor, id: id(index * 3 + 2) });
      }
      sequence++;
      const reading = { ...sensor, boot, session, sequence, value: sequence % 100, channel: "sensor-readings" };
      w.publications.push({ ...reading, deviceAt: at - 10 });
      emit("A", "reading", at, reading);
      previousReceipt = at;
      if (index && at < w.B.through) emit("B", "reading", at, reading);
    }
  }
  return trace;
}

const affected = 37;
const first = (watch, kind) => watch.events.find(e => e.kind === kind);
const reading = w => first(w, "reading");
const stale = w => first(w.A, "stale");
function time(e, at) {
  e.applied = e.committed = e.received = at;
}
function delayedB(w, delay, confirm = false, tieBefore = false) {
  w.B.events.splice(2, 2);
  const e = reading(w.B);
  e.applied = e.committed = w.t0 + delay;
  if (confirm) {
    const start = { ...w.B.events[0], id: id(1000), ordinal: e.ordinal + (tieBefore ? -1 : 1) };
    const answer = { ...w.B.events[1], id: start.id, ordinal: e.ordinal + 2 };
    time(start, e.committed);
    time(answer, start.committed + 10);
    w.captures.push({ source: hosts.B, id: start.id, at: start.committed + 1 });
    w.B.events.splice(tieBefore ? 2 : 3, 0, start);
    w.B.events.splice(4, 0, answer);
  }
}

function replaceId(w, who, old, next) {
  for (const e of [...w[who].events, ...w.captures]) if (e.id === old) e.id = next;
}

function reset(w, retry) {
  const r = reading(w.B);
  const interrupt = { ...r, kind: "interrupt", generation: 1, epoch: 1, ordinal: r.ordinal + 1 };
  time(interrupt, r.received + 1);
  w.B.events.splice(3, 0, interrupt);
  for (const e of w.B.events.slice(4)) e.epoch = e.generation = 1;
  if (retry) {
    const request = { ...w.B.events[0], id: id(1000), ordinal: 41, generation: 1, epoch: 1 };
    const reply = { ...w.B.events[1], id: request.id, ordinal: 42, generation: 1, epoch: 1 };
    time(request, w.t0 + 5020);
    time(reply, w.t0 + 5100);
    w.captures.push({ source: hosts.B, id: request.id, at: request.committed + 1 });
    w.B.events.splice(5, 0, request, reply);
  }
}

function lateAnswer(w, delay) {
  // Keep both readers live through the final application. Neither
  // stale data nor a short B lifetime should explain the verdict.
  const [request, resolve] = w.A.events.splice(4, 2);
  const insert = (e, at) => {
    time(e, at);
    const i = w.A.events.findIndex(item => item.committed > at);
    e.ordinal = w.A.events[i - 1].ordinal + 1;
    w.A.events.splice(i, 0, e);
  };
  insert(request, w.t0 + 88000);
  w.captures[2].at = request.committed + 1;
  insert(resolve, w.t0 + 89999);
  resolve.applied = w.t0 + delay;
  w.B.through = w.t0 + 91000;
  for (const e of w.A.events) {
    if (e.kind === "reading" && e.received > w.t0 + 10000 && e.received < w.B.through) {
      w.B.events.push({ ...e, generation: 0, ordinal: w.B.events.at(-1).ordinal + 10 });
    }
  }
}

export function controls() {
  const cases = [];
  const pass = (name, change, accounting = {}) => cases.push({ name, change,
    expected: { passed: true, drops: 0, outsideCycleDrops: 0, observedQueueReports: 0,
      heapLoss: 0, conversionFailures: null, ...accounting } });
  const fail = (name, observer, reason, change, cycle = affected, completed = Math.max(0, cycle - 1)) =>
    cases.push({ name, change, expected: { passed: false, cycle, observer, reason, completed } });
  pass("baseline", () => {});
  pass("metrics-119999", w => { w.serial.at(-1).at = w.t0 + 119999; });
  fail("metrics-120000", null, "serial milestones", w => { w.serial.at(-1).at = w.t0 + 120000; });
  fail("B-below-pre-cut", "B", "regressed sequence", w => {
    // Zero was never published. Give B its own matching sender record.
    Object.assign(reading(w.B), { sequence: 0, value: 0 });
    w.publications.push({ ...w.publications[0], sequence: 0, value: 0 });
  });
  fail("queued-before-interrupt", "B", "receipt before generation", w => {
    reset(w, true);
    time(first(w.B, "interrupt"), w.t0 + 4000);
    const queued = w.B.events[4];
    queued.committed = queued.applied = w.t0 + 4001;
  });
  fail("restart-overdue", "B", "missing qualifying round", w => {
    reset(w, true);
    w.B.events.splice(4, 1);
    const next = w.B.events.find(e => e.kind === "reading" && e.generation === 1);
    next.committed = next.applied = w.t0 + 6000;
  });
  pass("pending-at-end", (w, t) => {
    const previous = t.cycles[w.index - 2];
    const pending = previous.A.events.pop();
    pending.applied = previous.A.through + 1;
    w.A.events.unshift(pending);
  });
  pass("pending-at-stop", (w, t) => {
    const pending = t.cycles[w.index - 2].A.events.pop();
    pending.committed = w.stop;
    pending.applied = w.stop + 1;
    w.A.events.unshift(pending);
  });
  function lastReceipt(w, t, at) {
    // A publication still in flight as the router shuts down can reach
    // the host later. Keep its original session and sender timestamp.
    const pending = t.cycles[w.index - 2].A.events.pop();
    time(pending, at);
    w.A.events.unshift(pending);
    time(stale(w), at + 6000);
  }
  pass("while-stopping", (w, t) => lastReceipt(w, t, w.stop + 1));
  pass("silence-7000", (w, t) => lastReceipt(w, t, w.t0 - 7000));
  fail("silence-6999", "A", "pre-cut continuity", (w, t) => lastReceipt(w, t, w.t0 - 6999));
  const extended = cases.length;
  pass("continuous-pre-cut", () => {});
  fail("pre-cut-gap", "A", "pre-cut continuity", w => w.A.events.splice(0, 2));
  fail("pre-cut-session", "A", "publication mismatch", w => {
    w.publications[0].session = w.A.events.at(-1).session;
  });
  for (const control of cases.slice(extended)) control.extendedCycle = affected;
  pass("interrupted-A", (w, t) => {
    const event = stale(w);
    const interruption = { ...event, kind: "interrupt", ordinal: event.ordinal - 1, epoch: 1 };
    time(interruption, w.down);
    for (const c of t.cycles.slice(w.index - 1)) {
      for (const e of c.A.events) { e.generation++; e.epoch++; }
    }
    w.A.events.unshift(interruption);
  });
  pass("stale-7000", w => time(stale(w), stale(w).received + 1000));
  for (const delay of [5999, 7001]) {
    fail("stale-" + delay, "A", "stale boundary", w => time(stale(w), stale(w).received + delay - 6000));
  }
  fail("missing-stale", "A", "missing stale", w => {
    w.A.events.shift();
    for (const e of w.A.events) e.generation--;
  });
  fail("double-stale", "A", "duplicate or late stale", w =>
    w.A.events.splice(1, 0, { ...stale(w), ordinal: stale(w).ordinal + 1 }));
  pass("B-5999", w => delayedB(w, 5999));
  fail("B-6000", "B", "missing qualifying round", w => delayedB(w, 6000));
  pass("tie-after", w => delayedB(w, 6000, true));
  fail("tie-before", "B", "missing qualifying round", w => delayedB(w, 6000, true, true));
  pass("restart-generation", w => reset(w, true));
  fail("mixed-generation", "B", "missing qualifying round", w => reset(w, false));
  fail("old-generation", "B", "old generation", w => { reading(w.B).generation--; });
  fail("old-epoch", "A", "old generation", w => { first(w.A, "resolve").epoch++; });
  fail("same-answer", "B", "reused or invalid correlation", w => {
    delayedB(w, 6000, true);
    replaceId(w, "B", w.captures.at(-1).id, w.captures[2].id);
  });
  fail("earlier-cycle", "A", "reused or invalid correlation", (w, t) =>
    replaceId(w, "A", w.captures[2].id, t.cycles[0].captures[2].id));
  fail("unanswered-reuse", "A", "reused or invalid correlation", (w, t) =>
    replaceId(w, "A", w.captures[0].id, t.cycles[0].captures[0].id));
  fail("unlogged-request", "B", "reused or invalid correlation", (w, t) =>
    w.captures.push({ ...w.captures[1], id: t.cycles[0].captures[1].id }));
  fail("orphan-request", "B", "unmatched request capture", w =>
    w.captures.push({ source: hosts.B, id: id(1000), at: w.B.through - 1 }));
  fail("sent-after-close", "B", "request capture", w => {
    const start = { ...w.B.events[0], id: id(1000), ordinal: w.B.events.at(-1).ordinal + 1 };
    time(start, w.B.through - 1);
    w.B.events.push(start);
    w.captures.push({ source: hosts.B, id: start.id, at: w.B.through + 1 });
  });
  fail("wrong-answer", "B", "unmatched Resolve", w => { first(w.B, "resolve").id = w.captures[0].id; });
  fail("wrong-source", "A", "invalid reading", w => { reading(w.A).source = hosts.A; });
  fail("wrong-type", "B", "unmatched Resolve", w => { first(w.B, "resolve").coreType = "other"; });
  fail("value", "B", "invalid reading", w => { reading(w.B).value++; });
  fail("uint32", "A", "invalid reading", w => { reading(w.A).sequence = 2 ** 32; });
  fail("identity", "A", "host configuration", w => { w.A.identityMetadata = true; });
  fail("same-host", "B", "host configuration", w => { w.B.source = hosts.A; });
  fail("no-B", "B", "absent observer", w => { delete w.B; });
  for (const key of ["process", "runtime", "watch"]) {
    fail("replace-A-" + key, "A", "replaced " + key, w => { w.A[key] += "2"; });
    fail("reuse-B-" + key, "B", "reused " + key, (w, t) => { w.B[key] = t.cycles[0].B[key]; });
  }
  fail("extra-boot", null, "unexpected boot", w => w.serial.splice(1, 0, { kind: "boot", at: w.stop, boot }));
  fail("double-end", null, "session end", w => w.serial.splice(2, 0, { ...w.serial[1] }));
  fail("buffered", "A", "publication time", w => { w.publications[0].deviceAt = w.stop - 100; });
  fail("ambiguous-time", "A", "publication time", w => { w.publications[0].deviceAt = w.release - clock.offset; });
  fail("unknown-clock", null, "clock alignment", w => { delete w.clock.uncertainty; });
  fail("wrong-session", "A", "publication mismatch", w => { w.publications[0].session = "old"; });
  fail("no-publication", "A", "publication mismatch", w => w.publications.shift());
  fail("early-forward", null, "forwarding boundary", w => { w.release = w.t0 - 1; });
  fail("ambiguous-gate", null, "forwarding boundary", w => { delete w.gateClosed; });
  fail("short-down", null, "router interval", w => { w.start--; });
  fail("stalled-reader", "A", "stale at application", w => {
    for (const e of w.A.events.slice(2)) e.applied = Math.max(e.applied, w.t0 + 90001);
  });
  pass("answer-89999", w => lateAnswer(w, 89999));
  fail("late-answer-good-serial", "A", "observation deadline", w => lateAnswer(w, 90000));
  fail("early-close", "B", "early close", w => {
    lateAnswer(w, 89999);
    w.B.through = w.t0 + 89998;
    w.B.events.pop();
  });
  fail("six-second-gap", "A", "reading gap", w => {
    w.A.events = w.A.events.filter(e => e.kind !== "reading" || ![3999, 5999].includes(e.received - w.t0));
  });
  fail("stopped-at-90", "A", "continued service", w => {
    w.A.events = w.A.events.filter(e => e.received < w.t0 + 90000);
  });
  fail("short-watch", "A", "reader stopped", w => { w.A.through--; });
  fail("duplicates", "B", "insufficient readings", w => {
    w.B.events.splice(4);
    w.B.events.push({ ...w.B.events.at(-1), ordinal: 50 });
  });
  fail("serial-tail", null, "serial milestones", w => w.serial.pop());
  fail("heap-floor", null, "heap floor", w => { w.serial[0].minimumFreeHeap = 246783; });
  fail("stack-floor", null, "stack floor", w => { w.serial.at(-2).stackRemaining = 6143; });
  fail("missing-size", null, "application size", (_, t) => { delete t.sizes.application; }, 0);
  fail("image", null, "image size", (_, t) => { t.sizes.image = 814081; }, 0);
  fail("residual", null, "resource settlement", w => { w.residual = 1; });
  const loss = bytes => (_, t) => { for (const c of t.cycles.slice(-10)) c.serial.at(-1).freeHeap -= bytes; };
  pass("heap-1024", loss(1024), { heapLoss: 1024 });
  fail("heap-1025", null, "median heap loss", loss(1025), 100, 100);
  function queueReport(w) {
    w.serial.splice(3, 0, { kind: "queue-full", at: w.t0 + 200, boot });
  }
  fail("report-without-drop", null, "queue report without drop", queueReport);
  fail("prior-drop-only", null, "queue report without drop", (w, t) => {
    queueReport(w);
    for (const c of t.cycles.slice(w.index - 1)) {
      for (const s of c.serial) if (s.kind === "metrics") s.framesDropped = 1;
    }
  });
  pass("report-before-counter", (w, t) => {
    queueReport(w);
    for (const c of t.cycles.slice(w.index - 1)) {
      for (const s of c.serial) if (s.kind === "metrics" && s.at > w.t0 + 3000) s.framesDropped = 1;
    }
  }, { drops: 1, observedQueueReports: 1 });
  pass("report-after-final-sample", (_, t) => {
    const last = t.cycles.at(-1);
    last.serial.push({ kind: "queue-full", at: last.t0 + 119999, boot });
  }, { observedQueueReports: 1 });
  pass("two-drops", (w, t) => {
    queueReport(w);
    for (const c of t.cycles.slice(w.index - 1)) {
      for (const s of c.serial) if (s.kind === "metrics" && s.at > w.t0) s.framesDropped = 2;
    }
  }, { drops: 2, observedQueueReports: 1 });
  pass("drops-outside-cycles", (w, t) => {
    // One before the pre-cut sample, one exactly at the exclusive end.
    w.serial.push(metrics(w.t0 + 120000));
    for (const c of t.cycles.slice(w.index - 1)) {
      for (const s of c.serial) if (s.kind === "metrics") s.framesDropped = s.at < w.t0 + 120000 ? 1 : 2;
    }
  }, { drops: 2, outsideCycleDrops: 2 });
  function conversions(w, t) {
    for (const c of [t.initial, ...t.cycles]) {
      for (const s of c.serial) if (s.kind === "metrics") s.conversionFailures = s.at > w.t0 ? 1 : 0;
    }
  }
  pass("conversion-failure", conversions, { conversionFailures: 1 });
  for (const [name, value] of [["missing", undefined], ["decreasing", 2], ["saturated", 0xffffffff]]) {
    pass(name + "-conversions", (w, t) => {
      conversions(w, t);
      w.serial[0].conversionFailures = value;
    });
  }
  fail("oversize", null, "oversize", w => { w.serial.at(-1).framesOversized = 1; });
  fail("decreasing", null, "framesDropped unknown", w => { w.serial[0].framesDropped = 1; });
  for (const key of ["framesDropped", "framesOversized"]) {
    fail("missing-" + key, null, key + " unknown", w => { delete w.serial[0][key]; });
    fail("saturated-" + key, null, key + " unknown", w => { w.serial[0][key] = 0xffffffff; });
  }
  fail("startup-primary", "A", "missing primary", (_, t) => { t.initial.A.events.splice(1, 1); }, 0);
  fail("missing-cycle", null, "cycle order", (_, t) => { t.cycles.splice(affected - 1, 1); });
  fail("last-cycle", null, "incomplete series", (_, t) => { t.cycles.pop(); }, 100);
  fail("commit-order", "B", "commit order", w => {
    const e = reading(w.B);
    e.received = e.committed = w.t0 + 75;
  });
  fail("round-expired", "B", "unmatched Resolve", w => {
    const r = first(w.B, "resolve");
    r.committed = r.applied = w.t0 + 5020;
    w.B.events.splice(2, 2);
  });
  fail("after-qualification", "A", "interruption after recovery", w => {
    const last = w.A.events.at(-1);
    w.A.events.push({ ...last, kind: "interrupt", ordinal: last.ordinal + 1 });
  });
  return cases;
}

export function generate(control) {
  const trace = synthetic(control.extendedCycle);
  control.change(trace.cycles[affected - 1], trace);
  return trace;
}
