#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# Prepare the host tools of the recovery trial rig. No board is needed.
#
#   Tests/embedded/sensor-trial/rig/prepare.sh
#
# It provisions the pinned zenohd and zenoh-c, builds the read-only subscriber
# and the observer against the locked Core, and writes tools.json, which names
# each tool. Run it in the profile build environment: it needs swift, a C
# compiler, curl and unzip. The first run downloads the two pinned archives.
# AXOLOTY_TRIAL_ZENOHD_DIR and AXOLOTY_TRIAL_ZENOH_C_DIR name unpacked copies
# instead, for a host without network access.
#
# Output: $AXOLOTY_SCRATCH/sensor-trial/tools.json (default scratch: .axoloty).
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(git -C "$here" rev-parse --show-toplevel)
embedded="$root/Tests/embedded"
export AXOLOTY_SCRATCH=${AXOLOTY_SCRATCH:-"$root/.axoloty"}
stage="$AXOLOTY_SCRATCH/sensor-trial"
mkdir -p "$stage"

zenohd_dir=${AXOLOTY_TRIAL_ZENOHD_DIR:-$("$embedded/provision-zenohd.sh" "$AXOLOTY_SCRATCH/zenohd")}
zenoh_c=${AXOLOTY_TRIAL_ZENOH_C_DIR:-$("$embedded/provision-zenoh-c.sh" "$AXOLOTY_SCRATCH/zenoh-host")}
version=$("$zenohd_dir/zenohd" --version)
grep -q 'zenohd v1\.10\.2' <<< "$version" || {
    echo "error: $zenohd_dir/zenohd is not zenohd 1.10.2" >&2
    exit 1
}

# The subscriber is the repository's own line client. The trial uses it only to
# read. The rehearsal also uses it as its synthetic device.
"${CC:-clang}" -std=c11 -Wall -Wextra -Werror -o "$stage/zenoh-frame-io" "$embedded/zenoh-frame-io.c" \
    -I"$zenoh_c/include" -L"$zenoh_c/lib" -lzenohc -Wl,-rpath,"$zenoh_c/lib"

"$root/Tests/sensor-trial-observer/build.sh" "$stage/observer" "$zenoh_c"

python3 - "$stage/tools.json" "$zenohd_dir/zenohd" "$stage/zenoh-frame-io" "$stage/observer" <<'PY'
import json, pathlib, sys
out, zenohd, subscriber, observer = sys.argv[1:]
tools = {"zenohd": zenohd, "subscriber": subscriber, "observer": observer + "/run",
         "observerBinary": observer + "/Observer"}
for role, path in tools.items():
    assert pathlib.Path(path).is_file(), role
pathlib.Path(out).write_text(json.dumps(tools, indent=2) + "\n")
print("sensor trial tools:", out)
PY
