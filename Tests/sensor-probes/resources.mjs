// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Offline only. Read the tracked trial journal once (its input and decoded
// rows duplicate each other), or the console stream from either carrier.
import { createHash } from 'node:crypto';
import { createReadStream, readFileSync } from 'node:fs';
import { join } from 'node:path';
import { fileURLToPath } from 'node:url';
import { createInterface } from 'node:readline';
import { deviceInterval } from '../embedded/sensor-trial/rig/serial.mjs';
import { measure, natural } from './measure.mjs';

const readJSON = file => JSON.parse(readFileSync(file,'utf8'));
const bootId = r => r.bootHi+'-'+r.bootLo;

function trialRanges(cuts,declared) {
  if (!['wifi','router'].includes(declared.fault) || !cuts.length || cuts.length !== declared.cycles)
    throw Error('incomplete fault boundaries');
  let from = 0;
  const ranges = [];
  for (const [i,{ type,record:r }] of cuts.entries()) {
    const wifi = declared.fault === 'wifi';
    const restored = wifi ? r.t0 : r.release;
    if (type !== (wifi ? 'wifi-up' : 'released') || r.index !== i+1 ||
        ![r.stop,r.down,r.start,r.t0,restored].every(natural) ||
        !(from <= r.stop*1000 && r.stop <= r.down && r.down < r.start && r.start <= r.t0 && r.t0 <= restored))
      throw Error('invalid fault boundaries');
    // The host floors milliseconds. Exclude both transition regions and
    // the entire final millisecond bin of down and release.
    ranges.push({ from, to:r.stop*1000, label:i ? 'recovered' : 'healthy' },
      { from:(r.down+1)*1000, to:r.start*1000, label:'fault' });
    from = (restored+1)*1000;
  }
  ranges.push({ from, to:Infinity, label:'recovered' });
  return ranges;
}

// A series can have over 100,000 USB exchanges. Use the nearest exchanges
// on either side. Intersecting a subset can only widen the clock envelope.
function alignment(echoes) {
  for (let i=1; i<echoes.length; ++i) {
    const a = echoes[i-1], b = echoes[i];
    if (a.deviceUs >= b.deviceUs || a.at > b.sentAt || !deviceInterval(b.deviceUs,[a,b]))
      throw Error('invalid USB clock sequence');
  }
  return us => {
    let lo = 0, hi = echoes.length;
    while (lo < hi) {
      const mid = Math.floor((lo+hi)/2);
      if (echoes[mid].deviceUs < us) lo = mid+1;
      else hi = mid;
    }
    return deviceInterval(us,echoes.slice(Math.max(0,lo-2),lo+2));
  };
}

function classify(ranges,clock) {
  return (fromUs,toUs) => {
    const result = { fromUs,toUs };
    let from = fromUs, to = toUs+1;
    if (clock) {
      const a = clock(fromUs), b = clock(toUs);
      if (!a || !b) return { ...result, label:'unaligned' };
      result.hostStartUs = a;
      result.hostEndUs = b;
      from = a.lo;
      to = b.hi;
    }
    const match = ranges.find(r => r.from <= from && to <= r.to);
    return { ...result, label:match?.label ?? (ranges.length ? 'mixed' : 'unlabelled') };
  };
}

function workloads(manual,boots) {
  if (!Array.isArray(manual)) throw Error('expected a workload array');
  for (const { boot,fromUs,toUs,label } of manual) {
    const b = boots.get(boot);
    if (!b || !natural(fromUs) || !natural(toUs) || fromUs >= toUs ||
        fromUs < (b.ranges.at(-1)?.to ?? b.bootUs) || typeof label !== 'string' ||
        !/^[a-z][a-z0-9-]*$/.test(label) || ['unaligned','mixed','unlabelled'].includes(label))
      throw Error('invalid or overlapping workload');
    b.ranges.push({ from:fromUs, to:toUs, label });
  }
}

async function collect(path,trial) {
  const boots = new Map(), cuts = [];
  const hash = createHash('sha256');
  const stream = createReadStream(path);
  stream.on('data',chunk => hash.update(chunk));
  let current, lineNumber = 0;
  for await (const line of createInterface({ input:stream,crlfDelay:Infinity })) {
    ++lineNumber;
    if (!trial && !line.includes('"sensor-node-')) continue;
    let row;
    try { row = JSON.parse(line); }
    catch { throw Error('invalid JSON on line '+lineNumber); }
    if (trial) {
      if (row.type === 'released' || row.type === 'wifi-up') cuts.push(row);
      if (row.type === 'malformed') throw Error('malformed trial telemetry');
      if (row.type !== 'probe' && row.type !== 'serial') continue;
      row = row.record;
      if (row.event === 'sensor-error') throw Error('trial serial integrity error');
    }
    if (row.event === 'sensor-node-boot') {
      const boot = bootId(row);
      if (![row.bootHi,row.bootLo].every(n => natural(n) && n <= 0xffff_ffff) ||
          !natural(row.atUs) || boots.has(boot) || (trial && row.boot !== boot)) throw Error('invalid boot tag');
      current = { boot, bootUs:row.atUs, rows:[], echoes:[], ranges:[] };
      boots.set(boot,current);
    }
    if (row.event === 'sensor-node-probe' || (trial && row.event === 'sensor-pong')) {
      if (!current || (trial && row.boot !== current.boot)) throw Error('unmatched boot on line '+lineNumber);
      if (row.event === 'sensor-pong') current.echoes.push(row);
      else current.rows.push(row);
    }
  }
  if (!boots.size) throw Error('missing probe boot marker');
  return { boots, cuts, sha256:hash.digest('hex') };
}

export async function analyze(mode,path,windows) {
  const trial = mode === 'trial';
  if (!['trial','zenoh','mqtt'].includes(mode) || !path || (trial && windows))
    throw Error('usage: node resources.mjs trial TRIAL_DIRECTORY | (mqtt|zenoh) SERIAL_LOG [WORKLOADS_JSON]');
  const carrier = trial ? 'zenoh' : mode;
  const { boots,cuts,sha256 } = await collect(trial ? join(path,'events.ndjson') : path,trial);
  const output = { qualification:false, carrier, profile:'esp32c6-sensor-node-'+carrier, inputSHA256:sha256,
    queuePeakKind:carrier === 'zenoh' ? 'reservation upper bound' : 'successful enqueue',
    boots:[] };
  if (trial) {
    const report = readJSON(join(path,'report.json'));
    if (sha256 !== report.eventsSHA256) throw Error('trial journal SHA-256 mismatch');
    output.trial = { declared:report.declared, ok:report.ok, driftPPM:1000 };
    output.cuts = cuts.map(({record:{index,stop,down,start,t0,release}}) => ({ index,stop,down,start,t0,release }));
  } else if (windows) {
    output.workloads = readJSON(windows);
    workloads(output.workloads,boots);
  }
  for (const b of boots.values()) {
    const ranges = trial ? trialRanges(cuts,output.trial.declared) : b.ranges;
    const span = classify(ranges,trial ? alignment(b.echoes) : null);
    output.boots.push(measure(b,carrier,span));
  }
  return output;
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  try {
    if (process.argv.length > 5) throw Error('unexpected extra arguments');
    console.log(JSON.stringify(await analyze(...process.argv.slice(2)),null,2));
  } catch (error) {
    console.error('resources: '+error.message);
    process.exitCode = 1;
  }
}
