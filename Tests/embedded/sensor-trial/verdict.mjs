// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Engineering replay only. Normalized host times are monotonic milliseconds.
// Never infer a successful observation from the serial milestones.
import { maximumHeapLossBytes, recoveryHeapLoss } from "../../../Platforms/esp32c6-idf/tools/recovery-heap.mjs";

export const limits = {
  cycles: 100, hold: 10_000, wifiHold: 90_000, silence: 7_000, stale: 6_000, timer: 1_000,
  round: 5_000, deadline: 90_000, settle: 120_000, readings: 3,
  freeHeap: 246_784, stack: 6_144, maximumHeapLossBytes,
  sizes: { image: 814_080, flashText: 642_048, staticRAM: 153_600, dramBSS: 38_912, application: 8_192 },
};
const prefix = "32400000-0000-4000-8000-";
export const hosts = { A: prefix + "000000000003", B: prefix + "000000000005" };
export const sensor = {
  source: prefix + "000000000101", objectId: prefix + "000000000102",
  coreType: "CoatyObject", objectType: "axoloty.sensor.Node",
};
const uint32Max = 0xffff_ffff;
const natural = n => Number.isSafeInteger(n) && n >= 0;
const named = s => typeof s === "string" && s.trim().length > 0;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
class Miss extends Error {}
function requireFact(ok, reason) {
  if (!ok) throw new Miss(reason);
}

// The caller declares what the trace claims. The default is the router
// series of #204. A trace cannot lower its own cycle count: a `declared`
// field in the trace must equal the caller's declaration.
export const faults = ["router", "wifi"];
export const routerSeries = Object.freeze({ fault: "router", cycles: limits.cycles });
export function declaration(declared = routerSeries) {
  const { fault, cycles } = declared ?? {};
  if (!faults.includes(fault) || !Number.isSafeInteger(cycles) || cycles < 1 || cycles > limits.cycles) {
    throw new RangeError("declare { fault: " + faults.join(" | ") + ", cycles: 1.." + limits.cycles + " }");
  }
  return { fault, cycles };
}

// A router restart has a forwarding gate. `restored` is the gate release and
// the 90 seconds run from the successful router start. An access point has
// no gate. Its radio returns somewhere between the up request (`start`) and
// the confirmed return (`t0`), so evidence must follow `t0` and the 90
// seconds run from `start`.
function boundary(w, state) {
  const { stop, down, start, t0, release, settled, clock } = w;
  requireFact(natural(t0) && natural(clock?.uncertainty) && Number.isSafeInteger(clock.offset), "clock alignment");
  if (!w.index) {
    requireFact(t0 === 0 && natural(w.end), "startup interval");
    return { end: w.end, restored: 0, deadline: w.end, gate: 0 };
  }
  requireFact((w.fault ?? "router") === state.fault, "fault kind");
  if (state.fault === "wifi") {
    requireFact([stop, down, start, settled].every(natural) && stop > state.end && stop <= down &&
      start - down >= limits.wifiHold && start <= t0 && t0 < start + limits.deadline, "access point interval");
    requireFact(settled >= t0 && settled <= t0 + limits.settle && w.residual === 0, "resource settlement");
    return { end: t0 + limits.settle, restored: t0, deadline: start + limits.deadline, gate: 0 };
  }
  requireFact([stop, down, start, release, settled].every(natural) && stop > state.end &&
    stop <= down && start - down >= limits.hold && start <= t0 && w.startSucceeded === true, "router interval");
  requireFact(w.gateClosed === true && release >= t0 && release < t0 + limits.deadline, "forwarding boundary");
  requireFact(settled >= release && settled <= t0 + limits.settle && w.residual === 0, "resource settlement");
  return { end: t0 + limits.settle, restored: release, deadline: t0 + limits.deadline, gate: release };
}

function serial(w, state, end) {
  let pre, ended, announced;
  let sampledFloor = 0;
  const post = [];
  requireFact(Array.isArray(w.serial), "missing serial");
  for (const s of w.serial) {
    requireFact(s && typeof s === "object", "invalid serial");
    requireFact(natural(s.at) && s.at > state.end && s.at >= state.serialAt && s.at <= end, "serial time");
    state.serialAt = s.at;
    if (s.kind === "boot") {
      requireFact(!w.index && !state.boot && named(s.boot) && named(s.reason), "unexpected boot");
      state.boot = s.boot;
      state.bootAt = s.at;
    }
    requireFact(state.boot && s.boot === state.boot, "serial boot");
    switch (s.kind) {
    case "boot": break;
    case "ended":
      requireFact(w.index && s.at >= w.stop && !ended && !announced && s.session === state.session, "session end");
      // Earlier sessions' unreported losses cannot pay for a new session's gaps.
      state.dropFloor = Math.max(state.dropFloor, state.framesDropped);
      ended = s;
      break;
    case "announced":
      requireFact((!w.index || ended && s.at >= state.window.restored) && !announced &&
        named(s.session) && !state.sessions.has(s.session), "session announcement");
      state.sessions.add(s.session);
      state.session = s.session;
      announced = s;
      break;
    case "queue-full":
      // Multiple refusals may share one report, never the reverse.
      state.observedQueueReports++;
      state.dropFloor++;
      break;
    case "metrics":
      for (const key of ["framesDropped", "framesOversized"]) {
        requireFact(natural(s[key]) && s[key] < uint32Max && s[key] >= state[key], key + " unknown");
        state[key] = s[key];
      }
      sampledFloor = state.dropFloor;
      // Stock sensor metrics omit this dedicated carrier diagnostic. A
      // later sample cannot repair an unknown interval in this boot.
      const conversions = s.conversionFailures;
      if (state.conversionFailures !== null) {
        state.conversionFailures = natural(conversions) && conversions < uint32Max &&
          conversions >= state.conversionFailures ? conversions : null;
      }
      requireFact(!s.framesOversized, "oversize");
      requireFact(natural(s.freeHeap) && natural(s.minimumFreeHeap) &&
        s.freeHeap >= s.minimumFreeHeap && s.minimumFreeHeap >= limits.freeHeap, "heap floor");
      requireFact(natural(s.stackRemaining) && s.stackRemaining >= limits.stack, "stack floor");
      if (s.at < w.stop && s.at > state.end) pre = s;
      if (announced && s.at > announced.at && s.at < end) post.push(s);
      break;
    default: throw new Miss("unknown serial event");
    }
  }
  requireFact(announced && (!w.index || pre && ended && post.length >= 2), "serial milestones");
  // The producer publishes a gap before incrementing the counter. Allow
  // intermediate samples to lag and exclude reports after the last sample.
  requireFact(state.framesDropped >= sampledFloor, "queue report without drop");
  if (w.index) {
    state.heaps.push(post.at(-1).freeHeap);
    return post.at(-1).framesDropped - pre.framesDropped;
  }
  return 0;
}

function sensorFields(e) {
  return Object.keys(sensor).every(k => e[k] === sensor[k]);
}

// Independent sender ledger. The entire possible send interval must fit
// between gate release and receipt. UUIDs alone survive power cycles.
function verifyReading(e, w, ledger, state, beforeCut = false) {
  requireFact(sensorFields(e) && e.channel === "sensor-readings" && natural(e.sequence) &&
    e.sequence <= uint32Max && e.value === e.sequence % 100, "invalid reading");
  const p = ledger.get(e.sequence);
  requireFact(p && sensorFields(p) && p.channel === e.channel && p.value === e.value &&
    p.session === (beforeCut ? state.previousSession : state.session) && p.boot === state.boot && e.session === p.session &&
    e.boot === p.boot && natural(p.deviceAt), "publication mismatch");
  const at = p.deviceAt + w.clock.offset;
  const earliest = beforeCut ? state.previousRelease : (w.index ? state.window.restored : state.bootAt);
  requireFact(natural(at) && at - w.clock.uncertainty >= earliest &&
    at + w.clock.uncertainty <= e.received, "publication time");
}

function watchIdentity(w, name, state, end) {
  const watch = w[name];
  requireFact(watch && Array.isArray(watch.events), "absent observer");
  requireFact(watch.source === hosts[name] && watch.identityMetadata === false, "host configuration");
  for (const key of ["process", "runtime", "watch"]) {
    requireFact(named(watch[key]), "missing " + key);
    if (name === "A" && w.index) {
      requireFact(watch[key] === state.A[key], "replaced " + key);
    } else {
      requireFact(!state.used[key].has(watch[key]), "reused " + key);
      state.used[key].add(watch[key]);
    }
  }
  requireFact(natural(watch.attached) && (name === "A" ?
    watch.attached === state.A.attached && watch.attached < state.bootAt :
    watch.attached >= w.t0 && watch.attached < state.window.deadline), "attachment");
  requireFact(natural(watch.through) && (name === "A" ? watch.through === end :
    watch.through <= w.settled && watch.through >= watch.attached), "reader stopped");
  return watch;
}

function judgeWatch(w, name, state, end, ledger, captures) {
  const watch = watchIdentity(w, name, state, end);
  const persistent = name === "A";
  const recovering = persistent && w.index > 0;
  const prior = recovering ? state.lastA : null;
  const until = state.window.deadline;
  // Without a gate a persistent watch keeps sending requests during the cut.
  const release = state.window.gate;
  const restored = state.window.restored;
  let prev = prior?.last;
  let generationStart = watch.attached;
  let generation = prior?.generation ?? 0;
  let epoch = prior?.epoch ?? 0;
  let ordinal = prior?.ordinal ?? 0;
  let applied = prior?.applied ?? watch.attached;
  let commit = prior?.commit ?? watch.attached;
  let lastStart = prior?.lastStart ?? -Infinity;
  let sequence = persistent ? (prev?.sequence ?? -1) : state.preCutSequence;
  let stale = 0, duplicates = 0, missing = 0;
  let primary = false, needsRound = recovering;
  let lastReceipt = prev?.received ?? watch.attached;
  let alreadyStale = false;
  let last, first, request, answer, qualified, count = 0;
  for (const e of watch.events) {
    requireFact(e && typeof e === "object", "invalid observer event");
    requireFact([e.received, e.committed, e.applied, e.ordinal].every(natural) &&
      e.ordinal > ordinal && e.received >= watch.attached && e.received <= e.committed &&
      e.committed <= e.applied && e.applied >= applied && e.applied <= watch.through &&
      (!recovering || e.applied > state.end), "event clock");
    // Commit and application are separately ordered. A paused reader can
    // apply an earlier change after the next one has already committed.
    requireFact(e.committed >= commit, "commit order");
    commit = e.committed;
    ordinal = e.ordinal;
    applied = e.applied;
    // A continues to observe the previous session while the harness waits
    // for its pre-cut metrics. These values cannot count towards recovery.
    // Window membership follows application time. An earlier receipt may
    // still be pending at the boundary or when the stop command is sent.
    if (recovering && e.kind === "reading" && e.received < w.t0) {
      requireFact(generation === prior.generation &&
        e.generation === generation && e.epoch === epoch, "pre-cut event");
      if (state.previousLedger.has(e.sequence)) {
        verifyReading(e, state.previousWindow, state.previousLedger, state, true);
      } else {
        verifyReading(e, w, ledger, state, true);
      }
      requireFact(e.sequence >= sequence, "regressed sequence");
      if (e.sequence === sequence) {
        duplicates++;
        continue;
      }
      requireFact(e.received >= lastReceipt && applied - lastReceipt < limits.stale, "pre-cut continuity");
      missing += e.sequence - sequence - 1;
      sequence = e.sequence;
      lastReceipt = e.received;
      prev = e;
      continue;
    }
    if (e.kind === "interrupt" || e.kind === "stale") {
      requireFact(!qualified, "interruption after recovery");
      if (e.kind === "interrupt") {
        epoch++;
      } else {
        requireFact(!alreadyStale, "duplicate or late stale");
        alreadyStale = true;
        if (recovering && lastReceipt === prev.received) {
          requireFact(++stale === 1 && applied <= w.t0, "duplicate or late stale");
        }
        requireFact(e.committed - lastReceipt >= limits.stale && applied - lastReceipt <= limits.stale + limits.timer,
          "stale boundary");
        needsRound = true;
      }
      generationStart = e.committed;
      generation++;
      request = answer = first = last = null;
      count = 0;
    }
    requireFact(e.generation === generation && e.epoch === epoch, "old generation");
    requireFact(e.kind === "interrupt" || e.kind === "stale" || e.received >= generationStart,
      "receipt before generation");
    switch (e.kind) {
    case "interrupt": case "stale": break;
    case "discover": {
      const id = e.id;
      requireFact(typeof id === "string" && uuid.test(id) && !state.ids.has(id), "reused or invalid correlation");
      state.ids.add(id);
      requireFact(e.committed - lastStart >= limits.round && typeof e.admitted === "boolean", "round start");
      lastStart = e.committed;
      const sent = captures.get(id);
      requireFact(e.admitted ? sent && sent.source === watch.source && sent.at >= Math.max(release, e.committed)
        && sent.at <= watch.through && sent.at < e.committed + limits.round : !sent, "request capture");
      captures.delete(id);
      request = e.admitted && e.committed >= w.t0 ? { ...e, sent: sent.at } : null;
      break;
    }
    case "resolve":
      requireFact(sensorFields(e) && request && request.id === e.id && e.received >= Math.max(request.sent, state.bootAt) &&
        e.committed < request.committed + limits.round && e.committed >= request.committed,
        "unmatched Resolve");
      if (!needsRound || first && request.ordinal > first.ordinal) answer ??= e;
      request = null;
      break;
    case "advertise":
      requireFact(sensorFields(e) && e.primary === true && e.received >= Math.max(restored, state.bootAt), "announcement");
      primary = true;
      break;
    case "reading":
      verifyReading(e, w, ledger, state);
      requireFact(e.sequence >= sequence, "regressed sequence");
      if (e.sequence === sequence) {
        duplicates++;
        break;
      }
      if (sequence >= 0) missing += e.sequence - sequence - 1;
      sequence = e.sequence;
      requireFact(applied - e.received < limits.stale, "stale at application");
      if (last) {
        requireFact(e.received >= last.received && applied - last.received < limits.stale, "reading gap");
      } else {
        first = e;
        // Discarded progress cannot extend B's deadline from attachment.
        if (needsRound || e.committed - watch.attached >= limits.stale) {
          needsRound = true;
          answer = null;
        }
      }
      last = e;
      lastReceipt = e.received;
      alreadyStale = false;
      count++;
      break;
    default: throw new Miss("unknown observer event");
    }
    if (!qualified && answer && count >= limits.readings && (w.index || primary)) {
      requireFact(applied < until, "observation deadline");
      requireFact(applied - last.received < limits.stale, "reading gap");
      qualified = { at: applied, answer: answer.id, first: first.sequence };
    }
  }
  if (recovering) {
    requireFact(w.stop - prev.received < limits.stale && w.t0 - prev.received >= limits.silence,
      "pre-cut continuity");
    requireFact(stale === 1, "missing stale");
    state.preCutSequence = prev.sequence;
  }
  requireFact(w.index || primary, "missing primary");
  requireFact(count >= limits.readings, "insufficient readings");
  requireFact(qualified, "missing qualifying round");
  requireFact(watch.through - last.received < limits.stale, "continued service");
  if (persistent) state.lastA = { last, epoch, generation, ordinal, applied, lastStart, commit };
  const result = { ...qualified, elapsed: qualified.at - w.t0, duplicates, missing };
  // The budget started at the earliest moment the fault could have ended.
  if (until !== w.t0 + limits.deadline) result.budgetElapsed = qualified.at - (until - limits.deadline);
  return result;
}

export function judgeTrial(trace, declared = routerSeries) {
  declared = declaration(declared);
  const state = {
    fault: declared.fault,
    end: -1, serialAt: -1, sessions: new Set(), published: new Set(), ids: new Set(), heaps: [],
    used: { process: new Set(), runtime: new Set(), watch: new Set() },
    framesDropped: 0, framesOversized: 0, conversionFailures: 0, observedQueueReports: 0, dropFloor: 0, A: trace?.initial?.A,
  };
  const cycles = [];
  let cycle = 0, observer = null;
  try {
    requireFact(trace?.initial?.index === 0 && Array.isArray(trace.cycles), "missing startup");
    requireFact(trace.declared === undefined || trace.declared?.fault === declared.fault &&
      trace.declared.cycles === declared.cycles, "declaration");
    for (const [field, ceiling] of Object.entries(limits.sizes)) {
      const size = trace.sizes?.[field];
      requireFact(natural(size) && size > 0 && size <= ceiling, field + " size");
    }
    for (const w of [trace.initial, ...trace.cycles]) {
      requireFact(w?.index === cycle && cycle <= declared.cycles, "cycle order");
      state.window = boundary(w, state);
      const end = state.window.end;
      state.previousSession = state.session;
      const drops = serial(w, state, end);
      requireFact(Array.isArray(w.publications) && Array.isArray(w.captures), "missing ledger");
      const ledger = new Map();
      for (const p of w.publications) {
        requireFact(p && natural(p.sequence) && p.sequence <= uint32Max && !state.published.has(p.sequence), "ambiguous publication");
        state.published.add(p.sequence);
        ledger.set(p.sequence, p);
      }
      const captures = new Map();
      for (const sent of w.captures) {
        observer = Object.keys(hosts).find(k => hosts[k] === sent?.source) ?? null;
        requireFact(observer && natural(sent.at) && sent.at <= end &&
          typeof sent.id === "string" && uuid.test(sent.id), "invalid request capture");
        requireFact(!captures.has(sent.id) && !state.ids.has(sent.id), "reused or invalid correlation");
        captures.set(sent.id, sent);
      }
      observer = "A";
      const A = judgeWatch(w, observer, state, end, ledger, captures);
      let B;
      if (cycle) {
        observer = "B";
        B = judgeWatch(w, observer, state, end, ledger, captures);
        requireFact(w.B.through >= Math.max(A.at, B.at), "early close");
      }
      observer = null;
      if (captures.size) {
        const unused = captures.values().next().value;
        observer = unused.source === hosts.A ? "A" : "B";
        throw new Miss("unmatched request capture");
      }
      if (cycle) cycles.push({ cycle, A, B, drops });
      state.previousWindow = w;
      state.previousLedger = ledger;
      state.previousRelease = cycle ? state.window.restored : state.bootAt;
      state.end = end;
      cycle++;
    }
    requireFact(cycles.length === declared.cycles, "incomplete series");
    cycle = declared.cycles;
    // The median compares cycles 1-10 with 91-100. A shorter declared run
    // has no such comparison and reports null.
    const heapLoss = recoveryHeapLoss({ cycles: cycle, freeHeapAfterEachCycleBytes: state.heaps });
    requireFact(cycle !== limits.cycles || heapLoss !== null && heapLoss <= maximumHeapLossBytes, "median heap loss");
    const cycleDrops = cycles.reduce((total, c) => total + c.drops, 0);
    const worst = {};
    for (const name of ["A", "B"]) {
      const slowest = cycles.reduce((a, b) => a[name].elapsed >= b[name].elapsed ? a : b);
      worst[name] = { cycle: slowest.cycle, elapsed: slowest[name].elapsed };
    }
    return { passed: true, declared, cycles, worst, heapLoss, framesDropped: state.framesDropped, framesOversized: state.framesOversized,
      outsideCycleDrops: state.framesDropped - cycleDrops, observedQueueReports: state.observedQueueReports,
      conversionFailures: state.conversionFailures };
  } catch (error) {
    if (!(error instanceof Miss)) throw error;
    return { passed: false, declared, cycle, observer, reason: error.message, cycles,
      framesDropped: null, framesOversized: null, outsideCycleDrops: null, conversionFailures: null };
  }
}
