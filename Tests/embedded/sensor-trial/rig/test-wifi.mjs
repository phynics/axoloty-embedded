// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The access point cut against a simulated clock and a recorded control. It
// proves the boundaries that the judge reads and that a failed cut restores
// the access point. No network and no device.
import assert from 'node:assert/strict';
import { accessPoint, wifiFault } from './wifi.mjs';
import { limits } from '../verdict.mjs';

for (const fail of [false,true]) {
  let n = 10;
  const calls = [], w = {};
  const env = { now:() => n, log() {}, limits, check() { if (fail && n >= 2300) throw Error('disconnected'); } };
  const router = { pid:100,exitCode:null,signalCode:null };
  const cut = wifiFault(env,w,router,{ audit:() => ({ open:true }) },
    async action => { calls.push(action); n += 500; },async ms => { n += ms; });
  if (fail) await assert.rejects(cut,/disconnected/);
  else {
    assert.equal(await cut,router);
    assert.equal(w.fault,'wifi');
    assert.equal(w.start-w.down,limits.wifiHold+1);
    assert.equal(w.t0-w.start,500);
    assert.equal(w.deadline-w.start,limits.deadline);
  }
  assert.deepEqual(calls,['down','up']);
}
// A down request can fail after taking effect. A failed up must be
// retried, and a failed retry must not cause an unbounded loop.
for (const fail of ['down','up','both-ups']) {
  const calls = [];
  let n = 10;
  const env = { now:() => n, log() {}, limits, check() {} };
  const request = async action => {
    calls.push(action);
    if ((action === fail && calls.length <= 2) || (action === 'up' && fail === 'both-ups'))
      throw Error('control failed');
  };
  await assert.rejects(wifiFault(env,{},{ exitCode:null,signalCode:null },{ audit:() => ({ open:true }) },
    request,async ms => { n += ms; }),/control failed/);
  assert.deepEqual(calls,fail === 'down' ? ['down','up'] : ['down','up','up']);
}
// A stopped router or a closed gate is not an access point cut.
for (const broken of [{ exitCode:1,signalCode:null },{ exitCode:null,signalCode:'SIGTERM' }]) {
  const calls = [];
  await assert.rejects(wifiFault({ now:() => 1, log() {}, limits, check() {} },{},broken,
    { audit:() => ({ open:true }) },async action => { calls.push(action); }),/interrupted/);
  assert.deepEqual(calls,[]);
}
assert.throws(() => accessPoint(''),/AXOLOTY_TRIAL_AP_CONTROL/);
assert.throws(() => accessPoint(undefined),/AXOLOTY_TRIAL_AP_CONTROL/);
console.log('simulated access point boundaries and cleanup passed');
