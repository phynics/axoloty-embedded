// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Serial adapter for the AXOLOTY_SENSOR_PROBES image of the sensor node. It
// turns the probe records into the sender rows of the trial trace and aligns
// the device clock with the host clock through USB challenges.
// All input times are absolute *floored* CLOCK_MONOTONIC milliseconds.
import { randomBytes } from 'node:crypto';

const nat = n => Number.isSafeInteger(n) && n >= 0;
const u32 = n => nat(n) && n <= 0xffff_ffff;
const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/;
const tag = r => u32(r.bootHi) && u32(r.bootLo) ? r.bootHi + '-' + r.bootLo : null;
const driftPPM = 1000; // declared relative rate assumption, host us per device second

// USB cannot report a challenge before it was written, or timestamp it after
// the response reached the host. Include the host's full millisecond bin.
// Work in integer microseconds. Two extra us cover device timer quantization
// at both endpoints. No symmetry assumption and no observer times.
export function deviceInterval(stamp, echoes) {
  if (!nat(stamp) || !Array.isArray(echoes) || echoes.length < 2 ||
      !echoes.every(e => e?.event === 'sensor-pong' && e.boot && e.boot === echoes[0].boot &&
        nat(e.sentAt) && nat(e.at) && e.sentAt <= e.at && nat(e.deviceUs))) return null;
  return bounds(stamp, echoes);
}

function bounds(stamp, echoes) {
  let lo = -Infinity, hi = Infinity;
  for (const e of echoes) {
    const delta = stamp - e.deviceUs;
    const margin = 2 + Math.ceil(Math.abs(delta) / (1e6 / driftPPM));
    lo = Math.max(lo, e.sentAt * 1000 + delta - margin);
    hi = Math.min(hi, (e.at + 1) * 1000 + delta + margin);
  }
  if (!Number.isSafeInteger(lo) || !Number.isSafeInteger(hi) || lo >= hi) return null;
  return { lo, hi }; // host interval [lo, hi)
}

export function createSensor({ emit, firstToken = randomBytes(4).readUInt32BE() }) {
  const pending = new Map(), epochs = [], errors = [];
  let epoch, session, sample, ending, expectedSession = 0, sequence = 0, lastAt = -1;
  if (!u32(firstToken)) throw new RangeError('invalid firstToken');
  let token = firstToken, count = 0;
  const probe = r => emit('probe', r);
  function invalid(at, reason) {
    errors.push(at);
    probe({ event: 'sensor-error', at, boot: epoch?.boot, reason });
  }

  function ping(at) {
    if (!nat(at) || ++count > 2 ** 32) throw new RangeError('invalid ping time or exhausted tokens');
    const id = (token++ >>> 0).toString(16).padStart(8, '0');
    pending.set(id, { sentAt: at, epoch });
    probe({ event: 'sensor-ping', token: id, sentAt: at, at, boot: epoch?.boot });
    return '?' + id + '\n';
  }

  function line(text, at) {
    if (!nat(at)) throw new RangeError('invalid serial arrival');
    if (at < lastAt) return invalid(at, 'serial time regressed');
    lastAt = at;
    const raw = text.trim();
    if (raw.startsWith('!')) {
      const match = /^!([0-9a-f]{8}),([0-9]{1,16})$/.exec(raw);
      const req = match && pending.get(match[1]);
      const deviceUs = Number(match?.[2]);
      if (!epoch || !req || req.epoch !== epoch || req.sentAt > at || !nat(deviceUs)) {
        return invalid(at, 'malformed, unmatched or cross-boot pong');
      }
      pending.delete(match[1]);
      const echo = { event: 'sensor-pong', boot: epoch.boot, token: match[1], sentAt: req.sentAt, deviceUs, at };
      probe({ ...echo });
      if (deviceUs <= (epoch.echoes.at(-1)?.deviceUs ?? epoch.bootUs)) return invalid(at, 'pong time regressed');
      epoch.echoes.push({ ...echo });
      return;
    }
    if (!raw.includes('sensor-node-')) return;
    let r;
    try { r = JSON.parse(raw); } catch { return invalid(at, 'malformed sensor JSON'); }
    if (r?.event === 'sensor-node-boot') {
      const boot = tag(r);
      if (!boot || epochs.some(e => e.boot === boot) || !u32(r.resetReason) || !nat(r.atUs) ||
          !uuid.test(r.source) || !uuid.test(r.objectId) ||
          ![r.coreType, r.objectType, r.channel].every(v => typeof v === 'string' && v.length)) {
        return invalid(at, 'invalid or reused boot identity');
      }
      const { source, objectId, coreType, objectType, channel } = r;
      epoch = { at, boot, bootUs: r.atUs, identity: { source, objectId, coreType, objectType, channel },
        echoes: [], sends: [] };
      epochs.push(epoch);
      pending.clear();
      session = sample = ending = undefined;
      expectedSession = sequence = 0;
      emit('serial', { ...r, at, kind: 'boot', boot, reason: r.resetReason === 1 ? 'POWERON' : 'ESP_RESET_' + r.resetReason });
      return;
    }
    if (!epoch) return invalid(at, 'sensor event before boot');
    const { boot, identity } = epoch;
    const id = boot + '/' + expectedSession;
    const record = { ...r, at, boot, session: id };
    const serial = (kind, extra) => emit('serial', { ...record, kind, ...extra });
    const problem = reason => { probe(record); invalid(at, reason); };
    if (sample && r.event !== 'sensor-node-metrics') {
      invalid(at, 'missing stock metrics');
      sample = undefined;
    }
    if (ending && r.event !== 'sensor-node-session-ended') {
      invalid(at, 'missing session end');
      ending = undefined;
    }
    switch (r.event) {
      case 'sensor-node-advertised':
        if (session || r.sessions !== expectedSession || !nat(r.servingUs)) return problem('invalid announcement');
        session = id;
        return serial('announced');
      case 'sensor-node-probe':
        if (r.sessions !== expectedSession || r.readings !== sequence || !nat(r.atUs) ||
            !nat(r.servingUs) || (!!session !== !!r.servingUs)) return problem('unmatched sensor probe');
        if (r.phase === 'sample' && session) sample = r;
        else if (r.phase === 'end') ending = r;
        else return problem('invalid sensor snapshot');
        probe(record);
        return;
      case 'sensor-node-metrics': {
        const s = sample;
        sample = undefined;
        if (!session || !s || !['sessions', 'readings', 'freeHeap', 'minimumFreeHeap', 'stackRemaining']
            .every(k => nat(r[k]) && r[k] === s[k])) return problem('metrics/probe mismatch');
        // The stock drop/oversize reads occur after the task snapshot and
        // may legitimately be larger. Leave missing diagnostics unknown.
        const conversionFailures = u32(s.conversionFailures) ? s.conversionFailures : null;
        serial('metrics', { conversionFailures, queueAtUs: s.queueAtUs, atUs: s.atUs });
        if (!u32(s.framesDropped) || !u32(s.framesOversized) ||
            !(r.framesDropped >= s.framesDropped && r.framesOversized >= s.framesOversized)) {
          invalid(at, 'missing or decreasing carrier counts');
        }
        return;
      }
      case 'sensor-node-session-ended':
        if (!ending || (r.stage === 'serving') !== !!session) return problem('unmatched session end');
        if (session) serial('ended', { exitUs: ending.exitUs, endUs: ending.endUs });
        else probe(record); // bring-up never announced a serving session
        session = ending = undefined;
        expectedSession++;
        return;
      case 'sensor-node-queue-full':
        if (!session) return problem('unattributed queue report');
        return serial('queue-full');
      case 'sensor-node-reading':
      case 'sensor-node-publish': {
        const reading = r.event === 'sensor-node-reading';
        if (r.sessions !== expectedSession || ![0, 1].includes(r.calls) ||
            (r.calls === 1 && (!nat(r.sendUs) || !nat(r.returnUs) || r.returnUs < r.sendUs ||
              ![0, 1].includes(r.accepted) || !nat(r.keyBytes) || !nat(r.payloadBytes))) ||
            (!reading && (r.calls !== 1 || r.operation !== (session ? 'resolve' : 'advertise')))) {
          return problem('invalid synchronous call');
        }
        const blockedUs = r.calls ? r.returnUs - r.sendUs : null;
        const call = { ...record, blockedUs, overOneSecond: blockedUs > 1_000_000 };
        if (!reading) return probe(call);
        if (!session || tag(r) !== boot || !u32(r.sequence) || !u32(r.value) ||
            !nat(r.readingStartUs) || !r.readingStartUs || (r.calls && r.readingStartUs > r.sendUs) ||
            r.status !== (r.calls && r.accepted ? 'sent' : 'failed')) return problem('invalid reading provenance');
        if (r.sequence !== sequence + 1) invalid(at, 'missing or repeated reading');
        sequence = r.sequence;
        const attempt = { ...call, ...identity, deviceAt: r.calls ? Math.floor(r.sendUs / 1000) : null };
        probe({ ...attempt });
        if (r.status === 'sent') {
          epoch.sends.push({ at, deviceUs: r.sendUs, sequence });
          emit('publications', { ...attempt });
        }
        return;
      }
      default: return problem('unexpected sensor event');
    }
  }

  // Return a common envelope for every successful ledger entry in this
  // arrival window, including any still pending from an earlier session.
  function clock(startMs, endMs) {
    const evidence = { event: 'sensor-alignment', startMs, endMs, driftPPM, at: endMs };
    function unavailable(reason) { probe({ ...evidence, reason, clock: null }); return null; }
    if (!nat(startMs) || !nat(endMs) || endMs < startMs) return unavailable('invalid window');
    const e = epochs.findLast(b => b.at <= endMs);
    if (!e || (e.at > startMs && e !== epochs[0])) return unavailable('missing or ambiguous boot');
    evidence.boot = e.boot;
    if (errors.some(t => t >= e.at && t <= endMs)) return unavailable('serial integrity error');
    const inside = r => r.at >= startMs && r.at <= endMs;
    const echoes = e.echoes.filter(inside);
    const sends = e.sends.filter(inside);
    Object.assign(evidence, { replies: echoes.length, sends: sends.length });
    if (echoes.length < 2 || !sends.length) return unavailable('insufficient two-way or sender evidence');
    for (const echo of echoes) {
      if (!bounds(echo.deviceUs, echoes)) return unavailable('inconsistent clock evidence');
    }
    let minOffset = Infinity, maxOffset = -Infinity;
    const intervals = [];
    for (const s of sends) {
      const b = bounds(s.deviceUs, echoes);
      if (!b) return unavailable('inconsistent sender alignment');
      const deviceAt = Math.floor(s.deviceUs / 1000);
      const lower = Math.floor(b.lo / 1000) - deviceAt;
      const upper = Math.floor((b.hi - 1) / 1000) - deviceAt;
      minOffset = Math.min(minOffset, lower);
      maxOffset = Math.max(maxOffset, upper);
      intervals.push({ sequence: s.sequence, deviceUs: s.deviceUs, lower, upper });
    }
    const offset = Math.floor((minOffset + maxOffset) / 2);
    const clock = { offset, uncertainty: Math.max(offset - minOffset, maxOffset - offset) };
    probe({ ...evidence, intervals, clock });
    return clock;
  }
  return { line, ping, clock };
}
