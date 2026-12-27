#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
# A uses the relay. B must have an independent path to the same router.
set -eu
script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH='' cd -- "$script_dir/../.." && pwd)
device_runner_name=run-presence-test
. "$script_dir/device-common.sh"
case "${1:-}" in
    ''|--build-only|--run-only) ;;
    *) echo "usage: run-presence-test.sh [--build-only|--run-only]" >&2; exit 64 ;;
esac
profile=esp32c6-zenoh
scratch=${AXOLOTY_SCRATCH:-"$repo_root/.axoloty"}
root_a=${EMBEDDED_PRESENCE_ROOT_A:-"$scratch/device/presence-a"}
root_b=${EMBEDDED_PRESENCE_ROOT_B:-"$scratch/device/presence-b"}
if [ "$root_a" = "$root_b" ]; then echo "presence: use separate build roots" >&2; exit 64; fi

if [ "${1:-}" != --build-only ]; then
    if [ -z "${AXOLOTY_DEVICE_PORT:-}" ] || [ -z "${EMBEDDED_DEVICE_B:-}" ] ||
       [ -z "${SENSOR_OUTAGE_STOP_COMMAND:-}" ] || [ -z "${SENSOR_OUTAGE_START_COMMAND:-}" ]; then
        echo "presence: require AXOLOTY_DEVICE_PORT, EMBEDDED_DEVICE_B and SENSOR_OUTAGE_{STOP,START}_COMMAND" >&2
        exit 69
    fi
    if [ "$(realpath "$AXOLOTY_DEVICE_PORT")" = "$(realpath "$EMBEDDED_DEVICE_B")" ]; then
        echo "presence: two distinct boards required" >&2
        exit 64
    fi
fi

build_role() {
    role=$1
    root=$2
    clear_run_results "$root/working-evidence"
    AXOLOTY_NETWORK_PROFILE="$profile" AXOLOTY_DEVICE_ROLE="$role" AXOLOTY_AGENT_SCENARIO=presence-expiry \
        AXOLOTY_ZENOH_HOST="$3" AXOLOTY_ZENOH_PORT="$4" \
        node "$script_dir/generate-network-config.mjs" "$root/axoloty_network_config.h"
    AXOLOTY_PROOF_RUN_ID="${AXOLOTY_PROOF_RUN_ID:-presence}-$role" \
        EMBEDDED_PROOF_ROOT="$root" EMBEDDED_BUILD_DIR="$root/build" \
        EMBEDDED_EVIDENCE_DIR="$root/working-evidence" \
        AXOLOTY_NETWORK_CONFIG_HEADER="$root/axoloty_network_config.h" \
        "$repo_root/Profiles/$profile/build.sh"
}

cleanup() {
    for root in "$root_a" "$root_b"; do
        rm -f "$root/axoloty_network_config.h" "$root/platform/main/axoloty_network_config.h"
    done
}

if [ "${1:-}" != --run-only ]; then
    require_network_env "$profile"
    if [ -z "${PRESENCE_RELAY_PORT:-}" ]; then echo "presence: require PRESENCE_RELAY_PORT" >&2; exit 69; fi
    trap cleanup EXIT
    build_role A "$root_a" "${PRESENCE_RELAY_HOST:-$AXOLOTY_ZENOH_HOST}" "$PRESENCE_RELAY_PORT"
    build_role B "$root_b" "$AXOLOTY_ZENOH_HOST" "${AXOLOTY_ZENOH_PORT:-7447}"
    cleanup
    trap - EXIT
fi
if [ "${1:-}" = --build-only ]; then exit 0; fi
load_esptool
write_device_manifest "$AXOLOTY_DEVICE_PORT" "$root_a/working-evidence"
write_device_manifest "$EMBEDDED_DEVICE_B" "$root_b/working-evidence"
node "$script_dir/run-presence-test.mjs" "$esptool" "$root_a" "$root_b"
