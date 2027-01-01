// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import fs from 'node:fs';
import { execFileSync } from 'node:child_process';

const json = /^\{"event":"sensor-node-(?:boot|advertised|session-ended|probe|metrics|reading|queue-full|publish|restart|unconfigured)"(?:,.*)?\}$/;
const pong = /^![0-9a-f]{8},[0-9]{1,16}$/;
export function receive(line, at, sensor, log) {
  if (json.test(line) || pong.test(line)) {
    if (json.test(line)) {
      try { JSON.parse(line); }
      catch { log('malformed', { at }); sensor.line(line,at); return; }
    }
    log('input',{ at,line });
    sensor.line(line,at);
    return;
  }
  const rom = line.match(/\brst:0x[0-9a-f]+ \([A-Z0-9_]+\),boot:0x[0-9a-f]+/i);
  if (rom) log('rom',{ at,line:rom[0] });
  // Do not persist IDF or Wi-Fi console output. The decoder must still
  // see malformed telemetry so it can invalidate the alignment.
  if (line.includes('sensor-node-') || line.startsWith('!')) {
    log('malformed',{ at });
    sensor.line(line,at);
  }
}

export async function arm({ port, esp, drainSerial, sensor, booted, now, log, fault, check }) {
  if (!fs.statSync(port).isCharacterDevice()) throw Error('expected a serial device');
  await drainSerial(port);
  check();
  const fd = fs.openSync(port,fs.constants.O_RDWR | fs.constants.O_NONBLOCK | fs.constants.O_NOCTTY);
  let outstanding = null;
  let pending = '', readTimer, pingTimer, bytes = 0;
  const buf = Buffer.alloc(8192);
  function drain() {
    for (let n = 0; n < 16; n++) {
      let size;
      try { size = fs.readSync(fd,buf); }
      catch (e) { if (e.code === 'EAGAIN') break; throw e; }
      const at = now();
      if (!size) throw Error('tty EOF');
      bytes += size;
      const lines = (pending+buf.toString('utf8',0,size)).split(/\r?\n/);
      pending = lines.pop();
      if (pending.length > 65536) throw Error('unterminated serial line');
      for (const line of lines) {
        receive(line,at,sensor,log);
        if (pong.test(line) && line.slice(1,9) === outstanding) outstanding = null;
      }
    }
  }
  function ping() {
    // The firmware reads challenges only while serving. Never queue a
    // second request behind an unanswered one, even across a router cut.
    if (!booted() || outstanding !== null) return;
    const at = now();
    const line = sensor.ping(at);
    if (!/^\?[0-9a-f]{8}\n$/.test(line)) throw Error('invalid ping');
    outstanding = line.slice(1,9);
    const written = fs.writeSync(fd,line);
    log('write',{ at, line, written, returned:now() });
    if (written !== line.length) throw Error('short write');
  }
  function close() {
    clearInterval(readTimer);
    clearInterval(pingTimer);
    fs.closeSync(fd);
    log('disarmed',{ bytes, partialBytes:pending.length });
  }
  try {
    readTimer = setInterval(() => {
      try { drain(); } catch (e) { clearInterval(readTimer); fault('serial read '+(e.code ?? e.name)); }
    },1);
    log('armed',{ baud:115200, frame:'8N1' });
    // Suspend this process's reads during esptool's bootloader exchange.
    execFileSync('python3',[esp,'--chip','esp32c6','--port',port,'run'],{stdio:'ignore',timeout:14000});
    log('run-returned',{});
    // pyserial may leave VMIN=0 or different flow-control settings behind.
    // Keep the original descriptor and buffered boot output.
    execFileSync('stty',['-F',port,'115200','raw','cs8','-cstopb','-parenb','-echo',
      '-ixon','-ixoff','-crtscts','min','1','time','0'],{stdio:'ignore',timeout:2000});
    drain();
    pingTimer = setInterval(() => {
      try { ping(); } catch (e) { clearInterval(pingTimer); fault('serial write '+(e.code ?? e.name)); }
    },97);
    return close;
  } catch (e) { close(); throw e; }
}
