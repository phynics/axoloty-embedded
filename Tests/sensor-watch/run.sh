#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch="${AXOLOTY_SCRATCH:-$PWD/.axoloty}"
report="$scratch/core-preparation.json"
core=$(python3 - "$report" <<'PY'
import json, subprocess, sys
with open(sys.argv[1]) as f:
    report = json.load(f)
with open("axoloty-core.lock.json") as f:
    revision = json.load(f)["core"]["revision"]
core = report["core"]
root = core["sourceDir"]
def git(*args):
    return subprocess.check_output(["git", "-C", root, *args], text=True).strip()
if (report.get("status") != "prepared" or core["dirty"] or core["sha"] != revision or
        git("rev-parse", "HEAD") != revision or git("status", "--porcelain")):
    sys.exit("watch controls require clean, locked Core from Tools/prepare-core.sh")
print(root)
PY
)
export AXOLOTY_SOURCE_DIR="$core"
# Keep the existing dependency pins and all SwiftPM state outside the checkout.
stage="$scratch/sensor-watch"
mkdir -p "$stage"
cp Tests/sensor-watch/Package.swift Tests/zenoh-host-peer/Package.resolved "$stage/"
ln -sfn "$PWD/Tests/sensor-watch/Sources" "$stage/Sources"
swift run --package-path "$stage" --disable-automatic-resolution -j 4 WatchControls
