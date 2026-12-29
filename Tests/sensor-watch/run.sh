#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
set -euo pipefail
cd "$(dirname "$0")/../.."
scratch="${AXOLOTY_SCRATCH:-$PWD/.axoloty}"
report="$scratch/core-preparation.json"
stage="$scratch/sensor-watch"
preview=""
flags=()
if [[ $# == 1 && $1 == --ordered-reader ]]; then
    preview=4871f943c6ff524d28a89781b051729d473c7596
    stage="$scratch/sensor-watch-ordered"
    flags=(-Xswiftc -DORDERED_READER)
elif [[ $# != 0 ]]; then
    echo "usage: $0 [--ordered-reader]" >&2
    exit 2
fi
core=$(python3 - "$report" "$preview" <<'PY'
import json, subprocess, sys
with open(sys.argv[1]) as f:
    report = json.load(f)
with open("axoloty-core.lock.json") as f:
    revision = sys.argv[2] or json.load(f)["core"]["revision"]
core = report["core"]
root = core["sourceDir"]
def git(*args):
    return subprocess.check_output(["git", "-C", root, *args], text=True).strip()
if (report.get("status") != "prepared" or core["dirty"] or core["sha"] != revision or
        git("rev-parse", "HEAD") != revision or git("status", "--porcelain")):
    sys.exit(f"watch controls require clean Core {revision} from Tools/prepare-core.sh")
print(root)
PY
)
export AXOLOTY_SOURCE_DIR="$core"
# Keep the existing dependency pins and all SwiftPM state outside the checkout.
mkdir -p "$stage"
cp Tests/sensor-watch/Package.swift Tests/zenoh-host-peer/Package.resolved "$stage/"
ln -sfn "$PWD/Tests/sensor-watch/Sources" "$stage/Sources"
swift run --package-path "$stage" --disable-automatic-resolution -j 4 "${flags[@]}" WatchControls
