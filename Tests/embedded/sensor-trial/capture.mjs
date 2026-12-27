// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Linux observers use the host's CLOCK_MONOTONIC origin, unwrapped before
// emitting a change. Device timestamps stay in the sender clock domain.
export const hostMilliseconds = () => Number(process.hrtime.bigint() / 1_000_000n);

// Attach all pumps before starting the fault schedule. Inputs are async
// iterables of decoded records. The caller owns their lifetimes, including
// cancellation on watchdog expiry. A window boundary never closes watch A.
export async function drainWindow(window, streams, now = hostMilliseconds) {
  const names = window.index ? ["A", "B", "serial", "publications", "captures"] :
    ["A", "serial", "publications", "captures"];
  await Promise.all(names.map(async name => {
    for await (const record of streams[name]) {
      const arrival = now();
      if (name === "A" || name === "B") {
        window[name].events.push({ ...record, arrival });
      } else if (name === "serial") {
        window.serial.push({ ...record, at: arrival });
      } else {
        window[name].push({ ...record, arrival });
      }
    }
  }));
  return window;
}
