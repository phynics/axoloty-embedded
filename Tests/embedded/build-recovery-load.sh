#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Private C carrier variant. The same build serves every impairment.
set -eu
repo_root=$(git rev-parse --show-toplevel)
: "${EMBEDDED_PROOF_ROOT:?name a dedicated absolute proof directory}"
: "${AXOLOTY_ZENOH_PORT:?name the relay listening port}"
export AXOLOTY_NETWORK_PROFILE=esp32c6-zenoh AXOLOTY_AGENT_SCENARIO=recovery-load
export AXOLOTY_QUALIFICATION_CARRIER_SCENARIO=1
export AXOLOTY_NETWORK_CONFIG_HEADER="$EMBEDDED_PROOF_ROOT/axoloty_network_config.h"
export EMBEDDED_BUILD_DIR="$EMBEDDED_PROOF_ROOT/build"
export EMBEDDED_EVIDENCE_DIR="$EMBEDDED_PROOF_ROOT/working-evidence"
rm -f "$EMBEDDED_EVIDENCE_DIR/recovery-load-build.json"
trap 'rm -f "$AXOLOTY_NETWORK_CONFIG_HEADER" "$EMBEDDED_PROOF_ROOT/platform/main/axoloty_network_config.h"' EXIT
node "$repo_root/Tests/embedded/generate-network-config.mjs" "$AXOLOTY_NETWORK_CONFIG_HEADER"
# Private diagnostic build only. The staged header also invalidates cached CMake selections.
case "${AXOLOTY_LOAD_TIMING:-0}" in
    0) ;;
    1) echo '#define AXOLOTY_LOAD_TIMING_BUILD 1' >> "$AXOLOTY_NETWORK_CONFIG_HEADER" ;;
    *) echo "AXOLOTY_LOAD_TIMING must be 0 or 1" >&2; exit 64 ;;
esac
"$repo_root/Profiles/esp32c6-zenoh/build.sh"
cd "$repo_root"
node --input-type=module <<'JS'
import fs from "node:fs";
import { checkLoadBuild, loadBuildReport } from "./Tests/embedded/recovery-load-timing.mjs";
const evidence = process.env.EMBEDDED_EVIDENCE_DIR;
const read = file => JSON.parse(fs.readFileSync(file, "utf8"));
const report = loadBuildReport(read(process.env.EMBEDDED_BUILD_DIR + "/compile_commands.json"),
  read(evidence + "/build-provenance.json"));
checkLoadBuild(report, process.env.AXOLOTY_LOAD_TIMING);
fs.writeFileSync(evidence + "/recovery-load-build.json", JSON.stringify(report), { flag: "wx" });
JS
