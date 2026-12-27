// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Capture the actual compile definitions of both instrumented translation
// units. An interrupted build must never leave an old selection usable.
export function loadBuildReport(commands, provenance) {
  const flags = ["network_bootstrap.c", "zenoh_carrier_scenario_device.c"].map(file => {
    const matches = commands.filter(entry => entry.file.endsWith("/" + file));
    if (matches.length !== 1) throw new Error("missing or ambiguous load build command for " + file);
    const args = matches[0].command.split(/\s+/);
    if (!args.includes("-DAXOLOTY_QUALIFICATION_CARRIER_SCENARIO=1")) throw new Error("expected a carrier scenario build");
    const timing = args.filter(arg => /^-DAXOLOTY_LOAD_TIMING(=|$)/.test(arg));
    if (timing.length && timing.join(" ") !== "-DAXOLOTY_LOAD_TIMING=1") throw new Error("unexpected timing definition");
    return timing.length === 1;
  });
  if (flags[0] !== flags[1]) throw new Error("inconsistent load timing build");
  return { image: { sha256: provenance.artifact.sha256 }, timing: flags[0] };
}

export function checkLoadBuild(report, selection = "0") {
  if (!/^[0-9a-f]{64}$/.test(report?.image?.sha256) ||
      !["0", "1"].includes(selection) || report.timing !== (selection === "1")) {
    throw new Error("missing or mismatched AXOLOTY_LOAD_TIMING build report");
  }
  return report;
}

// Optional diagnostics only. Host and device clocks have unrelated origins.
// Compare adjacent intervals, never their absolute timestamps. Each entry
// joins four current publishes with the previous report, polls, other UART
// output, flush and delay. A positive hostMinusDevice can include buffering
// as well as host scheduling. A negative one is possible on a batched read.
// extraBytes counts extra ASCII after boot, assuming one LF per retry.
export function loadTiming() {
  const intervals = [], retries = [], maximaUs = {};
  let previous, lastRead, readPause = 0, readCall = 0, extraBytes = 0;
  function maximum(name, value) {
    maximaUs[name] = Math.max(maximaUs[name] ?? 0, value);
  }

  // Include empty attempts. An idle UART with a responsive polling loop has
  // many short pauses, even when no complete line arrives for seconds.
  function onRead(startUs, endUs) {
    if (lastRead !== undefined) readPause = Math.max(readPause, startUs - lastRead);
    readCall = Math.max(readCall, endUs - startUs);
    lastRead = endUs;
  }

  function retry(line) {
    const match = /^load:retry (\d+) (\d+) (\d+)$/.exec(line);
    if (!match) throw new Error("malformed retry timing");
    const [index, startUs, durationUs] = match.slice(1).map(Number);
    if (index !== retries.length + 1 || index > 32 || startUs + durationUs > 0xffffffff)
      throw new Error("invalid retry timing");
    retries.push({ index, startUs, durationUs });
    maximum("retry", durationUs);
    extraBytes += line.length + 1;
  }

  function burst(first, suffix, hostUs) {
    const values = suffix?.split(" ");
    if (values?.length !== 14 || !values.every(v => /^\d+$/.test(v) && Number(v) <= 0xffffffff))
      throw new Error("malformed burst timing");
    const [deviceUs, p0, p1, p2, p3, count, q0, q1, q2, q3, tx, output, flush, sleep] = values.map(Number);
    const publish = [p0, p1, p2, p3], polls = [q0, q1, q2, q3];
    if (count > 4 || polls.slice(count).some(Boolean) || (first === 1) !== (count === 0))
      throw new Error("invalid poll timing");
    const poll = polls.slice(0, count);
    const tail = { tx, output, flush, sleep };
    const timing = { first, hostUs, deviceUs, publish, poll, ...tail, readPause, readCall,
      readToLedger: hostUs - lastRead };
    maximum("publish", Math.max(...publish));
    if (previous) {
      const hostGap = hostUs - previous.hostUs, deviceGap = deviceUs - previous.deviceUs;
      const measured = [...publish, ...poll, ...Object.values(tail)].reduce((a, b) => a + b, 0);
      // Driver calls execute on another task and can overlap these intervals.
      const remainder = deviceGap - measured;
      if (remainder < 0 || first !== previous.first + 4) throw new Error("inconsistent burst timing");
      Object.assign(timing, { hostGap, deviceGap, remainder, hostMinusDevice: hostGap - deviceGap });
      for (const [name, value] of Object.entries({ hostGap, deviceGap, remainder, ...tail,
        poll: Math.max(...poll), readPause, readCall, readToLedger: timing.readToLedger })) maximum(name, value);
    }
    extraBytes += " time ".length + suffix.length;
    intervals.push(timing);
    previous = timing;
    readPause = readCall = 0;
  }

  function report(attempts) {
    // Preserve a pending host pause even if the capture ends without another burst.
    return { maximaUs, intervals, retries, attempts, missingRetries: Math.max(0, attempts - retries.length),
      extraBytes, pendingReadPauseUs: readPause, pendingReadCallUs: readCall };
  }
  return { onRead, burst, retry, report };
}
