#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Run every check a sensor-node certificate requires on one board: the runtime
# soak, repeated carrier outages in one boot, and the largest frame. Each runner builds
# the release image, flashes it, writes the network settings separately, and writes
# docs/evidence/<profile>-<check>.json. A failed check does not stop the others.
#
# Environment:
#   SENSOR_PROFILE               the profile; Profiles/<profile>/qualify.sh sets it.
#   AXOLOTY_DEVICE_PORT          the board; it is never guessed.
#   SENSOR_EXPECTED_MAC          the MAC address of that board.
#   SENSOR_HOST_PEER             a compiled host peer.
#   SENSOR_OUTAGE_STOP_COMMAND, SENSOR_OUTAGE_START_COMMAND
#                                stop and start the router or broker.
#   AXOLOTY_WIFI_SSID, AXOLOTY_WIFI_PASSWORD, and AXOLOTY_ZENOH_HOST or
#   AXOLOTY_MQTT_HOST            the network settings to write to the board.
#   ZENOH_C_DIR                  a zenoh-c install, for a Zenoh profile.
#   SENSOR_TRIAL_RUN, SENSOR_TRIAL_PROOF, SENSOR_TRIAL_TOOLS, SENSOR_TRIAL_SHA256
#                                Zenoh only, see docs/sensor-trial.md.
#   AXOLOTY_SCRATCH              optional.
#
# Exit status: 0 all passed, 1 a check failed, 64 bad usage, 69 a capability is
# absent. A verification tier reports 69 as SKIP, never as a pass.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(CDPATH='' cd -- "$script_dir/../.." && pwd)
device_runner_name=qualify-sensor-node
# shellcheck source=device-common.sh
. "$script_dir/device-common.sh"

case "${SENSOR_PROFILE:-}" in
    esp32c6-sensor-node-mqtt) network=esp32c6-mqtt ;;
    esp32c6-sensor-node-zenoh) network=esp32c6-zenoh ;;
    *) echo "$device_runner_name: SENSOR_PROFILE must name a sensor-node profile" >&2; exit 64 ;;
esac
if [ -z "${AXOLOTY_DEVICE_PORT:-}" ]; then
    echo "error: AXOLOTY_DEVICE_PORT must name the board; it is never guessed" >&2
    exit 64
fi
if [ -n "${AXOLOTY_PREVIEW_CORE_REVISION:-}" ]; then
    echo "error: refusing to qualify a compatibility preview; a preview is not a compatibility claim" >&2
    exit 64
fi

# Every capability first, so a run never stops after some of its checks.
absent() { echo "$device_runner_name: $1; this run has none" >&2; exit 69; }
if [ -z "${SENSOR_HOST_PEER:-}" ] || [ ! -x "$SENSOR_HOST_PEER" ]; then
    absent "SENSOR_HOST_PEER must name a compiled host peer"
fi
[ -n "${SENSOR_EXPECTED_MAC:-}" ] || absent "SENSOR_EXPECTED_MAC must name the board's MAC address"
if [ -z "${SENSOR_OUTAGE_STOP_COMMAND:-}" ] || [ -z "${SENSOR_OUTAGE_START_COMMAND:-}" ]; then
    absent "SENSOR_OUTAGE_STOP_COMMAND and SENSOR_OUTAGE_START_COMMAND must stop and start the carrier"
fi
if [ "$network" = esp32c6-zenoh ]; then
    [ -d "${SENSOR_TRIAL_RUN:-}" ] || absent "SENSOR_TRIAL_RUN must name the private trial directory"
    [ -d "${SENSOR_TRIAL_PROOF:-}" ] || absent "SENSOR_TRIAL_PROOF must name the probe build directory"
    [ -f "${SENSOR_TRIAL_TOOLS:-}" ] || absent "SENSOR_TRIAL_TOOLS must name the rig tools file"
    [ -n "${SENSOR_TRIAL_SHA256:-}" ] || absent "SENSOR_TRIAL_SHA256 must name the recorded trial digest"
    [ -n "${ZENOH_C_DIR:-}" ] || absent "ZENOH_C_DIR must name a zenoh-c install"
    command -v clang >/dev/null 2>&1 || absent "clang is needed for the host helper"
    command -v node >/dev/null 2>&1 || absent "node is needed for trial replay"
    case "${AXOLOTY_SENSOR_PROBES:-0}" in
        0|OFF|off|FALSE|false) ;;
        *) echo "refusing to qualify a probe build" >&2; exit 1 ;;
    esac
    # The runtime check also flashes a board. Reject a bad bundle before
    # starting that check, then replay again against the recovery build.
    (cd "$repo_root" && node "$script_dir/sensor-trial/qualify.mjs") || exit 1
fi
require_network_env "$network"
require_broker_reachable "$network"

AXOLOTY_SCRATCH=${AXOLOTY_SCRATCH:-"$repo_root/.axoloty"}
export AXOLOTY_SCRATCH
# Only these settings select a check. An inherited one must not select another.
unset SENSOR_MODE SENSOR_OUTAGE_CYCLES SENSOR_DEADLINE_SECONDS

failed=''
run_check() {
    check=$1
    shift
    printf '\n== %s: %s\n' "$SENSOR_PROFILE" "$check"
    status=0
    env "$@" || status=$?
    if [ "$status" -ne 0 ]; then
        echo "$device_runner_name: $check failed (exit $status)" >&2
        failed="$failed $check"
    fi
}
run_check sensor-node-runtime "$script_dir/run-sensor-node.sh"
cycles=6
if [ "$network" = esp32c6-zenoh ]; then cycles=100; fi
run_check sensor-node-recovery-cycles SENSOR_MODE=recovery SENSOR_OUTAGE_CYCLES="$cycles" "$script_dir/run-sensor-node.sh"
run_check sensor-node-largest-frame "$script_dir/run-largest-frame.sh"

if [ -n "$failed" ]; then
    echo "$device_runner_name: not qualified; failed:$failed" >&2
    exit 1
fi
echo "$device_runner_name: every required check passed"
