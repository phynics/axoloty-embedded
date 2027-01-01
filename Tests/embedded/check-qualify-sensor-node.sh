#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# The sensor-node qualification must start every check a certificate requires.
# This runs both profiles' real qualify.sh in a throwaway copy of the harness
# whose device runners only note how they were started. No board, toolchain or
# network is used.
#
# Exit status: 0 passed, 1 failed, 69 required tool missing.

set -eu

command -v git >/dev/null 2>&1 || { echo "check-qualify-sensor-node: git is required" >&2; exit 69; }
real_root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/axoloty-qualify.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail() { echo "check-qualify-sensor-node: $*" >&2; exit 1; }

fake="$work/repo"
mkdir -p "$fake/Tests/embedded" "$work/bin"
git init -q "$fake"
cp "$real_root/Tests/embedded/qualify-sensor-node.sh" "$fake/Tests/embedded/"
# The network checks have their own test; here they pass.
printf 'require_network_env() { :; }\nrequire_broker_reachable() { :; }\n' >"$fake/Tests/embedded/device-common.sh"
for runner in run-sensor-node.sh run-largest-frame.sh; do
    cat >"$fake/Tests/embedded/$runner" <<'RUNNER'
#!/bin/sh
echo "$(basename "$0") $SENSOR_PROFILE mode=${SENSOR_MODE:-normal} cycles=${SENSOR_OUTAGE_CYCLES:-1}" >>"$STARTED"
[ "${SENSOR_MODE:-normal}:$(basename "$0")" != "${FAIL_CHECK:-}" ]
RUNNER
    chmod +x "$fake/Tests/embedded/$runner"
done
printf '#!/bin/sh\nexit 0\n' >"$work/bin/clang"
chmod +x "$work/bin/clang"
cat >"$work/bin/node" <<'NODE'
#!/bin/sh
[ "$1" = "$PWD/Tests/embedded/sensor-trial/qualify.mjs" ] && [ "${FAIL_REPLAY:-}" != 1 ]
NODE
chmod +x "$work/bin/node"

# Runs one profile's qualification and leaves its exit status in `status`.
qualify() {
    profile=$1
    shift
    mkdir -p "$fake/Profiles/$profile"
    cp "$real_root/Profiles/$profile/qualify.sh" "$fake/Profiles/$profile/"
    : >"$work/started"
    status=0
    # The inherited mode must not change which checks run.
    env PATH="$work/bin:$PATH" STARTED="$work/started" AXOLOTY_DEVICE_PORT=/dev/null AXOLOTY_SCRATCH="$work/scratch" \
        AXOLOTY_PREVIEW_CORE_REVISION= SENSOR_EXPECTED_MAC=00:00:00:00:00:00 SENSOR_HOST_PEER="$work/bin/clang" \
        SENSOR_OUTAGE_STOP_COMMAND=true SENSOR_OUTAGE_START_COMMAND=true ZENOH_C_DIR="$work" \
        SENSOR_TRIAL_RUN="$work" SENSOR_TRIAL_PROOF="$work" SENSOR_TRIAL_TOOLS="$work/bin/clang" SENSOR_TRIAL_SHA256=fixture \
        SENSOR_MODE=recovery SENSOR_OUTAGE_CYCLES=2 AXOLOTY_SENSOR_PROBES=0 FAIL_REPLAY=0 "$@" \
        "$fake/Profiles/$profile/qualify.sh" >"$work/log" 2>&1 || status=$?
}
expect_all_started() {
    cycles=6
    if [ "$profile" = esp32c6-sensor-node-zenoh ]; then cycles=100; fi
    printf '%s\n' "run-sensor-node.sh $profile mode=normal cycles=1" \
        "run-sensor-node.sh $profile mode=recovery cycles=$cycles" \
        "run-largest-frame.sh $profile mode=normal cycles=1" >"$work/expected"
    cmp -s "$work/expected" "$work/started" || { cat "$work/log" "$work/started" >&2; fail "$profile did not start every required check"; }
}

for name in esp32c6-sensor-node-mqtt esp32c6-sensor-node-zenoh; do
    qualify "$name"
    [ "$status" -eq 0 ] || { cat "$work/log" >&2; fail "$name exited $status after three passing checks"; }
    expect_all_started
    echo "ok   $name starts the runtime, recovery-cycles and largest-frame checks"

    for failing in normal:run-sensor-node.sh recovery:run-sensor-node.sh normal:run-largest-frame.sh; do
        qualify "$name" FAIL_CHECK="$failing"
        [ "$status" -eq 1 ] || fail "$name exited $status although $failing failed"
        expect_all_started
    done
    echo "ok   $name fails when one check fails, and still starts the others"

    qualify "$name" SENSOR_HOST_PEER=
    [ "$status" -eq 69 ] || fail "$name exited $status without a host peer, expected 69"
    [ ! -s "$work/started" ] || fail "$name started a check without a host peer"
    echo "ok   $name starts nothing when a capability is absent"
done

for input in SENSOR_TRIAL_RUN SENSOR_TRIAL_PROOF SENSOR_TRIAL_TOOLS SENSOR_TRIAL_SHA256; do
    qualify esp32c6-sensor-node-zenoh "$input="
    [ "$status" -eq 69 ] && [ ! -s "$work/started" ] || fail "missing $input must stop Zenoh before the first check"
done
for invalid in FAIL_REPLAY=1 AXOLOTY_SENSOR_PROBES=1; do
    qualify esp32c6-sensor-node-zenoh "$invalid"
    [ "$status" -eq 1 ] && [ ! -s "$work/started" ] || fail "$invalid must stop Zenoh before the first check"
done
qualify esp32c6-sensor-node-mqtt SENSOR_TRIAL_RUN= SENSOR_TRIAL_PROOF= SENSOR_TRIAL_TOOLS= SENSOR_TRIAL_SHA256= FAIL_REPLAY=1
[ "$status" -eq 0 ] || fail "MQTT unexpectedly required a Zenoh trial"
expect_all_started
echo "ok   only Zenoh requires the trial inputs before starting device checks"
