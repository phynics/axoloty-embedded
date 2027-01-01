// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The trace assembly, the progress scheduler and the serial filter, against
// every control of the judge. No tool and no device.
import assert from 'node:assert/strict';
import { assemble, progress, gaps } from './trace.mjs';
import { settlement } from './trial.mjs';
import { receive } from './tty.mjs';
import { generate, controls } from '../controls.mjs';
import { judgeTrial, limits } from '../verdict.mjs';
import { captureFixture } from '../fixture.mjs';

function live(trace) {
  const origin = 520001023;
  const shift = (obj,keys) => {
    const copy = { ...obj };
    for (const key of keys) if (Number.isSafeInteger(copy[key])) copy[key] += origin;
    return copy;
  };
  function reader(r) {
    const { events, through, ...identity } = r;
    return { attached:shift(identity,['attached']), closed:{ through:through+origin },
      events:events.map(e => {
        const row = shift(e,['received','committed','applied','arrival']);
        delete row.boot;
        delete row.session;
        return row;
      }) };
  }
  const data = { origin, sizes:trace.sizes, A:reader(trace.initial.A), windows:[],
    captures:[], serial:[], publications:[] };
  for (const w of [trace.initial,...trace.cycles]) {
    const { serial, captures, publications, A, B, clock, ...rest } = w;
    const boundary = origin+(w.index ? w.t0+limits.settle : w.end);
    if (w.index) data.A.events.push(...reader(A).events);
    data.windows.push({ ...shift(rest,['stop','down','start','t0','release','settled','end']),
      B:B && reader(B), clock:shift(clock,['offset']), boundary, observedThrough:A.through+origin });
    for (const p of publications) data.publications.push(shift({ ...p,at:p.arrival },['at','arrival']));
    for (const r of serial) data.serial.push(shift(r,['at']));
    for (const c of captures) data.captures.push(shift(c,['at','arrival']));
  }
  return data;
}

let reassembled = 0;
for (const control of controls()) {
  const original = await captureFixture(generate(control));
  const baseline = judgeTrial(original);
  assert.equal(baseline.passed,control.expected.passed,control.name);
  if (!baseline.passed) {
    assert.equal(baseline.reason,control.expected.reason,control.name);
    assert.equal(baseline.cycle,control.expected.cycle,control.name);
    assert.equal(baseline.observer,control.expected.observer,control.name);
  }
  // A's identity is supplied once by the only process. The fixture's
  // four deliberate midstream changes cannot arise from that input.
  if (control.name.startsWith('replace-A-') || control.name === 'identity') continue;
  const d = live(original);
  const t = assemble(d);
  assert.deepEqual(judgeTrial(t),baseline,control.name);
  reassembled++;
  if (control.name === 'baseline') {
    assert.ok(progress(d.A,d.origin,'A',limits,true));
    const w = d.windows[1];
    assert.ok(progress(d.A,w.t0,'A',limits));
    assert.ok(progress(w.B,w.t0,'B',limits));
    assert.equal(gaps(t,[]).missing.length,0);
    assert.deepEqual(gaps(t,d.captures).unobserved,[]);
    const [first,...rest] = d.captures;
    assert.deepEqual(gaps(t,rest).unobserved,[first.id]);
    const wrong = { ...first,source:'wrong' };
    const report = gaps(t,[wrong,...rest]);
    assert.deepEqual(report.unobserved,[first.id]);
    assert.deepEqual(report.unmatchedSamples,[wrong]);
    for (const field of ['earliestRestoration','latestRestoration','deadline']) {
      w[field] = d.origin+123;
      assert.equal(assemble(d).cycles[0][field],123);
    }
    d.captures.shift();
    assert.equal(gaps(assemble(d),[]).missing.length,1);
    d.publications.shift();
    assert.equal(assemble(d).initial.A.events.find(e => e.kind==='reading').boot,undefined);
    d.windows[0].clock = null;
    assert.equal(judgeTrial(assemble(d)).reason,'clock alignment');
  }
}
const w = { B:{ exit:100,closed:{ residual:0 } },boundary:300 };
settlement(w,[{ at:100,queueDepth:0 }],[{ at:200,pendingRequests:0 }]);
assert.equal(w.residual,undefined);
settlement(w,[{ at:240,queueDepth:1 }],[{ at:200,pendingRequests:0 }]);
assert.equal(w.residual,1);
assert.equal(w.settled,240);
const records = [], lines = [];
for (const line of ['I wifi: unrelated','{"event":"sensor-node-queue-full"}','!01020304,10000'])
  receive(line,1,{ line:r=>lines.push(r) },(type,r)=>records.push(r));
assert.equal(records.length,2);
assert.equal(lines.length,2);
console.log(controls().length,'controls;',reassembled,'through absolute live assembly');
