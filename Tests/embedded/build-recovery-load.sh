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
trap 'rm -f "$AXOLOTY_NETWORK_CONFIG_HEADER" "$EMBEDDED_PROOF_ROOT/platform/main/axoloty_network_config.h"' EXIT
node "$repo_root/Tests/embedded/generate-network-config.mjs" "$AXOLOTY_NETWORK_CONFIG_HEADER"
"$repo_root/Profiles/esp32c6-zenoh/build.sh"
