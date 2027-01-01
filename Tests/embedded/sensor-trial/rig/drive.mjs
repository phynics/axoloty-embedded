// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// The host side of the recovery trial (docs/sensor-trial.md). It starts the
// router, the evidence gate, the observers and the board, runs the declared
// faults, and writes the trace that the tracked judge reads.
//
//   node drive.mjs --cycles 1..100 [--fault router|wifi] --out NEW_DIRECTORY
//
// trial.py calls this after it has written the probe image to the board. Every
// operator value comes from the environment. No value is an argument, so none
// reaches the process list or the journal:
//
//   AXOLOTY_DEVICE_PORT          the board's serial device
//   AXOLOTY_TRIAL_LISTEN_HOST    the local address that the board connects to
//   AXOLOTY_ZENOH_PORT           its port, and the router's loopback port (7447)
//   AXOLOTY_TRIAL_TOOLS          tools.json from prepare.sh
//   AXOLOTY_TRIAL_ESPTOOL        esptool.py of the ESP-IDF environment
//   AXOLOTY_TRIAL_SIZES          the measured sizes of the probe image
//   AXOLOTY_TRIAL_AP_CONTROL     access point control, for --fault wifi only
//   AXOLOTY_TRIAL_STOP_FILE      optional: the run stops once this file exists
//
// Exit status: 0 the declared claim passed, 1 it did not, 64 bad usage.
import fs from 'node:fs';
import { dirname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';
import { gzipSync, gunzipSync } from 'node:zlib';
import { createHash } from 'node:crypto';
import { execFileSync } from 'node:child_process';
import { runTrial } from './trial.mjs';
import { arm } from './tty.mjs';
import { assemble, gaps } from './trace.mjs';
import { accessPoint } from './wifi.mjs';
import { createSensor } from './serial.mjs';
import { hostMilliseconds as now } from '../capture.mjs';
import { declaration, hosts, limits, judgeTrial } from '../verdict.mjs';
import { drainSerial } from '../../serial-tools.mjs';

const usage = 'usage: node drive.mjs --cycles 1..100 [--fault router|wifi] --out NEW_DIRECTORY (Linux, Node 22 or later)';
function refuse(message) {
  console.error(message);
  process.exit(64);
}
const options = { fault:'router' };
const args = process.argv.slice(2);
for (let i = 0; i < args.length; i += 2) {
  if (!['--cycles','--fault','--out'].includes(args[i]) || args[i+1] === undefined) refuse(usage);
  options[args[i].slice(2)] = args[i+1];
}
let declared;
try { declared = declaration({ fault:options.fault, cycles:Number(options.cycles) }); }
catch { refuse(usage); }
const { fault, cycles } = declared;
if (!options.out || process.platform !== 'linux' || Number(process.versions.node.split('.')[0]) < 22) refuse(usage);
function setting(name, fallback) {
  const value = process.env[name] ?? fallback;
  if (!value || /^<.*>$/.test(value)) refuse('missing operator value: '+name);
  return value;
}
const port = setting('AXOLOTY_DEVICE_PORT');
const boardHost = setting('AXOLOTY_TRIAL_LISTEN_HOST');
const boardPort = Number(setting('AXOLOTY_ZENOH_PORT','7447'));
const esp = setting('AXOLOTY_TRIAL_ESPTOOL');
const tools = JSON.parse(fs.readFileSync(setting('AXOLOTY_TRIAL_TOOLS'),'utf8'));
const sizePath = setting('AXOLOTY_TRIAL_SIZES');
const request = fault === 'wifi' ? accessPoint(setting('AXOLOTY_TRIAL_AP_CONTROL')) : undefined;
const stopFile = process.env.AXOLOTY_TRIAL_STOP_FILE;
if (!Number.isSafeInteger(boardPort) || boardPort < 1 || boardPort > 65535) refuse('AXOLOTY_ZENOH_PORT is not a port');

process.umask(0o077);
const out = options.out;
fs.mkdirSync(out,{ mode:0o700 });
const write = (file,bytes) => fs.writeFileSync(join(out,file),bytes,{ flag:'wx',mode:0o600 });
const json = (file,value) => write(file,JSON.stringify(value)+'\n');
const sha = bytes => createHash('sha256').update(bytes).digest('hex');
const journal = fs.openSync(join(out,'events.ndjson'),'wx',0o600);
let signal;
for (const name of ['SIGINT','SIGTERM','SIGHUP']) process.on(name,() => { signal ??= name; });
function log(type,record) {
  fs.writeFileSync(journal,JSON.stringify({ host:now(),type,record })+'\n');
}
const interrupted = () => signal ?? (stopFile && fs.existsSync(stopFile) ? 'stop file' : null);

// The manifest names each input by role or by repository path, never by a
// path of this host.
const here = dirname(fileURLToPath(import.meta.url));
const root = join(here,'..','..','..','..');
const tracked = ['capture.mjs','verdict.mjs'].map(name => join(here,'..',name))
  .concat([join(here,'..','..','serial-tools.mjs')],
    ['drive','trial','network','children','tty','trace','wifi','serial'].map(name => join(here,name+'.mjs')));
const pins = Object.fromEntries(tracked.map(file => [relative(root,file),sha(fs.readFileSync(file))]));
for (const role of ['zenohd','subscriber','observer','observerBinary'])
  pins['tool:'+role] = fs.existsSync(tools[role] ?? '') ? sha(fs.readFileSync(tools[role])) : null;
pins.sizes = sha(fs.readFileSync(sizePath));
const version = execFileSync(tools.zenohd,['--version'],{ encoding:'utf8',timeout:5000 }).trim();
if (!/\bzenohd v1\.10\.2\b/.test(version)) throw Error('router version');
const sizes = JSON.parse(fs.readFileSync(sizePath,'utf8'));
const kind = fault === 'wifi' ? 'engineering-wifi-cut'
  : cycles === limits.cycles ? 'engineering-series' : 'engineering-pilot';
json('manifest.json',{ kind, declared, node:process.version, router:version, pins, limits, sizes,
  time:'Linux CLOCK_MONOTONIC floor ms', wall:new Date().toISOString() });
function checkpoint(trace,verdict,index) {
  const window = index ? trace.cycles.at(-1) : trace.initial;
  const file = 'window-'+String(index).padStart(3,'0')+'.json.gz';
  write(file,gzipSync(JSON.stringify({ window,verdict }),{ level:1 }));
  fs.fsyncSync(journal);
  console.log(JSON.stringify({ index, completed:verdict.cycles.length, reason:verdict.reason, observer:verdict.observer }));
}
const result = await runTrial({
  now, log, cycles, fault, interrupted, sizes, limits, judgeTrial, hosts, createSensor, checkpoint,
  router:tools.zenohd, helper:tools.subscriber, observer:tools.observer, accessPoint:request,
  port:boardPort, boardHost, boardPort,
  boot:env => arm({ port,esp,drainSerial,...env }),
});
fs.fsyncSync(journal);
fs.closeSync(journal);
const trace = assemble(result.data);
write('trace.json.gz',gzipSync(JSON.stringify(trace)));
const bytes = fs.readFileSync(join(out,'trace.json.gz'));
const saved = JSON.parse(gunzipSync(bytes));
// The verdict comes from the saved file and the declared claim, as a replay does.
const verdict = judgeTrial(saved,declared);
json('verdict.json',verdict);
const requests = gaps(saved,result.subscriber);
json('requests.json',requests);
const { problems } = result;
if (requests.unmatchedSamples.length) problems.push('subscriber Discover without matching relay capture');
if (requests.unobserved.length) problems.push('admitted Discover without subscriber evidence');
const ok = !problems.length && verdict.passed;
const report = { kind, qualification:false, declared, completed:verdict.cycles.length, ok,
  verdictPassed:verdict.passed, failedAt:verdict.cycle, reason:verdict.reason, observer:verdict.observer,
  problems, origin:result.data.origin,
  attempts:requests.attempts.length, missing:requests.missing, unanswered:requests.unanswered,
  unobserved:requests.unobserved.length, unmatchedSamples:requests.unmatchedSamples.length, traceSHA256:sha(bytes),
  eventsSHA256:sha(fs.readFileSync(join(out,'events.ndjson'))) };
json('report.json',report);
console.log(JSON.stringify(report));
if (!ok) process.exitCode = 1;
