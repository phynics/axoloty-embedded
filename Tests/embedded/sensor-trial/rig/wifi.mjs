// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// One access point cut. The router, the gate and observer A stay live. The
// operator supplies the access point control: an executable that takes `down`
// or `up` and returns when that state holds. The rig never names a network.
// The whole activation interval counts when proving which exchanges qualify.
import { execFile } from 'node:child_process';
import { promisify } from 'node:util';
import { setTimeout as pause } from 'node:timers/promises';
const run = promisify(execFile);

export function accessPoint(command) {
  if (!command) throw Error('AXOLOTY_TRIAL_AP_CONTROL names no access point control');
  return action => run(command,[action],{ timeout:30000,killSignal:'SIGKILL' });
}

export async function wifiFault(env, w, router, gate, request, sleep = pause) {
  const { now, log, check, limits } = env;
  const hold = limits.wifiHold;
  function live() {
    check();
    if (!gate.audit().open || router.exitCode !== null || router.signalCode !== null)
      throw Error('router or gate interrupted during Wi-Fi cut');
  }
  live();
  w.fault = 'wifi';
  w.stop = now();
  log('wifi-stop',{ at:w.stop });
  let restored = false;
  try {
    await request('down');
    w.down = now();
    log('wifi-down',{ at:w.down });
    while (now() <= w.down+hold) {
      live();
      await sleep(Math.min(500,Math.max(1,w.down+hold+1-now())));
    }
    live();
    w.start = now();
    log('wifi-start',{ at:w.start });
    await request('up');
    restored = true;
    w.t0 = now();
    w.earliestRestoration = w.start;
    w.latestRestoration = w.t0;
    w.deadline = w.start+limits.deadline;
    log('wifi-up',{ ...w, routerPid:router.pid });
    live();
    if (w.t0 >= w.deadline) throw Error('Wi-Fi activation exceeded observation budget');
    return router;
  } finally {
    // A timed-out command may have changed the AP. Try once more to
    // restore it, while keeping the original cut a failed trial.
    if (!restored) await request('up');
  }
}
