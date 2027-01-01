// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Live data are always stored in host CLOCK_MONOTONIC ms. Only the replay
// copy uses relative timestamps. Device fields and event order are immutable.
function relative(row, fields, origin) {
  const result = { ...row };
  for (const key of fields)
    if (Number.isSafeInteger(row[key])) result[key] -= origin;
  return result;
}
const hostFields = ['at','arrival'];
const eventFields = ['received','committed','applied','arrival'];
const windowFields = ['stop','down','start','t0','release','settled','end',
  'earliestRestoration','latestRestoration','deadline'];

export function assemble({ origin, declared, sizes, windows, A, serial, publications, captures }) {
  const sent = new Map();
  for (const p of publications)
    sent.set(p.sequence,sent.has(p.sequence) ? null : p);
  function watch(reader, events, through) {
    if (!reader?.attached) return;
    const identity = relative(reader.attached,['attached'],origin);
    delete identity.kind;
    return { ...identity, through:Number.isSafeInteger(through) ? through-origin : null,
      events:events.map(row => {
        const e = relative(row,eventFields,origin);
        if (e.kind === 'reading') {
          const p = sent.get(e.sequence);
          if (p) {
            if (!Object.hasOwn(e,'boot')) e.boot = p.boot;
            if (!Object.hasOwn(e,'session')) e.session = p.session;
          }
        }
        return e;
      }) };
  }
  let previous = -Infinity;
  const normalized = windows.map(window => {
    const { B, observedThrough, boundary, settlement, ...rest } = window;
    const end = boundary ?? Infinity;
    const belongs = at => at > previous && at <= end;
    const input = records => records.filter(r => belongs(r.at)).map(r => relative(r,hostFields,origin));
    const w = relative(rest,windowFields,origin);
    if (w.clock) w.clock = relative(w.clock,['offset'],origin);
    w.serial = input(serial);
    w.publications = input(publications);
    w.captures = input(captures);
    w.A = watch(A, A.events.filter(e => belongs(e.applied)), observedThrough);
    if (B) w.B = watch(B,B.events,B.closed?.through);
    previous = end;
    return w;
  });
  // The driver records the claim it ran. The judge compares it with the
  // caller's declaration, so a trace cannot shorten or relabel its own claim.
  return { origin:'linux-monotonic', ...(declared ? { declared } : {}), sizes,
    initial:normalized[0], cycles:normalized.slice(1) };
}

// This only schedules EOF. It makes no decision about provenance, evidence
// or acceptance. Final results always come from unmodified judgeTrial.
export function progress(reader, t0, role, limits, startup = false, floor = -1) {
  if (!reader?.attached) return false;
  let primary = false, count = 0, first, request, answer;
  let needsRound = !startup && role === 'A';
  let last = floor;
  for (const e of reader.events) {
    if (e.applied < t0 || e.received < t0) continue;
    switch (e.kind) {
    case 'stale': case 'interrupt':
      count = 0;
      first = request = answer = undefined;
      if (e.kind === 'stale') needsRound = true;
      break;
    case 'advertise': primary ||= e.primary === true; break;
    case 'discover':
      request = e.admitted && e.committed >= t0 ? e : undefined;
      break;
    case 'resolve':
      if (request && request.id === e.id && e.committed < request.committed+limits.round &&
          (!needsRound || first && request.ordinal > first.ordinal)) answer = e;
      request = undefined;
      break;
    case 'reading':
      if (e.sequence <= last) break;
      last = e.sequence;
      if (!count) {
        first = e;
        needsRound ||= e.committed-reader.attached.attached >= limits.stale;
        if (needsRound) answer = undefined;
      }
      count++;
      break;
    }
    if (count >= limits.readings && answer && (!startup || primary)) return true;
  }
  return false;
}

export function gaps(trace, samples) {
  const attempts = [], orphan = [], unmatchedSamples = [];
  const key = request => request.source+'/'+request.id;
  const counts = new Map();
  for (const s of samples) counts.set(key(s),(counts.get(key(s)) ?? 0)+1);
  for (const w of [trace.initial,...trace.cycles]) {
    const captures = new Map();
    for (const c of w.captures) {
      if (!captures.has(c.id)) captures.set(c.id,[]);
      captures.get(c.id).push(c);
    }
    for (const role of ['A','B']) {
      const events = w[role]?.events ?? [];
      for (const e of events) {
        if (e.kind !== 'discover') continue;
        const wire = captures.get(e.id) ?? [];
        const answers = events.filter(r => r.kind === 'resolve' && r.id === e.id);
        attempts.push({ cycle:w.index, role, ...e, wire, answers,
          observedBySubscriber:counts.get(key({ source:w[role].source, id:e.id })) ?? 0 });
        captures.delete(e.id);
      }
    }
    orphan.push(...[...captures.values()].flat());
  }
  const ids = new Set([...attempts.flatMap(a => a.wire),...orphan].map(key));
  for (const s of samples) if (!ids.has(key(s))) unmatchedSamples.push(s);
  return { attempts, orphan, unmatchedSamples,
    unobserved:attempts.filter(a => a.admitted && !a.observedBySubscriber).map(a => a.id),
    missing:attempts.filter(a => a.admitted && !a.wire.length).map(a => a.id),
    unanswered:attempts.filter(a => a.admitted && !a.answers.length).map(a => a.id) };
}
