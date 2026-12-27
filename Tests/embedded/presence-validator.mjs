// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

export const leaseMS = 45_000;
export const intervalMS = 5_000;
const pollToleranceMS = 100;

export function parsePresence(line) {
  const start = line.indexOf('{"presence":');
  if (start < 0) return null;
  return JSON.parse(line.slice(start));
}

function requireCheck(condition, message) {
  if (!condition) throw new Error(message);
}

function select(records, name, phase) {
  return records.filter(r => r.presence === name && (!phase || r.phase === phase));
}

function one(records, name, phase) {
  const matching = select(records, name, phase);
  requireCheck(matching.length === 1, "expected one " + name + " in " + (phase ?? "run"));
  return matching[0];
}

// A measurement never changes certification. Only judge an attempted
// qualification after both units have the requested firmware.
export function presenceOutcome({ mode, started, failure, validation }) {
  if (mode !== "qualification" || !started) return null;
  if (failure != null || validation?.passed !== true) {
    return { status: "failed", result: "presence qualification failed. See the private run trace." };
  }
  return { status: "passed",
    result: "refreshed, expired and reused slot, retained control, released residual Associate on live epoch change" };
}

export function presenceMetrics(records) {
  const minimum = key => records.reduce((n, r) => Math.min(n, r[key]), Infinity);
  return {
    minimumFreeHeap: minimum("heapMin"), minimumStackRemaining: minimum("stackMin"),
    queueGapNotifications: records.reduce((n, r, i) => n + r.queueGaps -
      (r.presence === "boot" ? 0 : records[i - 1]?.queueGaps ?? 0), 0),
  };
}

// Each canonical Advertise is one publication. Distinguish skipped periods
// (including failed refresh sends) from publications missing at the observer.
export function presenceTraffic(a, b) {
  const sent = select(a, "sent").length;
  const replays = select(a, "online").length;
  const opportunities = a.reduce((total, record, i) => {
    if (!i || record.presence === "boot") return total;
    return total + (record.next - a[i - 1].next) / intervalMS;
  }, 0);
  const heard = b.filter(r => ["announced", "renewed", "released"].includes(r.presence));
  const gaps = heard.slice(1).map((r, i) => r.ms - heard[i].ms);
  return {
    periodicSends: sent, missedPeriods: opportunities - sent, sessionAdvertisements: replays, received: heard.length,
    unobservedAdvertisements: sent + replays - heard.length,
    maximumReceiveGapMS: Math.max(0, ...gaps), departures: select(b, "expired").length,
  };
}

function checkTrace(records, phases, events) {
  let last;
  for (const r of records) {
    requireCheck(events.includes(r.presence) && phases.includes(r.phase), "unexpected presence event or phase");
    for (const key of ["ms", "epoch", "peer", "next", "slots", "rows", "queueGaps", "heapMin", "stackMin"]) {
      requireCheck(Number.isSafeInteger(r[key]) && r[key] >= 0 && r[key] <= 0xffffffff, "invalid " + key);
    }
    requireCheck(r.lease === leaseMS && r.interval === intervalMS && r.epoch && r.stackMin && r.heapMin, "settings or resource sample");
    if (last) requireCheck(phases.indexOf(r.phase) >= phases.indexOf(last.phase), "phase order");
    if (r.presence !== "boot") {
      requireCheck(last && last.epoch === r.epoch && last.ms <= r.ms && last.queueGaps <= r.queueGaps, "boot continuity");
    }
    last = r;
  }
}

/** Judge only the complete, ordered qualification sequence. Sweeps are measurements. */
export function evaluatePresence({ a, b, outage }) {
  const phases = ["steady", "down", "recovery", "silent", "return", "replace"];
  checkTrace(a, phases, ["boot", "online", "sent", "offline"]);
  checkTrace(b, phases, ["boot", "online", "control", "announced", "associated", "renewed", "expired", "released"]);
  requireCheck(Number.isFinite(outage?.durationMS) && outage.durationMS >= 1_000 && outage.durationMS < leaseMS, "short outage duration");
  const boots = ["steady", "return", "replace"].map(phase => one(a, "boot", phase));
  requireCheck(select(a, "boot").length === 3 && new Set(boots.map(r => r.epoch)).size === 3, "owner restart or repeated epoch");
  requireCheck(one(b, "boot").phase === "steady" && one(b, "online", "steady").slots === 1, "observer startup");
  requireCheck(select(b, "online").length === 1, "observer reconnected");
  const online = one(a, "online", "steady");
  const offline = one(a, "offline");
  const restored = one(a, "online", "recovery");
  requireCheck(offline.phase === "down" && online.ms < offline.ms && offline.ms < restored.ms, "no observed owner interruption");
  one(a, "online", "return");
  one(a, "online", "replace");
  requireCheck(select(a, "online").length === 4, "unexpected session");
  for (const r of a.filter(r => ["sent", "online"].includes(r.presence))) {
    const boot = boots.find(start => start.epoch === r.epoch);
    requireCheck(boot && r.slots === 6 && r.next > r.ms && r.next - r.ms <= intervalMS &&
      (r.next - boot.next) % intervalMS === 0, "refresh phase changed");
    if (r.presence === "sent") requireCheck(r.ms - (r.next - intervalMS) <= pollToleranceMS, "late refresh");
  }
  for (const phase of ["steady", "recovery", "return", "replace"]) {
    requireCheck(select(a, "sent", phase).length && select(b, "renewed", phase).length, "missing refresh in " + phase);
  }
  const first = one(b, "announced", "steady");
  const initialControl = one(b, "control", "steady");
  const association = one(b, "associated");
  const expired = one(b, "expired");
  const returned = one(b, "announced", "return");
  const released = one(b, "released");
  requireCheck(b.indexOf(initialControl) < b.indexOf(first) && initialControl.slots === 3 && first.slots === 7 && first.rows === 0 &&
    association.phase === "steady" && association.slots === 7 && association.rows === 1 &&
    b.indexOf(first) < b.indexOf(association), "initial objects or Associate missing");
  requireCheck(association.peer === first.peer && first.peer === boots[0].epoch && returned.peer === boots[1].epoch && released.peer === boots[2].epoch, "owner epoch mismatch");
  const before = select(b, "renewed", "steady").at(-1);
  const after = select(b, "renewed", "recovery")[0];
  requireCheck(after.ms - before.ms < leaseMS && after.ms > before.ms, "reconnect outside lease");
  const last = select(b, "renewed", "recovery").at(-1);
  const expiryAgeMS = expired.ms - last.ms;
  requireCheck(expired.phase === "silent" && expired.peer === first.peer && expired.slots === 3 && expired.rows === 1 &&
    expiryAgeMS >= leaseMS && expiryAgeMS <= leaseMS + pollToleranceMS, "expiry timing, identity or residual row");
  requireCheck(returned.slots === 7 && returned.rows === 1 && returned.ms > expired.ms, "slot reuse or residual row");
  requireCheck(released.phase === "replace" && released.slots === 7 && released.rows === 0 &&
    released.ms - select(b, "renewed", "return").at(-1).ms < leaseMS, "live epoch replacement did not release row");
  requireCheck(select(b, "announced").length === 2, "spurious departure or redelivery");
  for (const r of select(b, "renewed")) {
    const start = r.phase === "replace" ? released : r.phase === "return" ? returned : association;
    requireCheck(r.phase !== "silent" && r.peer === start.peer && r.slots === 7 && r.rows === start.rows &&
      b.indexOf(r) > b.indexOf(start), "unexpected refresh or lost control");
  }
  const traffic = presenceTraffic(a, b);
  requireCheck(Number.isSafeInteger(traffic.missedPeriods) && traffic.missedPeriods >= 0, "invalid refresh count");
  requireCheck(traffic.unobservedAdvertisements >= 0, "more receipts than advertisements");
  return { passed: true, leaseMS, intervalMS, expiryAgeMS, reconnectGapMS: after.ms - before.ms,
    residualAfterExpiryMS: released.ms - expired.ms, traffic, owner: presenceMetrics(a), observer: presenceMetrics(b) };
}
