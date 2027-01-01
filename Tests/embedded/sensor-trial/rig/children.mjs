// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import { spawn } from 'node:child_process';
import { createInterface } from 'node:readline';
import { setTimeout as sleep } from 'node:timers/promises';

async function bounded(promise, ms, label) {
  let timer;
  try {
    return await Promise.race([promise, new Promise((_, reject) => {
      timer = setTimeout(() => reject(Error('timeout '+label)), ms);
    })]);
  } finally { clearTimeout(timer); }
}

export function supervisor({ now, log, fault, check }) {
  const children = new Set();
  function start(role, file, args, line) {
    const p = spawn(file, args, { stdio:['pipe','pipe','pipe'], env:role === 'router' ?
      { ...process.env, RUST_LOG:'info', NO_COLOR:'1' } : process.env });
    children.add(p);
    p.role = role;
    log('spawn', { role, pid:p.pid, args });
    p.stdin.on('error', e => fault(role+' stdin '+e.code));
    p.once('error', e => fault(role+' spawn '+e.code));
    for (const input of [p.stdout,p.stderr]) {
      input.on('error', e => fault(role+' pipe '+e.code));
      createInterface({ input }).on('line', value => {
        const arrival = now();
        try {
          if (role === 'router' || input === p.stdout) line(value,arrival);
          else log('stderr', { role, pid:p.pid, value, arrival });
        } catch (e) { fault(role+' output '+e.name); }
      });
    }
    p.done = new Promise(resolve => {
      p.once('exit', (code,signal) => {
        log('exit', { role, pid:p.pid, code, signal });
        if (!p.stopping) fault(role+' unexpected exit');
      });
      p.once('close', () => {
        children.delete(p);
        p.finished = now();
        resolve();
      });
    });
    return p;
  }
  async function stop(p) {
    if (!p || p.finished) return;
    if (!p.stopping) {
      p.stopping = now();
      log('stop-child', { role:p.role, pid:p.pid });
      if (p.role === 'router') p.kill('SIGTERM');
      else p.stdin.end(); // The only control input to an observer is final EOF.
    }
    try { await bounded(p.done, 6000, p.role+' exit'); }
    catch (e) {
      // Do not signal either watch. A wedged process invalidates collection.
      fault(e.message);
      if (p.role === 'A' || p.role === 'B') {
        p.unref();
        for (const pipe of p.stdio) pipe.destroy();
        throw e;
      }
      if (p.exitCode === null && p.signalCode === null) p.kill('SIGKILL');
      await bounded(p.done, 3000, p.role+' kill');
    }
    if (p.exitCode !== 0 && !(p.role === 'router' && p.signalCode === 'SIGTERM'))
      fault(p.role+' unsuccessful exit');
  }
  async function wait(test, duration, label) {
    const end = now() + duration;
    for (;;) {
      check();
      if (test()) return;
      if (now() >= end) throw Error('timeout '+label);
      await sleep(Math.min(10, Math.max(1,end-now())));
    }
  }
  return { start, stop, wait, cleanup:() => Promise.allSettled([...children].map(stop)) };
}
