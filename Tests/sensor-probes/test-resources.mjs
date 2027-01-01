// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
import assert from 'node:assert/strict';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { createHash } from 'node:crypto';
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { test, after } from 'node:test';
import { analyze } from './resources.mjs';
import { measure } from './measure.mjs';

const dir = mkdtempSync(join(tmpdir(),'probe-analysis-'));
after(() => rmSync(dir,{recursive:true,force:true}));
const save = (file,text) => {
  const path = join(dir,file);
  writeFileSync(path,text);
  return path;
};
const fixture = new URL('../embedded/sensor-trial/rig/fixtures/probe-serial.txt',import.meta.url);
const [boot,sample] = readFileSync(fixture,'utf8').trim().split('\n')
  .filter(line => /sensor-node-(boot|probe)"/.test(line)).map(line => JSON.parse(line));
const id = boot.bootHi+'-'+boot.bootLo;
const base = boot.atUs;
const second = 1_000_000;
const log = rows => save('serial',rows.map(r => JSON.stringify(r)).join('\n')+'\n');
const span = (fromUs,toUs) => ({fromUs,toUs,label:'test'});
function snapshot(n) {
  const atUs = base+n*second;
  return { ...sample,atUs,queueAtUs:atUs+2,workerId:4,workerStackRemaining:2000-n,
    delayReturns:n*90,mainReady:n*95,workerReady:n*5,executorSpins:n*3,
    mainRunUs:5e9+n*9000,workerRunUs:n*300,framesAdmitted:n,windowQueuePeak:1,queuePeak:1,
    polls:n,firstPollUs:base+second,lastPollUs:atUs,windowGapUs:n>1?second:0,
    maxGapUs:n>1?second:0,windowGapEndUs:n>1?atUs:0,maxGapEndUs:n>1?base+2*second:0 };
}

test('tracked serial fixture has no poll pair or live worker, and a teardown discard', async () => {
  const { boots:[b] } = await analyze('zenoh',fixture);
  assert.equal(b.workerStackRemaining,null);
  assert.equal(b.largestBlock,90000);
  assert.equal(b.totals.conversionFailures,1);
  assert.equal(b.sessions[0].end.abandoned,1);
  assert.equal(b.sessions[0].end.lastPollToExitUs,null);
  assert.equal(b.sessions[0].windows[1].polls,null);
  assert.equal(b.sessions[0].windows[1].activity.perSecond.workerReady,null);
  await assert.rejects(analyze('mqtt',fixture),/Zenoh fields/);
});

test('CLI keeps missing MQTT drops unknown and omits Zenoh-only measurements', () => {
  const rows = [snapshot(1),snapshot(2)];
  for (const r of rows) {
    for (const key of Object.keys(r))
      if (key.startsWith('queue') && !['queuePeak','queueAtUs'].includes(key)) delete r[key];
    for (const key of ['conversionFailures','executorSpins','abandoned']) delete r[key];
  }
  delete rows[1].framesDropped;
  const cli = fileURLToPath(new URL('./resources.mjs',import.meta.url));
  const run = carrier => spawnSync(process.execPath,[cli,carrier,log([boot,...rows])],{encoding:'utf8'});
  const result = run('mqtt');
  assert.equal(result.status,0,result.stderr);
  const out = JSON.parse(result.stdout);
  assert.equal(out.qualification,false);
  assert.equal(out.queuePeakKind,'successful enqueue');
  assert.equal(out.boots[0].totals.framesDropped,null);
  assert.equal(out.boots[0].totals.conversionFailures,undefined);
  assert.equal(out.boots[0].activitySummary.unlabelled.executorSpins,undefined);
  assert.equal(run('zenoh').status,1);
});

test('rates are per task lifetime, not per poll, and distinct from delays and spins', async () => {
  const rows = [1,2,3,4,5].map(snapshot);
  rows[2].workerId = 5;
  rows[3].workerId = null;
  delete rows[3].workerStackRemaining;
  rows[4].mainReady = 0xffff_ffff;
  const windows = save('windows',JSON.stringify([{ boot:id,fromUs:base,toUs:base+2*second+1,label:'idle' }]));
  const { boots:[b] } = await analyze('zenoh',log([boot,...rows]),windows);
  const w = b.sessions[0].windows;
  assert.equal(w[0].activity,null);
  assert.deepEqual(w[1].activity.perSecond,{ delayReturns:90,mainReady:95,workerReady:5,
    executorSpins:3,mainRunUs:9000,workerRunUs:300 });
  assert.equal(w[1].queue.label,'mixed'); // the queue snapshot is later
  assert.equal(w[1].activity.label,'idle');
  assert.equal(b.pollSummary.idle.overOneSecond,false);
  assert.equal(b.pollSummary.mixed.pairs,3);
  assert.equal(w[4].activity.perSecond.mainReady,null);
  for (const row of w.slice(2)) assert.equal(row.activity.perSecond.workerRunUs,null);
  assert.deepEqual(b.sessions[0].workers.map(r => r.stackRemaining),[1998,1997,1995]);
  assert.equal(b.workerStackRemaining,1995);
  assert.equal(b.activitySummary.idle.workerRunUs.perSecond,300);
  assert.equal(b.activitySummary.mixed.workerRunUs,undefined);
  assert.equal(b.activitySummary.mixed.mainRunUs.elapsedUs,3*second);
  assert.equal(b.queueSummary.mixed.framesAdmitted,4);
  assert.equal(b.sessions[0].end,null);
});

test('loss uncertainty persists until reboot and never transfers to another boot', async () => {
  const rows = [1,2,3].map(snapshot);
  rows[1].framesDropped = 0xffff_ffff;
  delete rows[1].conversionFailures;
  rows[0].framesOversized = 1;
  const { boots:[a,b] } = await analyze('zenoh',log([boot,...rows,{ ...boot,bootLo:1 },snapshot(1)]));
  assert.deepEqual(a.totals,{ framesAdmitted:3,framesDropped:null,framesOversized:null,conversionFailures:null });
  assert.equal(a.sessions[0].windows[2].queue.framesDropped,null);
  assert.equal(b.totals.framesDropped,0);
});

test('exit, failed bring-up, re-announcement and new worker have separate boundaries', async () => {
  const end = { ...snapshot(2),phase:'end',lastPollToExitUs:200,
    exitUs:base+2*second+200,atUs:base+2*second+300,endUs:base+2*second+500,queueAtUs:base+2*second+600 };
  const failed = { ...sample,sessions:1,servingUs:0,phase:'end',beginUs:base+3*second,
    exitUs:base+4*second,atUs:base+4*second+1,endUs:base+4*second+2,queueAtUs:base+4*second+3,
    queuePeak:0,windowQueuePeak:0 };
  const again = { ...snapshot(1),sessions:2,beginUs:base+5*second,servingUs:base+6*second,
    atUs:base+8*second,queueAtUs:base+8*second+1,firstPollUs:base+7*second,lastPollUs:base+7*second,
    framesAdmitted:3 };
  const { boots:[b] } = await analyze('zenoh',log([boot,snapshot(1),end,failed,again]));
  assert.equal(b.sessions[0].end.lastPollToExitUs,200);
  assert.equal(b.sessions[0].end.cleanupUs,300);
  assert.equal(b.sessions[1].end.lastPollToExitUs,null);
  assert.equal(b.sessions[2].reconnectUs,4*second-200);
  const w = b.sessions[2].windows[0];
  assert.equal(w.polls,null);
  assert.equal(w.activity,null);
  assert.equal(w.queue.framesAdmitted,1);
  assert.equal(b.totals.framesAdmitted,3);
});

function journal(fault,echoCount = 2) {
  const data = [];
  const emit = (type,record) => data.push({type,record});
  const probe = row => emit('probe',{ ...row,boot:id });
  emit('serial',{ ...boot,boot:id });
  for (let n=0; n<echoCount; ++n)
    probe({event:'sensor-pong',sentAt:10000+n*1000,at:10002+n*1000,deviceUs:base+n*second});
  emit('input',{ line:JSON.stringify(snapshot(1)) }); // raw duplicate
  for (let n=1; n<=8; ++n) probe(snapshot(n));
  const cut = { index:1,stop:12500,down:12600,start:15500,t0:15900 };
  if (fault === 'router') emit('released',{ ...cut,release:16000 });
  else emit('wifi-up',cut);
  const events = data.map(r => JSON.stringify(r)).join('\n')+'\n';
  save('events.ndjson',events);
  save('report.json',JSON.stringify({ declared:{fault,cycles:1},ok:true,
    eventsSHA256:createHash('sha256').update(events).digest('hex') }));
}

for (const fault of ['router','wifi']) test(fault+' journal uses full windows and the clock envelope', async () => {
  journal(fault);
  const { boots:[b] } = await analyze('trial',dir);
  assert.equal(b.samples,8);
  const p = b.sessions[0].windows.map(w => w.polls);
  assert.deepEqual(p.map(row => row?.label),[undefined,'healthy','mixed','fault','fault','mixed',
    fault === 'wifi' ? 'recovered':'mixed','recovered']);
  assert.ok(p[1].hostStartUs.lo < 11000000 && p[1].hostStartUs.hi > 11000000);
  journal(fault,1);
  const unaligned = await analyze('trial',dir);
  assert.equal(unaligned.boots[0].pollSummary.unaligned.pairs,7);
  save('events.ndjson',readFileSync(join(dir,'events.ndjson'),'utf8')+'{}\n');
  await assert.rejects(analyze('trial',dir),/SHA-256/);
});

test('broken provenance, mixed sessions and impossible maxima fail explicitly', async () => {
  for (const rows of [[sample],[boot,boot,sample],[boot,{...sample,sessions:1}],
    [boot,snapshot(1),{ ...snapshot(2),windowGapUs:999999 }],
    [boot,snapshot(1),{ ...snapshot(2),queuePeak:5 }], [boot,{ ...sample,readings:10 }]]) {
    await assert.rejects(analyze('zenoh',log(rows)));
  }
  await assert.rejects(analyze('zenoh',save('broken','{"event":"sensor-node-probe"')),/invalid JSON/);
});

// check.sh also supplies the first session of each real C scenario. The
// C unit harness enters directly at session begin and has no boot record.
for (const carrier of process.argv.slice(2)) test(carrier+' probe under concurrent drain or overflow', () => {
  const rows = readFileSync(carrier+'.log','utf8').split('\n').filter(line => line.startsWith('{'))
    .map(line => JSON.parse(line)).filter(r => r.event === 'sensor-node-probe' && r.sessions === 0);
  const b = measure({ boot:'fixture',bootUs:0,rows },carrier,span);
  const s = b.sessions[0];
  assert.equal(b.workerStackRemaining,820);
  assert.equal(b.pollSummary.test.maxGapUs,1200001);
  assert.equal(b.pollSummary.test.overOneSecond,true);
  assert.equal(s.end.lastPollToExitUs,3000001);
  assert.equal(b.queuePeak,4);
  assert.equal(b.totals.framesDropped,carrier === 'mqtt' ? 1 : 2);
  assert.equal(s.end.abandoned,carrier === 'mqtt' ? null : 1);
  assert.equal(s.queueBytesPeak,carrier === 'mqtt' ? undefined : 10);
  assert.equal(s.windows.at(-1).activity.perSecond.executorSpins,carrier === 'mqtt' ? null : 0);
});
