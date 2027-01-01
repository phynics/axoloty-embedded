#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
#
# Host check of the AXOLOTY_SENSOR_PROBES build option. It needs a C compiler,
# Node, python3 and the Core preparation report. It proves four things without a
# device:
#
#   1. Every probe hook in the firmware sources is compiled only under the
#      option, and the transport objects reference no probe symbol without it.
#   2. The probes report the expected records for both carriers, from the real
#      transport sources compiled with the option.
#   3. The serial fixture of the trial rig is the output of the real probes.
#   4. The resource report handles both carriers and the trial journal.
#
# Exit status: 0 passed, 1 failed, 69 a required tool or input is missing.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
cc=${CC:-clang}
for tool in "$cc" python3 git nm node; do
    command -v "$tool" >/dev/null 2>&1 || { echo "sensor probe check requires '$tool'" >&2; exit 69; }
done
scratch=${AXOLOTY_SCRATCH:-"$root/.axoloty"}
report=${AXOLOTY_PREPARATION_REPORT:-"$scratch/core-preparation.json"}
[ -f "$report" ] || {
    echo "sensor probe check: Core preparation report is missing: $report" >&2
    exit 69
}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"

python3 "$here/check-guards.py" "$root"

cat > axoloty_network_config.h <<'CONFIG'
#define AXOLOTY_NETWORK_CONFIGURED 1
static const char axoloty_runtime_identity[] = "";
static const char axoloty_mqtt_host[] = "127.0.0.1";
static const unsigned short axoloty_mqtt_port = 1883;
CONFIG

facade=$(python3 - "$report" "$root/axoloty-core.lock.json" <<'PY'
import hashlib, json, pathlib, sys
report, lock = (json.loads(pathlib.Path(path).read_bytes()) for path in sys.argv[1:])
assert report["status"] == "prepared" and report["core"]["sha"] == lock["core"]["revision"]
path = pathlib.Path(report["zenohCore"]["facadeHeader"])
assert path.is_absolute() and path.resolve().is_relative_to(pathlib.Path(report["core"]["sourceDir"]).resolve())
assert hashlib.sha256(path.read_bytes()).hexdigest() == report["zenohCore"]["facadeHeaderSHA256"]
print(path.parent)
PY
)

embedded="$root/Tests/embedded"
platform="$root/Platforms/esp32c6-idf/main"
mqtt="$root/Transports/mqtt-espidf"
zenoh="$root/Transports/zenoh-pico/main"
host=(-std=gnu17 -O2 -Wall -Wextra -Werror -include "$here/host.h"
      -I"$work" -I"$here/stubs" -I"$here" -I"$embedded" -I"$embedded/mqtt-carrier-stubs"
      -I"$platform" -I"$embedded/fixtures/rom-console")

bounds() {
    python3 "$root/Tools/validate-composition.py" --repo-root "$root" \
        --profile "$root/Profiles/esp32c6-sensor-node-$1/profile.json" \
        --emit-carrier-bounds-header "$work/axoloty_carrier_bounds.h" >/dev/null
}

# Without the option a transport object must not reference a probe. A hook that
# lost its guard fails here, before any image build.
unprobed() {
    "$cc" "${host[@]}" "$@" -c -o unprobed.o
    nm unprobed.o > unprobed.symbols
    if grep -q 'sensor_probe' unprobed.symbols; then
        echo "error: ${*: -1} references a probe without AXOLOTY_SENSOR_PROBES" >&2
        exit 1
    fi
}

for transport in mqtt zenoh; do
    bounds "$transport"
    if [[ $transport == mqtt ]]; then
        unprobed -I"$mqtt/include" -I"$mqtt/main" "$mqtt/main/mqtt_carrier_espidf.c"
        args=(-I"$mqtt/include" -I"$mqtt/main" "$mqtt/main/mqtt_carrier_espidf.c"
              "$mqtt/main/mqtt_event_validation.c" "$platform/runtime_identity.c")
    else
        unprobed -I"$zenoh" -I"$facade" "$zenoh/zenoh_pico_queue.c"
        args=(-DTEST_ZENOH -I"$zenoh" -I"$facade" "$zenoh/carrier_diagnostics.c")
    fi
    "$cc" "${host[@]}" -DAXOLOTY_SENSOR_PROBES=1 "$here/sensor_probes.c" "$here/check.c" "${args[@]}" -o check
    ./check | tee "$transport.log" | python3 "$here/check.py" "$transport"
done

# The serial adapter of the trial rig is tested against this stream.
fixture="$embedded/sensor-trial/rig/fixtures/probe-serial.txt"
"$cc" "${host[@]}" -DAXOLOTY_SENSOR_PROBES=1 -I"$zenoh" "$zenoh/carrier_diagnostics.c" \
    "$here/sensor_probes.c" "$here/serial-fixture.c" -o serial-fixture
./serial-fixture > probe-serial.txt
if ! cmp -s probe-serial.txt "$fixture"; then
    if [ "${AXOLOTY_UPDATE_PROBE_FIXTURE:-0}" = 1 ]; then
        cp probe-serial.txt "$fixture"
        echo "updated $fixture"
    else
        diff -u "$fixture" probe-serial.txt >&2 || true
        echo "error: $fixture differs from the probe output; rerun with AXOLOTY_UPDATE_PROBE_FIXTURE=1 and review" >&2
        exit 1
    fi
fi
echo "sensor probe serial fixture matches the probe source"
node "$here/test-resources.mjs" mqtt zenoh
