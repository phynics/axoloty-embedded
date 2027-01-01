#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# The host rehearsal of the recovery trial. It prepares the rig's tools, then
# runs the evidence gate against a real router outage and one full cycle of the
# real driver with the real observers, zenohd 1.10.2 and a synthetic device, on
# loopback only. It is a host check. It is not a device result.
#
# It needs swift, clang, Node 22 or later, python3, git, curl, unzip and
# pkg-config, and the locked Core. It takes about four minutes after the tools
# are built.
#
# Exit status: 0 passed, 1 failed, 69 a required tool or input is missing.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$here" rev-parse --show-toplevel)
for tool in swift clang node python3 git curl unzip pkg-config; do
    command -v "$tool" >/dev/null 2>&1 || { echo "sensor trial rehearsal requires '$tool'" >&2; exit 69; }
done
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' || {
    echo "sensor trial rehearsal requires Node 22 or later" >&2
    exit 69
}
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) ;;
    *) echo "sensor trial rehearsal: the pinned zenohd and zenoh-c archives are for Linux x86_64" >&2; exit 69 ;;
esac
export AXOLOTY_SCRATCH=${AXOLOTY_SCRATCH:-"$root/.axoloty"}
"$here/prepare.sh"
export AXOLOTY_TRIAL_TOOLS="$AXOLOTY_SCRATCH/sensor-trial/tools.json"
node "$here/test-network.mjs"
node "$here/rehearse.mjs"
