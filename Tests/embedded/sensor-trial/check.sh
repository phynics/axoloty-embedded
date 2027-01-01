#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# The hardware-free checks of the recovery trial (docs/sensor-trial.md): the
# judge with its controls and declared claims, the capture format, and the
# rig's trace assembly, serial adapter, serial port handling, access point cut
# and flash save and restore. They need Node 22 or later, python3 and stty.
#
# Exit status: 0 passed, 1 failed, 69 a required tool is missing.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
for tool in node python3 stty; do
    command -v "$tool" >/dev/null 2>&1 || { echo "sensor trial checks require '$tool'" >&2; exit 69; }
done
node -e 'process.exit(Number(process.versions.node.split(".")[0]) >= 22 ? 0 : 1)' || {
    echo "sensor trial checks require Node 22 or later" >&2
    exit 69
}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
node "$here/test-capture.mjs"
node "$here/test-runner.mjs" "$work/runner"
node "$here/test-declared.mjs"
node "$here/rig/test-trace.mjs"
node --test "$here/rig/test-serial.mjs"
node "$here/rig/test-wifi.mjs"
python3 "$here/rig/test-tty.py"
python3 "$here/rig/test-trial.py"
echo "sensor trial host checks passed"
