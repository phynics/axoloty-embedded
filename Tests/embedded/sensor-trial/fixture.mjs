// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import { drainWindow } from "./capture.mjs";

// One A feed across the series. A bounded view stops at the window edge
// without calling return() on the underlying iterator.
function* take(reader, count) {
  for (let i = 0; i < count; i++) yield reader.next().value;
}

// The script supplies decoded records and a delivery schedule. Wait for a
// pending read (or EOF) on every pump before advancing the shared clock.
// Only the head of each feed is eligible. Never sort a watch's commits.
export async function captureFixture(script) {
  const windows = [script.initial, ...script.cycles];
  const A = windows.flatMap(w => w.A.events).values();
  const captured = [];
  let now = 0;
  for (const w of windows) {
    const inputs = { A: take(A, w.A.events.length), serial: w.serial,
      publications: w.publications, captures: w.captures };
    if (w.index) inputs.B = w.B?.events ?? [];
    const window = { ...w, A: { ...w.A, events: [] }, serial: [], publications: [], captures: [] };
    if (w.B) window.B = { ...w.B, events: [] };

    const pending = [];
    let active = Object.keys(inputs).length;
    function advance() {
      if (!active || pending.length !== active) return;
      pending.sort((a, b) => a.at - b.at);
      const next = pending.shift();
      now = Math.max(now, next.at);
      next.ready.resolve();
    }
    async function* feed(name, records) {
      for (const record of records) {
        const at = name === "publications" ? record.deviceAt + w.clock.offset :
          name === "serial" || name === "captures" ? record.at : record.applied;
        const ready = Promise.withResolvers();
        pending.push({ at, ready });
        advance();
        await ready.promise;
        // Only drainWindow can supply the serial arrival timestamp.
        yield name === "serial" ? { ...record, at: undefined } : record;
      }
      active--;
      advance();
    }
    const streams = Object.fromEntries(Object.entries(inputs).map(([name, rows]) => [name, feed(name, rows)]));
    captured.push(await drainWindow(window, streams, () => now));
  }
  return { ...script, initial: captured[0], cycles: captured.slice(1) };
}
