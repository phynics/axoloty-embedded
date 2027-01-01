#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Regression check for the Embedded Swift UnicodeDataTables/.got.plt linker
# integration. Moved from the pre-split Axoloty Swift linker probe check.
# Builds the profile firmware with AXOLOTY_SWIFT_UNICODE_LINKER_PROBE=ON and
# inspects the linked image. Needs the ESP-IDF toolchain, no board.
#
# Exit status: 0 passed, 1 failed, 69 required tool missing.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)
profile=${1:-esp32c6-mqtt}
profile_dir="$repo_root/Profiles/$profile"

if [ ! -x "$profile_dir/build.sh" ]; then
    echo "EMBEDDED SWIFT LINKER FAIL: profile has no executable build.sh: $profile" >&2
    exit 64
fi

idf_root=${IDF_PATH:-/opt/esp/idf}
if [ ! -f "$idf_root/export.sh" ]; then
    echo "embedded swift linker check requires ESP-IDF at $idf_root" >&2
    exit 69
fi
# shellcheck source=/dev/null
. "$idf_root/export.sh" >/dev/null 2>&1
if ! command -v idf.py >/dev/null 2>&1; then
    echo "embedded swift linker check requires idf.py after ESP-IDF activation" >&2
    exit 69
fi

proof_run_id=${AXOLOTY_PROOF_RUN_ID:-swift-linker}
scratch=${AXOLOTY_SCRATCH:-"$repo_root/.axoloty"}
# The linker probe re-runs the configure in the profile's own build tree. A
# shared tree across profiles would probe the other profile's cached
# selection, so the default workspace is per profile.
proof_root=${EMBEDDED_PROOF_ROOT:-"$scratch/firmware-swift-linker-$profile"}
build_dir=${EMBEDDED_BUILD_DIR:-"$proof_root/build"}
project_dir="$proof_root/platform"

# Assemble the profile's firmware project first. The build refuses to run
# without Core preparation and writes the project under the proof root.
AXOLOTY_PROOF_RUN_ID="$proof_run_id" \
    EMBEDDED_PROOF_ROOT="$proof_root" \
    EMBEDDED_BUILD_DIR="$build_dir" \
    EMBEDDED_EVIDENCE_DIR="$proof_root/working-evidence" \
    "$profile_dir/build.sh"

# Re-run in the same build tree with the probe enabled. The reconfigure runs
# the requirements pass again, and that pass reads the environment, not the
# CMake cache the first build populated. Export every value it needs, or it
# fails with "AXOLOTY_PREPARATION_REPORT is required" or
# "AXOLOTY_APPLICATION_DIR is required" from a tree it just built.
report="$proof_root/working-evidence/preparation.json"
if [ ! -f "$report" ]; then
    echo "EMBEDDED SWIFT LINKER FAIL: no Core preparation report at $report" >&2
    exit 1
fi
application=$(node -e 'const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(p.application);' \
    "$profile_dir/profile.json")
transport=$(node -e 'const p = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(p.transport);' \
    "$profile_dir/profile.json")
export AXOLOTY_PREPARATION_REPORT="$report"
# The staged SDK wrapper in $project_dir finds the common Core helper only
# through the repository root, and the zenoh_pico component reads the profile
# directory the same way. Profiles/<name>/build.sh exports both for its own
# idf.py run; this script's idf.py run needs them too, or the requirements pass
# fails with "Core helper is missing".
export AXOLOTY_REPOSITORY_ROOT="$repo_root"
export AXOLOTY_PROFILE_DIR="$profile_dir"
# The main component's requirements pass also reads the host macro plugin from
# the environment. The build above already produced it; this finds the same
# path (the bootstrap is idempotent) the way platform build.sh does.
if [ -z "${AXOLOTY_EMBEDDED_MACRO_PLUGIN:-}" ]; then
    AXOLOTY_EMBEDDED_MACRO_PLUGIN=$(AXOLOTY_SCRATCH="$scratch" \
        sh "$repo_root/Tools/build-embedded-macro.sh")
fi
export AXOLOTY_EMBEDDED_MACRO_PLUGIN
export AXOLOTY_APPLICATION_DIR="$repo_root/Applications/$application"
export AXOLOTY_TRANSPORT_DIR="$repo_root/Transports/$transport"
if [ "$transport" = "zenoh-pico" ]; then
    zenoh_report=${AXOLOTY_ZENOH_PICO_REPORT:-"$scratch/zenoh-pico-preparation.json"}
    if [ ! -f "$zenoh_report" ]; then
        echo "EMBEDDED SWIFT LINKER FAIL: no zenoh-pico preparation report at $zenoh_report" >&2
        exit 1
    fi
    AXOLOTY_ZENOH_PICO_REPORT=$(realpath -e -- "$zenoh_report")
    export AXOLOTY_ZENOH_PICO_REPORT
fi
# The publishing mode is one more value that the requirements pass reads from
# the environment only, and cmake/publishing.cmake refuses an unset one. The
# build above resolved the same default, so the reconfigure keeps its mode.
export AXOLOTY_EXPERIMENTAL_PUBLISHING="${AXOLOTY_EXPERIMENTAL_PUBLISHING:-off}"
cd "$project_dir" || exit 1
echo "== build (Unicode linker probe) =="
idf.py -B "$build_dir" \
    -DAXOLOTY_SWIFT_UNICODE_LINKER_PROBE=ON \
    build

elf="$build_dir/axoloty-swift.elf"
map="$build_dir/axoloty-swift.map"
sections="$build_dir/esp-idf/esp_system/ld/sections.ld"

test -f "$elf"
test -f "$map"
test -f "$sections"

nm_tool=${RISCV_NM:-riscv32-esp-elf-nm}
"$nm_tool" "$elf" | grep -q ' [TDR] _swift_stdlib_getNormData$'
"$nm_tool" "$elf" | grep -q ' [TDR] axoloty_unicode_linker_probe$'
grep -q 'libswiftUnicodeDataTables.a' "$map"
grep -q '\*(\.got \.got\.\* \.got\.plt \.got\.plt\.\*)' "$sections"
grep -q 'Swift UnicodeDataTables requires \.got/\.got\.plt' "$sections"
if grep -Eiq 'discarded output section.*\.got|orphan.*\.got' "$build_dir/log/"* 2>/dev/null; then
    echo "EMBEDDED SWIFT LINKER FAIL: GOT/PLT was discarded or orphaned" >&2
    exit 1
fi

echo "EMBEDDED SWIFT LINKER OK"
