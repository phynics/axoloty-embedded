// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The host rehearsal of the recovery trial: one cycle on loopback only. The
// trial driver, both observers, zenohd 1.10.2, the gate, the tap, the serial
// decoder and the judge are the real ones. The device is synthetic: the line
// client publishes its frames, and this file writes its serial records. The
// result is no device evidence.
//
//   AXOLOTY_TRIAL_TOOLS=<tools.json from prepare.sh> node rehearse.mjs
//
// It takes about three minutes: the windows keep their real lengths.
import { runTrial } from './trial.mjs';
import { receive } from './tty.mjs';
import { gaps, assemble } from './trace.mjs';
import { bind } from './network.mjs';
import { createSensor } from './serial.mjs';
import { hosts, sensor, judgeTrial, limits } from '../verdict.mjs';
import { hostMilliseconds as now } from '../capture.mjs';
import fs from 'node:fs';
import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { once } from 'node:events';
import assert from 'node:assert/strict';
const tools = JSON.parse(fs.readFileSync(process.env.AXOLOTY_TRIAL_TOOLS,'utf8'));
const declared = { fault:'router', cycles:1 };
// The event notes are printed only when the rehearsal fails.
const notes = [];
const note = (...values) => notes.push(values);
process.on('exit',code => { if (code) for (const values of notes) console.error(...values); });
const s = await bind('127.0.0.1',0,c=>c.destroy());
const port = s.address().port;
await new Promise(r => s.close(r));
let adapter, endpoint, p, interval, ping, session = 0, sequence = 0, start;
const helpers = [];
const tag = { bootHi:1,bootLo:2 };
const stamp = () => (now()-start)*1000;
const text = s => [96+s.length,...Buffer.from(s)];
const num = n => n < 24 ? [n] : [24,n];
function body(n) {
  return Buffer.from([161,...text('object'),n ? 166 : 164,
    ...text('coreType'),...text(sensor.coreType),...text('objectId'),216,37,80,
    ...Buffer.from(sensor.objectId.replaceAll('-',''),'hex'),...text('objectType'),...text(sensor.objectType),
    ...text('name'),...text('loopback'),...(n ? [...text('sequence'),...num(n),...text('value'),...num(n%100)] : [])]).toString('hex');
}
const emit = (event, fields) => receive(JSON.stringify({ event:'sensor-node-'+event,...fields }),now(),adapter,log);
function sample(end = false) {
  const fields = { sessions:session, readings:sequence, freeHeap:260000,minimumFreeHeap:250000,
    stackRemaining:6500, framesDropped:0,framesOversized:0 };
  emit('probe',{ ...fields,phase:end?'end':'sample', servingUs:1,atUs:stamp(),queueDepth:0,conversionFailures:0 });
  if (end) emit('session-ended',{ stage:'serving' });
  else emit('metrics',fields);
}
function connect() {
  const child = p = spawn(tools.subscriber,[endpoint,'axoloty/1/axoloty-embedded/DSC/**'],{stdio:['pipe','pipe','inherit']});
  helpers.push(once(child,'close'));
  function put(suffix,n) {
    if (!child.stdin.writable) return;
    // The firmware labels its CBOR. The observers refuse an unlabeled sample.
    child.stdin.write('put-cbor axoloty/1/axoloty-embedded/'+suffix+' '+body(n)+'\n');
  }
  function reading() {
    const sendUs = stamp();
    const n = ++sequence;
    emit('reading',{ ...tag, calls:1,accepted:1,status:'sent',sequence:n,value:n%100,sessions:session,
      readingStartUs:sendUs,sendUs,returnUs:sendUs,keyBytes:90,payloadBytes:125 });
    setTimeout(() => put('CHN:sensor-readings/'+sensor.source,n),12);
  }
  createInterface({input:p.stdout}).on('line',line => {
    if (line === 'ready') {
      setTimeout(() => {
        put('ADV:CoatyObject/'+sensor.source);
        emit('advertised',{ sessions:session,servingUs:stamp() });
        interval = setInterval(() => { reading(); setTimeout(sample,100); },1800);
      },400);
    } else if (line.startsWith('rx ')) put('RSV/'+sensor.source+'/'+line.split(' ')[1].split('/').at(-1));
  });
}
function log(type,r) {
  if (type === 'endpoints') endpoint = r.sensor;
  if (type === 'stop') {
    clearInterval(interval);
    p.stdin.end();
    sample(true);
    session++;
  }
  if (type === 'released') connect();
  if (['problem','stderr','capture','released','close-B'].includes(type) ||
      type === 'observer' && !['resources','reading'].includes(r.row.kind)) note(type,r);
  if (type === 'relay' && r.hex?.includes('4453432f')) note('outgoing',r.hex);
}
const result = await runTrial({ now, log, hosts, limits, judgeTrial, createSensor, ...declared,
  sizes:limits.sizes, router:tools.zenohd, observer:tools.observer, helper:tools.subscriber,
  port, boardHost:'127.0.0.1', boardPort:0, interrupted:() => null,
  checkpoint:(t,v) => note('checkpoint',v,t.initial.clock),
  boot({sensor:decoder}) {
    adapter = decoder; start = now()-10;
    emit('boot',{ ...tag,...sensor,channel:'sensor-readings',resetReason:1,atUs:stamp() });
    ping = setInterval(() => {
      const line = '!'+adapter.ping(now()).slice(1,9)+','+stamp();
      receive(line,now(),adapter,log);
    },500);
    connect();
    return () => { clearInterval(interval); clearInterval(ping); p.stdin.end(); };
  },
});
await Promise.all(helpers);
const trace = assemble(result.data);
const verdict = judgeTrial(trace,declared);
const requests = gaps(trace,result.subscriber);
note('verdict',verdict,requests.missing);
assert.deepEqual(result.problems,[]);
assert.deepEqual(trace.declared,declared);
// The declared one-cycle claim passes, and the same trace is no 100-cycle series.
assert.equal(verdict.passed,true,JSON.stringify(verdict));
assert.equal(verdict.cycles.length,1);
assert.deepEqual(requests.missing,[]);
assert.deepEqual(requests.unobserved,[]);
assert.deepEqual(requests.unmatchedSamples,[]);
assert.equal(judgeTrial(trace).reason,'declaration');
console.log('loopback rehearsal passed: one router cycle, A '+verdict.worst.A.elapsed+' ms, B '+verdict.worst.B.elapsed+
  ' ms; real driver, observers, zenohd and judge; synthetic device, no device evidence');
