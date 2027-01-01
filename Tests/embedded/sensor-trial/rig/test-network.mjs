// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The evidence gate, the batch tap and one real router outage on loopback.
// It needs zenohd 1.10.2 and the line client: AXOLOTY_TRIAL_TOOLS names the
// tools.json that prepare.sh writes.
import assert from 'node:assert/strict';
import fs from 'node:fs';
import net from 'node:net';
import { once } from 'node:events';
import { randomUUID } from 'node:crypto';
import { setTimeout as sleep } from 'node:timers/promises';
import { supervisor } from './children.mjs';
import { batchTap, bind, makeGate, launch, outage } from './network.mjs';
import { limits, hosts } from '../verdict.mjs';
import { shortDiscover } from '../../frame-probe.mjs';
import { hostMilliseconds as now } from '../capture.mjs';
const tools = JSON.parse(fs.readFileSync(process.env.AXOLOTY_TRIAL_TOOLS,'utf8'));
const failures = [], journal = [], tx = [], rx = [], batch = [];
const s = await bind('127.0.0.1',0, c => c.destroy());
const port = s.address().port;
await new Promise(r => s.close(r));
const env = { now, limits, hosts, port, boardHost:'127.0.0.1', boardPort:0,
  router:tools.zenohd, capture:r => tx.push(r),
  log:(type,r) => { journal.push({ type,...r }); if (r.event === 'batch') batch.push(r.hex); },
  fault:reason => failures.push(reason), check:() => assert.deepEqual(failures,[]) };
Object.assign(env,supervisor(env));
const gate = await makeGate(env);
const endpoint = 'tcp/127.0.0.1:'+port;
async function peer(address, filter) {
  let ready = false;
  const p = env.start('test',tools.subscriber,[address,filter], line => {
    if (line === 'ready') ready = true;
    else rx.push(line);
  });
  await env.wait(() => ready, 10000, 'helper');
  return p;
}
async function traffic(role) {
  const p = await peer(gate.endpoints[role],'axoloty/1/axoloty-embedded/RSV/**');
  await sleep(300);
  const id = randomUUID();
  const key = 'axoloty/1/axoloty-embedded/DSC/'+hosts[role]+'/'+id;
  p.stdin.write('put '+key+' '+shortDiscover('cbor').toString('hex')+'\n');
  await env.wait(() => rx.some(line => line.includes(key)), 3000, 'subscriber');
  assert.equal(tx.at(-1)?.id,id);
  assert.equal(tx.at(-1).role,role);
  return p;
}
try {
  const r = await launch(env);
  gate.release();
  const sub = await peer(endpoint,'axoloty/1/axoloty-embedded/**');
  const a = await traffic('A');
  await env.stop(sub);
  const w = { index:1 };
  const restart = outage(env,w,r,gate,async () => {
    assert.equal(gate.audit().open,false);
    await peer(endpoint,'axoloty/1/axoloty-embedded/**');
    assert.equal(gate.audit().open,false);
  });
  await sleep(250);
  for (const endpoint of Object.values(gate.endpoints)) {
    const c = net.connect(+endpoint.split(':').at(-1),'127.0.0.1');
    await once(c,'close');
  }
  const next = await restart;
  assert.ok(w.start-w.down >= 10000 && w.release >= w.t0 && w.t0 >= w.start);
  assert.equal(journal.filter(x => x.event === 'refused').length >= 3,true);
  assert.ok(w.gateClosed && r.finished && r.pid !== next.pid);
  await traffic('B');
  assert.equal(tx.length,2);
  const decoded = [];
  const tap = batchTap((_,at,requests) => decoded.push(...requests));
  for (const hex of batch) {
    const buf = Buffer.from(hex,'hex');
    const prefix = Buffer.alloc(2);
    prefix.writeUInt16LE(buf.length);
    for (const byte of Buffer.concat([prefix,buf])) tap.feed(Buffer.from([byte]),now());
  }
  assert.deepEqual(decoded.map(v => v.id),tx.map(v => v.id));
  assert.equal(a.exitCode,null);
  console.log('loopback restart: router down '+(w.start-w.down)+' ms, '+tx.length+' captures');
} finally {
  await env.cleanup();
  await gate.close();
  env.check();
}

// A declaration cannot establish a namespace on a different connection.
const scopedHits = [];
function segment(body) {
  const length = Buffer.alloc(2);
  length.writeUInt16LE(body.length);
  return Buffer.concat([length,body]);
}
const dec = segment(Buffer.concat([Buffer.from('a5f1fb8e5331009e21082001001a','hex'),Buffer.from('axoloty/1/axoloty-embedded')]));
const key = Buffer.from('/DSC/'+hosts.A+'/'+randomUUID());
const send = segment(Buffer.concat([Buffer.from('2592c3ed35fd014e','hex'),key,Buffer.from('210dc1104308415843310db65f6922','hex'),shortDiscover('cbor')]));
const collect = (_,at,hits) => scopedHits.push(...hits);
const first = batchTap(collect);
first.feed(send,1);
first.feed(Buffer.concat([dec,send.subarray(0,send.length-1)]),2);
assert.equal(scopedHits.length,0);
first.feed(send.subarray(-1),3);
batchTap(collect).feed(send,4);
assert.equal(scopedHits.length,1);
assert.equal(scopedHits[0].at,3);
console.log('evidence gate and batch tap tests passed');
