#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Flash a previously built firmware image and validate its serial smoke
# protocol. Device privileges are supplied by the outer runner. This script
# never invokes sudo or rebuilds the firmware.
#
# The board is named by AXOLOTY_DEVICE_PORT or EMBEDDED_DEVICE; it is never
# guessed. The default proof workspace follows AXOLOTY_PROFILE_DIR
# (<scratch>/firmware-<profile>), so a profile flash reads that profile's own
# image — provided the caller names the profile or its own workspace. A
# direct invocation with neither is refused below: the legacy shared default
# could hold any profile's image, and flashing it would be a guess.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
platform_dir=$(CDPATH='' cd -- "$script_dir/.." && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)

scratch=${AXOLOTY_SCRATCH:-"$repo_root/.axoloty"}
proof_run_id=${AXOLOTY_PROOF_RUN_ID:-manual}
# shellcheck source=profile-build-env.sh
. "$script_dir/profile-build-env.sh"
default_proof_root=$(axoloty_default_proof_root "$scratch")
proof_root=${EMBEDDED_PROOF_ROOT:-"$default_proof_root"}
build_dir=${EMBEDDED_BUILD_DIR:-"$proof_root/build"}
evidence_dir=${EMBEDDED_EVIDENCE_DIR:-"$proof_root/working-evidence"}
build_project_dir=${EMBEDDED_BUILD_PROJECT:-"$proof_root/platform"}
manifest="$evidence_dir/preparation.json"
device=${AXOLOTY_DEVICE_PORT:-${EMBEDDED_DEVICE:-}}
serial_log="$evidence_dir/swift-smoke-log.txt"
smoke_result="$evidence_dir/swift-smoke-result.json"
corpus_manifest="${AXOLOTY_CORPUS_MANIFEST:-}"
# The monitor ends at the completion record, so the deadline only bounds a run
# that never finishes. Measured on 2026-11-01 from the monitor start to the
# completion record: Zenoh network test 59 s, MQTT network test 125 s (its JSON
# image runs the on-device benchmark before the summary). 240 s leaves the
# slower run about 1.9 times its need.
deadline=${EMBEDDED_DEADLINE:-240}

# A direct invocation that names no profile and no explicit workspace would
# fall back to the legacy shared proof root, which can hold any profile's
# image. Refuse that ambiguity before touching any board: profile wrappers
# (qualify.sh) set AXOLOTY_PROFILE_DIR, and callers with their own workspace
# (run-network-test.sh) set EMBEDDED_PROOF_ROOT explicitly. Either suffices. A
# profile directory that names no profile, such as ".", resolves to the shared root
# too, so compare the resolved root with the one an unset profile gives.
shared_proof_root=$(AXOLOTY_PROFILE_DIR='' axoloty_default_proof_root "$scratch")
if [ -z "${EMBEDDED_PROOF_ROOT:-}" ] && [ "$default_proof_root" = "$shared_proof_root" ]; then
    echo "error: refusing the shared default proof workspace with no profile selection; flash through Profiles/<name>/qualify.sh or set EMBEDDED_PROOF_ROOT explicitly" >&2
    exit 64
fi

# Never allow a previous attempt's device or GO records to survive a retry. This
# comes before every other refusal: a caller that records a refused flash must not
# find the previous one's result or checksum. Above, no workspace was named.
rm -f -- "$evidence_dir/device-manifest.json" "$evidence_dir/device-info-raw.txt" \
    "$evidence_dir/flash.log" "$evidence_dir/swift-smoke-log.txt" \
    "$evidence_dir/swift-smoke-result.json" "$evidence_dir/go-proof.json" \
    "$evidence_dir/flashed-provenance.json"

if [ -z "$device" ]; then
    echo "error: AXOLOTY_DEVICE_PORT is unset; name the board explicitly" >&2
    exit 64
fi
if [ ! -e "$device" ]; then
    echo "error: serial device is unavailable: $device" >&2
    exit 1
fi
if [ ! -f "$manifest" ] || [ ! -f "$build_dir/flash_args" ] || \
    [ ! -s "$build_dir/axoloty-swift.bin" ] || [ ! -f "$evidence_dir/build-provenance.json" ]; then
    echo "error: proof build metadata or axoloty-swift.bin is missing; run the build target first" >&2
    exit 1
fi
if [ -z "$corpus_manifest" ] && [ -n "${AXOLOTY_APPLICATION_DIR:-}" ]; then
    corpus_manifest="$AXOLOTY_APPLICATION_DIR/fixtures/manifest.json"
fi
if [ -z "$corpus_manifest" ] || [ ! -f "$corpus_manifest" ]; then
    echo "error: AXOLOTY_CORPUS_MANIFEST must name the corpus manifest" >&2
    exit 64
fi

idf_root=${IDF_PATH:-/opt/esp/idf}
# shellcheck source=/dev/null
. "$idf_root/export.sh" >/dev/null 2>&1

mkdir -p "$evidence_dir"
set +e
chip_info=$(esptool.py --chip esp32c6 --port "$device" --after no_reset chip_id 2>&1)
chip_status=$?
set -e
printf '%s\n' "$chip_info" > "$evidence_dir/device-info-raw.txt"
if [ "$chip_status" -ne 0 ] || ! printf '%s\n' "$chip_info" | grep -Eiq 'ESP32-C6'; then
    echo "error: selected device is not an ESP32-C6 (see $evidence_dir/device-info-raw.txt)" >&2
    exit 1
fi
node "$script_dir/write-device-manifest.mjs" \
    "$device" "$evidence_dir/device-info-raw.txt" "$evidence_dir/device-manifest.json"

# Only the recorded image may reach the board. Flash a private copy of the build
# that was checked, so a file replaced after the check cannot reach it, and take
# the proof below from the same copy. The image can hold credentials.
stage_dir=$(mktemp -d "${TMPDIR:-/tmp}/axoloty-flash.XXXXXX")
trap 'rm -rf "$stage_dir"' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
node "$script_dir/verify-flash-image.mjs" "$build_dir" "$evidence_dir/build-provenance.json" "$stage_dir"
if ! (
    cd "$stage_dir"
    python3 "$idf_root/components/esptool_py/esptool/esptool.py" \
        --chip esp32c6 --port "$device" \
        --before default_reset --after no_reset write_flash @flash_args
) > "$evidence_dir/flash.log" 2>&1; then
    cat "$evidence_dir/flash.log" >&2
    echo "error: flashing failed for $device" >&2
    exit 1
fi
# What reached the board, for a caller that writes its own record.
cp "$stage_dir/build-provenance.json" "$evidence_dir/flashed-provenance.json"

echo "== monitor (deadline ${deadline}s, smoke protocol) =="
set +e
monitor_end=failed
monitor_started=$(date +%s)
if command -v script >/dev/null 2>&1; then
    # The monitor requires a TTY on stdin. `script` supplies a bounded
    # pseudo-terminal while keeping the captured stream file-oriented for the
    # JSONL validator.
    : > "$serial_log"
    timeout --foreground "$deadline" script -q -e -c \
        "exec idf.py -C '$build_project_dir' -B '$build_dir' -p '$device' monitor" \
        /dev/null > "$serial_log" 2>&1 &
    monitor_pid=$!
    # Stop as soon as the device prints its completion record: the validator
    # reads nothing after it, and waiting out the deadline hides how long a run
    # needs. Print the second each stage first appears, so the time budget of a
    # run is read from the log and not guessed.
    seen_boot=0; seen_ip=0; seen_disconnect=0; seen_summary=0
    while kill -0 "$monitor_pid" 2>/dev/null; do
        now=$(( $(date +%s) - monitor_started ))
        if [ "$seen_boot" = 0 ] && grep -q '"caseId":"boot"' "$serial_log" 2>/dev/null; then seen_boot=1; echo "== monitor +${now}s: boot record"; fi
        if [ "$seen_ip" = 0 ] && grep -q '"caseId":"network:ip"' "$serial_log" 2>/dev/null; then seen_ip=1; echo "== monitor +${now}s: network:ip"; fi
        if [ "$seen_disconnect" = 0 ] && grep -q '"caseId":"network:disconnect"' "$serial_log" 2>/dev/null; then seen_disconnect=1; echo "== monitor +${now}s: network:disconnect"; fi
        if [ "$seen_summary" = 0 ] && grep -q '"caseId":"summary"' "$serial_log" 2>/dev/null; then seen_summary=1; echo "== monitor +${now}s: summary record"; fi
        # The smoke protocol ends with its completion record; the C-only carrier
        # scenario stream ends with its summary step.
        if grep -Eq '("caseId":"completion"|"scenario":"axoloty-zenoh-carrier","step":"summary").*\}[[:space:]]*$' "$serial_log" 2>/dev/null; then
            echo "== monitor +${now}s: final record; stopping the monitor"
            monitor_end=completed
            # The record's last fields can still be in flight; let the line land.
            sleep 2
            kill "$monitor_pid" 2>/dev/null
            break
        fi
        sleep 1
    done
    wait "$monitor_pid" 2>/dev/null
    monitor_status=$?
    if [ "$monitor_end" = completed ]; then
        monitor_status=0
    elif [ "$monitor_status" -eq 124 ]; then
        monitor_end=deadline
    fi
else
    echo "error: the pinned image lacks the 'script' pseudo-terminal helper" >&2
    monitor_status=127
fi
monitor_elapsed=$(( $(date +%s) - monitor_started ))
set -e
# The selected transport's wire profile decides the smoke protocol: v2 drives
# the JSON vectors, v3 the CBOR vectors.
wire_profile=
if [ -n "${AXOLOTY_TRANSPORT_DIR:-}" ] && [ -f "$AXOLOTY_TRANSPORT_DIR/transport.json" ]; then
    wire_profile=$(node -e 'const t = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); process.stdout.write(typeof t.wireProfile === "string" ? t.wireProfile : "");' \
        "$AXOLOTY_TRANSPORT_DIR/transport.json")
fi
set +e
EMBEDDED_MONITOR_END="$monitor_end" EMBEDDED_MONITOR_ELAPSED="$monitor_elapsed" \
    AXOLOTY_WIRE_PROFILE="$wire_profile" AXOLOTY_CORPUS_MANIFEST="$corpus_manifest" \
    node "$script_dir/validate-smoke.mjs" "$serial_log" "$smoke_result" "$device" "$deadline"
validation_status=$?
set -e
if [ "$validation_status" -ne 0 ]; then
    echo "error: embedded-swift-smoke-v2 validation failed (see $smoke_result)" >&2
    exit "$validation_status"
fi
if [ "$monitor_status" -ne 0 ] && [ "$monitor_status" -ne 124 ]; then
    echo "error: ESP-IDF monitor failed with status $monitor_status" >&2
    exit 1
fi
# A caller that validates a different protocol than the shared smoke (the C-only
# carrier scenario) writes its own record and sets EMBEDDED_SKIP_GO_PROOF=1.
# The GO proof names the shared smoke identity, so writing it for another
# protocol would fail on that mismatch and print an error for a run that passed.
if [ "${EMBEDDED_SKIP_GO_PROOF:-0}" != 1 ]; then
    node "$script_dir/write-go-proof.mjs" \
        "$stage_dir/build-provenance.json" "$smoke_result" \
        "$evidence_dir/device-manifest.json" "$evidence_dir/go-proof.json" "$stage_dir/axoloty-swift.bin"
fi
echo "Firmware flash and smoke validation passed: $device"
