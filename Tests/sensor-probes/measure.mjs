// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// One boot of the engineering image. Poll windows start at the previous
// poll, task intervals at the previous snapshot, and queue counters cover
// admission through queueAtUs (after teardown on an end record).
const max32 = 0xffff_ffff;
export const natural = n => Number.isSafeInteger(n) && n >= 0;
const counter = n => natural(n) && n < max32;
const minimum = (a,b) => a == null ? b : Math.min(a,b);

function check(ok, message) {
  if (!ok) throw Error(message);
}

function delta(a,b,key) {
  const valid = key.endsWith('RunUs') ? natural : counter;
  return valid(a[key]) && valid(b[key]) && b[key] >= a[key] ? b[key]-a[key] : null;
}

// Never cross registration, an unobserved worker or a changed task ID.
// Runtime is accounted by the kernel on switch-out, not a wall clock.
function activity(a,b,span,summary) {
  if (!a || b.atUs === a.atUs) return null;
  const elapsedUs = b.atUs-a.atUs;
  const sameWorker = b.workerId != null && b.workerId === a.workerId;
  const change = key => key.startsWith('worker') && !sameWorker ? null : delta(a,b,key);
  const interval = span(a.atUs,b.atUs);
  const group = summary[interval.label] ??= {};
  const rates = {};
  for (const key of ['delayReturns','mainReady','workerReady','mainRunUs','workerRunUs','executorSpins']) {
    const n = change(key);
    rates[key] = n === null ? null : n * 1e6 / elapsedUs;
    // Each rate has its own observed duration. Missing worker intervals
    // must neither dilute the worker rate nor remove main-task time.
    if (n === null) continue;
    const stat = group[key] ??= { delta:0, elapsedUs:0 };
    stat.delta += n;
    stat.elapsedUs += elapsedUs;
    stat.perSecond = stat.delta * 1e6 / stat.elapsedUs;
  }
  return { ...interval, elapsedUs, perSecond:rates };
}

function pollWindow(a,b,span) {
  const { polls,firstPollUs,lastPollUs,windowGapUs:gap,windowGapEndUs:end } = b;
  const previous = a?.lastPollUs || firstPollUs;
  check(counter(polls) && polls >= (a?.polls ?? 0) &&
    (polls ? b.servingUs && firstPollUs >= b.servingUs && lastPollUs >= previous &&
      lastPollUs <= (b.exitUs ?? b.atUs) : !firstPollUs && !lastPollUs) &&
    (!a?.polls || a.firstPollUs === firstPollUs) &&
    (polls !== a?.polls || lastPollUs === a.lastPollUs), 'invalid poll sequence');
  const pairs = Math.max(0,polls - Math.max(1,a?.polls ?? 0));
  const old = a?.maxGapUs ?? 0;
  check((pairs > 0 ? gap > 0 && end-gap >= previous && end <= lastPollUs &&
      lastPollUs-previous <= pairs*gap : !gap && !end && lastPollUs === previous) &&
    b.maxGapUs === Math.max(old,gap) &&
    b.maxGapEndUs === (gap > old ? end : a?.maxGapEndUs ?? 0), 'inconsistent poll maxima');
  if (!pairs) return null;
  // Classify the entire range, not just the time the longest call ended.
  return { ...span(previous,lastPollUs), pairs, maxGapUs:gap, maxGapEndUs:end,
    overOneSecond:gap > 1_000_000 };
}

function validate(r,zenoh) {
  const fields = ['sessions','readings','atUs','beginUs','servingUs','firstPollUs','lastPollUs','windowGapUs',
    'windowGapEndUs','queueAtUs','queuePeak','windowQueuePeak','stackRemaining','minimumFreeHeap',
    'freeHeap','largestBlock','reportUs'];
  if (zenoh) fields.push('queueDepth','queueBytes','queueKeyBytes','queueKeyBytesPeak','queueBytesPeak','abandoned');
  if (r.workerId !== null) fields.push('workerId','workerStackRemaining');
  if (r.phase === 'end') fields.push('exitUs','endUs');
  check(fields.every(k => natural(r[k])) && (r.workerId === null || r.workerId > 0),
    'missing or invalid snapshot fields');
  check(zenoh || !('queueDepth' in r || 'executorSpins' in r || 'conversionFailures' in r),
    'unexpected Zenoh fields for MQTT');
  check(r.beginUs <= r.atUs && r.atUs <= r.queueAtUs && r.queuePeak <= 4 &&
    (!r.servingUs || (r.beginUs <= r.servingUs && r.servingUs <= (r.exitUs ?? r.atUs))),
    'invalid snapshot bounds');
  if (r.phase === 'end') {
    check(r.beginUs <= r.exitUs && r.exitUs <= r.atUs && r.atUs <= r.endUs && r.endUs <= r.queueAtUs &&
      (!r.polls || r.lastPollToExitUs === r.exitUs-r.lastPollUs), 'invalid exit bounds');
  } else check(r.phase === 'sample' && r.servingUs && !('exitUs' in r), 'invalid sample');
}

export function measure({ boot, bootUs, rows }, carrier, span) {
  const zenoh = carrier === 'zenoh';
  const keys = ['framesAdmitted','framesDropped','framesOversized'];
  if (zenoh) keys.push('conversionFailures');
  const totals = Object.fromEntries(keys.map(k => [k,0]));
  const sessions = [], pollSummary = Object.create(null);
  const result = { boot, bootUs, samples:rows.length, totals, pollSummary, sessions,
    activitySummary:Object.create(null), queueSummary:Object.create(null) };
  let prior, session, exit;
  check(rows.length, 'no probe snapshots for boot '+boot);
  for (const r of rows) {
    validate(r,zenoh);
    // Metrics are attempted every five readings. A gap can hide a reset
    // of both window maxima even when the lifetime maximum stays unchanged.
    const readings = r.readings - (prior?.readings ?? 0);
    check(readings >= 0 && readings <= 5, 'missing or regressing reading window');
    if (!session || session.id !== r.sessions) {
      check(r.sessions === sessions.length && (!session || session.end) &&
        r.beginUs >= (prior?.queueAtUs ?? bootUs), 'missing or unordered session');
      session = { id:r.sessions, beginUs:r.beginUs, servingUs:r.servingUs, workers:[],
        reconnectUs:r.servingUs && exit != null ? r.servingUs-exit : null, end:null, windows:[] };
      sessions.push(session);
      if (r.servingUs) exit = undefined;
    }
    const a = prior?.sessions === r.sessions ? prior : null;
    check(!session.end && r.beginUs === session.beginUs && r.servingUs === session.servingUs &&
      r.atUs >= (a?.queueAtUs ?? r.beginUs) &&
      r.queuePeak === Math.max(a?.queuePeak ?? 0,r.windowQueuePeak), 'inconsistent session snapshot');
    for (const k of ['stackRemaining','freeHeap','minimumFreeHeap','largestBlock']) {
      result[k] = minimum(result[k],r[k]);
    }
    result.maxReportUs = Math.max(result.maxReportUs ?? 0,r.reportUs);
    if (r.workerId !== null) {
      const worker = session.workers.at(-1);
      if (a?.workerId !== r.workerId) session.workers.push({ id:r.workerId, stackRemaining:r.workerStackRemaining });
      else worker.stackRemaining = minimum(worker.stackRemaining,r.workerStackRemaining);
      result.workerStackRemaining = minimum(result.workerStackRemaining,r.workerStackRemaining);
    }
    const queue = { ...span(a?.queueAtUs ?? r.beginUs,r.queueAtUs), peak:r.windowQueuePeak };
    const counts = result.queueSummary[queue.label] ??= { windows:0, peak:0 };
    counts.windows++;
    counts.peak = Math.max(counts.peak,queue.peak);
    for (const key of keys) {
      const n = totals[key];
      // Unknown is sticky through the boot, even if a later sample looks valid.
      totals[key] = n !== null && counter(r[key]) && n <= r[key] ? r[key] : null;
      queue[key] = totals[key] === null ? null : totals[key]-n;
      counts[key] = counts[key] === null || queue[key] === null ? null : (counts[key] ?? 0)+queue[key];
    }
    if (zenoh) Object.assign(queue, { depth:r.queueDepth, bytes:r.queueBytes, keyBytes:r.queueKeyBytes });
    session.queuePeak = r.queuePeak;
    if (zenoh) Object.assign(session, { queueBytesPeak:r.queueBytesPeak, queueKeyBytesPeak:r.queueKeyBytesPeak });
    result.queuePeak = Math.max(result.queuePeak ?? 0,r.queuePeak);
    const polls = pollWindow(a,r,span);
    if (polls) {
      const group = pollSummary[polls.label] ??= { windows:0, pairs:0, maxGapUs:0 };
      group.windows++;
      group.pairs += polls.pairs;
      group.maxGapUs = Math.max(group.maxGapUs,polls.maxGapUs);
      group.overOneSecond = group.maxGapUs > 1_000_000;
    }
    session.windows.push({ atUs:r.atUs, phase:r.phase, workerId:r.workerId, stackRemaining:r.stackRemaining,
      workerStackRemaining:r.workerStackRemaining ?? null, freeHeap:r.freeHeap,
      minimumFreeHeap:r.minimumFreeHeap, largestBlock:r.largestBlock, reportUs:r.reportUs,
      activity:activity(a,r,span,result.activitySummary), queue, polls });
    if (r.phase === 'end') {
      session.end = { exitUs:r.exitUs, endUs:r.endUs, cleanupUs:r.endUs-r.exitUs,
        lastPollToExitUs:r.polls ? r.lastPollToExitUs : null, abandoned:zenoh ? r.abandoned : null };
      if (r.servingUs) exit = r.exitUs;
    }
    result.throughQueueUs = r.queueAtUs;
    prior = r;
  }
  result.workerStackRemaining ??= null;
  return result;
}
