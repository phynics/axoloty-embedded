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
    preview=fb5530baf98abb8c9b139462b66f79a40578a53d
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
build=(swift build --package-path "$stage" --disable-automatic-resolution -j 4 "${flags[@]}")
"${build[@]}" --product WatchControls
tool="$("${build[@]}" --show-bin-path)/WatchControls"

# The parts are separate processes that mostly wait for a deadline. Run them
# side by side, then print their logs in order. REPEAT runs the set again.
logs="$stage/logs"
rm -rf "$logs"
mkdir -p "$logs"
mapfile -t parts < <("$tool")
[[ ${#parts[@]} -gt 0 ]] || { echo "sensor-watch: no parts to run" >&2; exit 1; }
for ((round = 1; round <= ${REPEAT:-1}; round++)); do
    pids=()
    for part in "${parts[@]}"; do
        "$tool" "$part" >"$logs/$part-$round.log" 2>&1 &
        pids+=($!)
    done
    failed=0
    for index in "${!parts[@]}"; do
        log="$logs/${parts[index]}-$round.log"
        if wait "${pids[index]}"; then
            [[ $round != 1 ]] || cat "$log"
        else
            failed=1
            cat "$log"
            echo "sensor-watch: ${parts[index]} failed in round $round" >&2
        fi
    done
    [[ $failed == 0 ]] || exit 1
    echo "sensor-watch: round $round of ${REPEAT:-1} passed (${parts[*]})"
done
