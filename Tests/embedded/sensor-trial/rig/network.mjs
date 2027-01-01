// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import net from 'node:net';
import { once } from 'node:events';
import { setTimeout as sleep } from 'node:timers/promises';

const loop = '127.0.0.1';
const uuid = '[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}';
const ns = 'axoloty/1/axoloty-embedded';
const namespaceKey = Buffer.concat([Buffer.from([0,ns.length]),Buffer.from(ns)]);
const discover = new RegExp('(?:'+ns+')?/DSC/(' + uuid + ')/(' + uuid + ')', 'g');

// zenoh-c 1.10.2 over TCP, uncompressed batches. Timestamp the final byte
// before forwarding. Never infer a packet from an observer's start record.
export function batchTap(batch) {
  let buffer = Buffer.alloc(0);
  const namespaceScopes = new Set();
  return {
    feed(chunk, at) {
      buffer = Buffer.concat([buffer, chunk]);
      while (buffer.length >= 2) {
        const end = 2 + buffer.readUInt16LE();
        if (end > buffer.length) break;
        const bytes = buffer.subarray(2, end);
        buffer = buffer.subarray(end);
        const requests = [];
        // Swift uses a declared key prefix and a PUSH with QoS extension.
        // Bind the one-byte sender scope to an observed namespace declaration
        // on this TCP connection. A reconnect starts with no mappings.
        const text = bytes.toString('latin1');
        if ((bytes[0] & 31) === 5) {
          for (let i = 0; i < bytes.length; i++) {
            if (bytes[i] !== 0x9e || bytes[i+1] !== 0x21 || bytes[i+2] !== 8) continue;
            const scope = bytes[i+4];
            if (bytes[i+3] === 1) namespaceScopes.delete(scope);
            if (bytes[i+3] !== 0x20 || !scope || scope > 127) continue;
            namespaceScopes.delete(scope);
            if (bytes.subarray(i+5,i+5+namespaceKey.length).equals(namespaceKey)) namespaceScopes.add(scope);
          }
          for (const m of text.matchAll(discover)) {
            const i = m.index;
            const scope = bytes[i-2];
            const named = m[0].startsWith(ns) ? scope === 0 : namespaceScopes.has(scope);
            if (named && [0x7d,0xfd].includes(bytes[i-3]) && bytes[i-1] === m[0].length &&
                (bytes[i+m[0].length] & 31) === 1)
              requests.push({ source:m[1], id:m[2], at });
          }
        }
        batch(bytes, at, requests);
      }
    },
    remaining: () => buffer.length,
  };
}

export async function bind(host, port, accept) {
  const server = net.createServer(accept);
  server.listen({ host, port, exclusive: true });
  await once(server, 'listening');
  return server;
}
export async function vacant(port) {
  const s = await bind(loop, port, c => c.destroy());
  await new Promise(resolve => s.close(resolve));
}

export async function makeGate({ now, log, fault, capture, hosts, port, boardHost, boardPort }) {
  const listeners = [], active = new Set(), endpoints = {};
  let open = false, next = 0, forwarded = 0, closedAt = 0;
  function disconnect() {
    open = false;
    for (const pair of active) pair.close();
    closedAt = forwarded;
  }
  async function close() {
    disconnect();
    await Promise.all(listeners.map(s => new Promise(resolve => s.close(resolve))));
  }
  function accept(role, client) {
    const stream = ++next;
    const record = (event, data) => log('relay', { event, stream, role, ...data });
    client.on('error', e => record('client-error', { code:e.code }));
    if (!open) {
      record('refused');
      client.destroy();
      return;
    }
    record('connect');
    const upstream = net.connect(port, loop);
    const tap = hosts[role] && batchTap((bytes, at, requests) => {
      // Skip the handshake bodies. Retain application batches for audit
      // even if their key encoding could not be decoded.
      if ((bytes[0] & 31) === 5 || (bytes[0] & 31) === 6 || requests.length)
        record('batch', { at, hex:bytes.toString('hex') });
      for (const request of requests) {
        capture({ ...request, role, stream });
        if (request.source !== hosts[role]) fault('wrong Discover source on '+role);
      }
    });
    const pair = {
      close() {
        if (!active.delete(pair)) return;
        client.destroy();
        upstream.destroy();
        record('close', { pending:tap?.remaining(), up:client.bytesRead, down:upstream.bytesRead });
      },
    };
    active.add(pair);
    upstream.on('error', e => record('router-error', { code:e.code }));
    for (const [from,to] of [[client,upstream],[upstream,client]]) {
      from.setNoDelay();
      from.on('close', pair.close);
      from.on('data', chunk => {
        const at = now();
        if (!open || !active.has(pair)) return pair.close();
        if (from === client && tap) tap.feed(chunk, at);
        forwarded += chunk.length;
        if (!to.write(chunk)) from.pause();
      });
      to.on('drain', () => from.resume());
      from.on('end', () => to.end());
    }
  }
  try {
    for (const role of ['sensor','A','B']) {
      const host = role === 'sensor' ? boardHost : loop;
      const server = await bind(host, role === 'sensor' ? boardPort : 0, c => accept(role,c));
      listeners.push(server);
      server.on('error', e => fault('relay '+role+' '+e.code));
      endpoints[role] = 'tcp/'+host+':'+server.address().port;
    }
  } catch (error) { await close(); throw error; }
  log('endpoints', endpoints);
  return {
    endpoints, close, disconnect,
    release() {
      if (open || active.size || forwarded !== closedAt) throw Error('ambiguous forwarding boundary');
      const release = now();
      open = true;
      return { release, gateClosed:true };
    },
    audit: () => ({ open, active:active.size, forwarded }),
  };
}

// Successful launch means the *new child* advertised exactly the assigned
// endpoint and accepted a loopback TCP connection. No fixed startup sleep.
export async function launch({ port, router, start, wait, log }) {
  await vacant(port);
  const endpoint = 'tcp/'+loop+':'+port;
  let ready = false;
  const p = start('router', router, ['-l',endpoint,'--no-multicast-scouting'], line => {
    if (line.includes('Zenoh can be reached at: '+endpoint)) {
      ready = true;
      log('advertised', { endpoint });
    }
  });
  await wait(() => ready, 10000, 'router ready');
  const socket = net.connect(port, loop);
  try {
    await once(socket, 'connect', { signal:AbortSignal.timeout(2000) });
    if (p.exitCode !== null || p.signalCode !== null) throw Error('router died on launch');
  } finally { socket.destroy(); }
  return p;
}

export async function outage(env, w, prior, gate, beforeRelease) {
  const { now, stop, log, check, port, limits } = env;
  w.stop = now();
  const exiting = stop(prior); // issues SIGTERM synchronously to the owned PID
  gate.disconnect();
  log('stop', { ...w, ...gate.audit() });
  await exiting;
  await vacant(port);
  w.down = now();
  log('down', { down:w.down, pid:prior.pid });
  do {
    await sleep(Math.min(500, Math.max(1,w.down+limits.hold+1-now())));
    check();
    await vacant(port);
    log('vacant', gate.audit());
  } while (now() <= w.down + limits.hold);
  w.start = now();
  log('start', { start:w.start });
  const router = await launch(env);
  w.t0 = now();
  // Charge subscriber startup to the recovery budget. A may reconnect
  // immediately on release, so start capturing before opening the gate.
  await beforeRelease?.();
  Object.assign(w, gate.release(), { startSucceeded:true });
  log('released', { ...w, ...gate.audit() });
  return router;
}
