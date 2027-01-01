// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The recovery trial of docs/sensor-trial.md: one persistent observer A, one
// fresh observer B per cycle, and one fault per cycle. The fault is a router
// outage or an access point cut, as the caller declares.
import { makeGate, launch, outage } from './network.mjs';
import { wifiFault } from './wifi.mjs';
import { supervisor } from './children.mjs';
import { assemble, progress } from './trace.mjs';

export function settlement(w, samples, resources) {
  const afterClose = s => s.at > w.B.exit && s.at <= w.boundary;
  const a = resources.findLast(afterClose);
  const q = samples.findLast(afterClose);
  const counts = [a?.pendingRequests, w.B.closed?.residual, q?.queueDepth];
  w.settlement = { A:a, sensor:q, B:w.B.closed, exit:w.B.exit };
  if (counts.every(v => Number.isSafeInteger(v) && v >= 0)) {
    w.settled = Math.max(q.at,a.at,w.B.exit);
    w.residual = counts.reduce((n,v) => n+v);
  }
}

// Each trace is a prefix of the same run. No synthetic cycles, repairs, or
// retries. Independent inputs keep flowing even after an observation miss.
export async function runTrial(options) {
  const { now, log, limits, createSensor, cycles, sizes, judgeTrial, checkpoint, interrupted } = options;
  // The declared claim. The judge refuses a trace whose windows differ from it.
  const fault = options.fault ?? 'router';
  const declared = { fault, cycles };
  const problems = [], samples = [], subscriber = [];
  const A = { events:[], resources:[] };
  const origin = now();
  const initial = { index:0, t0:origin };
  const data = { origin, declared, A, windows:[initial], serial:[], publications:[], captures:[], sizes };
  let gate, router, audit, closeTTY, persistent, fatal;
  const problem = reason => {
    if (!problems.includes(reason)) { problems.push(reason); log('problem',{ reason }); }
  };
  const abort = reason => { fatal ??= reason; problem(reason); };
  function check() {
    const signal = interrupted();
    if (signal) abort(signal);
    if (fatal) throw Error(fatal);
  }
  function capture(record) {
    log('capture',record);
    data.captures.push(record);
  }
  const env = { ...options, check, fault:abort, capture };
  Object.assign(env,supervisor(env));
  const { wait, start, stop } = env;
  const sensor = createSensor({ emit(name,row) {
    log(name,row);
    if (name === 'probe') {
      if (row.event === 'sensor-error') problem('sensor: '+row.reason);
      if (row.event === 'sensor-node-probe' && row.phase === 'sample') samples.push(row);
    } else {
      if (!Number.isSafeInteger(row.at)) abort(name+' timestamp');
      data[name].push(row);
    }
  } });
  function observe(role, reader, index) {
    return start(role,options.observer,[role,gate.endpoints[role]], (line,arrival) => {
      const row = JSON.parse(line);
      log('observer',{ role,index,arrival,row });
      if (reader.closed) return abort(role+' after close');
      if (row.kind === 'attached') {
        if (reader.attached) abort(role+' second attachment');
        else reader.attached = row;
      } else if (row.kind === 'closed') reader.closed = row;
      else if (row.kind === 'resources') reader.resources.push(row);
      else {
        if (!Number.isSafeInteger(row.applied)) problem(role+' invalid application time');
        reader.events.push({ ...row, arrival });
      }
    });
  }
  function auditPeer(index) {
    const peer = start('subscriber',options.helper,
      ['tcp/127.0.0.1:'+options.port,'axoloty/1/axoloty-embedded/**'], (line,arrival) => {
        log('sample',{ index,line,arrival });
        if (line === 'ready') peer.ready = true;
        else {
          const m = /^rx axoloty\/1\/axoloty-embedded\/DSC\/([^/]+)\/([^ ]+) /.exec(line);
          if (m) subscriber.push({ source:m[1],id:m[2],arrival,index });
        }
      });
    return peer;
  }
  async function until(end, predicate = () => false) {
    await wait(() => now() >= end || predicate(),Math.max(1,end-now())+1000,'window');
  }
  function seal(w, startMs, end) {
    check();
    if (!A.attached || A.closed || persistent.exitCode !== null || persistent.signalCode !== null || now() <= end)
      throw Error('A continuity');
    w.observedThrough = w.boundary = end;
    if (!w.index) w.end = end;
    w.clock = sensor.clock(startMs,end);
    if (w.index) settlement(w,samples,A.resources);
    log('boundary',{ index:w.index, end, checkedAt:now(), pid:persistent.pid, clock:w.clock,
      settlement:w.settlement, residual:w.residual });
    const trace = assemble(data);
    const verdict = judgeTrial(trace,declared);
    checkpoint(trace,verdict,w.index);
    return verdict.passed || (verdict.reason === 'incomplete series' && verdict.cycles.length === w.index);
  }
  async function series() {
    log('origin',{ origin,cycles,fault,sizes });
    gate = await makeGate(env);
    router = await launch(env);
    log('initial-release',gate.release());
    audit = auditPeer(0);
    await wait(() => audit.ready,12000,'initial subscriber');
    persistent = observe('A',A,0);
    await wait(() => A.attached,20000,'observer A');
    closeTTY = await options.boot({ sensor, booted:() => data.serial.some(r => r.kind === 'boot'),
      now,log,check,fault:abort });
    const startupDeadline = now()+limits.deadline;
    await until(startupDeadline,() => progress(A,origin,'A',limits,true));
    // Strictly contain the qualifying application and allow its independent
    // serial sender row to arrive. Do not move the original deadline.
    const initialEnd = Math.min(startupDeadline,now()+101);
    await until(initialEnd+100);
    if (!seal(initial,origin,initialEnd)) return;
    let previous = initialEnd;
    for (let index=1; index<=cycles; index++) {
      // Keep the A stream open through the inter-window wait. Do not
      // substitute a sample already counted in the preceding window.
      const preCut = () => data.serial.some(s => s.kind === 'metrics' && s.at > previous);
      await until(now()+40000,preCut);
      // The router and the subscriber stay up through an access point cut.
      if (fault === 'wifi') { if (!preCut()) throw Error('no pre-cut metrics'); }
      else await stop(audit);
      check();
      await until(now()+2);
      const w = { index };
      data.windows.push(w);
      const before = A.events.length;
      router = fault === 'wifi' ? await wifiFault(env,w,router,gate,options.accessPoint)
        : await outage(env,w,router,gate);
      const B = w.B = { events:[],resources:[] };
      const late = observe('B',B,index);
      if (fault !== 'wifi') audit = auditPeer(index);
      const floor = A.events.findLast(e => e.kind === 'reading' && e.received < w.t0)?.sequence ?? -1;
      // An access point cut is judged from the start of the restoration.
      const deadline = w.deadline ?? w.t0+limits.deadline;
      await until(deadline,() => {
        const current = { attached:A.attached, events:A.events.slice(before) };
        return progress(B,w.t0,'B',limits,false,floor) && progress(current,w.t0,'A',limits,false,floor);
      });
      log('close-B',{ index, deadline });
      await stop(late);
      B.exit = late.finished;
      if (!B.closed) problem('missing B close '+index);
      const end = w.t0+limits.settle;
      await until(end+100);
      if (!audit.ready) problem('missing subscriber readiness '+index);
      if (!seal(w,previous+1,end) || problems.length) return;
      previous = end;
    }
  }
  try { await series(); check(); }
  catch (e) { problem(e.message); }
  finally {
    try { closeTTY?.(); } catch { problem('tty close'); }
    if (persistent) {
      try { await stop(persistent); } catch { problem('A close'); }
      if (!Number.isSafeInteger(A.closed?.through) || A.closed.through < data.windows.at(-1).observedThrough)
        problem('A close evidence');
      if (A.closed?.residual !== 0) problem('A final residual');
    }
    await env.cleanup();
    await gate?.close();
    if (interrupted()) problem(interrupted());
  }
  return { data, subscriber, problems };
}
