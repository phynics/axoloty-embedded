#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
report=${AXOLOTY_PREPARATION_REPORT:-"$root/.axoloty/core-preparation.json"}
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
cp -R "$root"/{Applications,Platforms,Transports,Interop} .
git apply "$here/firmware.patch"
touch esp_attr.h
cat > axoloty_network_config.h <<'CONFIG'
#define AXOLOTY_NETWORK_CONFIGURED 1
static const char axoloty_runtime_identity[] = "";
static const char axoloty_mqtt_host[] = "127.0.0.1";
static const unsigned short axoloty_mqtt_port = 1883;
CONFIG

embedded="$root/Tests/embedded"
common=(-std=gnu17 -O2 -Wall -Wextra -Werror -include "$here/host.h"
        -I. -I"$here" -I"$embedded" -I"$embedded/mqtt-carrier-stubs"
        -IPlatforms/esp32c6-idf/main -I"$embedded/fixtures/rom-console"
        "$here/sensor_probes.c" "$here/check.c")
for transport in mqtt zenoh; do
    python3 "$root/Tools/validate-composition.py" --repo-root "$root" \
        --profile "$root/Profiles/esp32c6-sensor-node-$transport/profile.json" \
        --emit-carrier-bounds-header "$work/axoloty_carrier_bounds.h" >/dev/null
    if [[ $transport == mqtt ]]; then
        mqtt=Transports/mqtt-espidf
        args=(-I"$mqtt/include" -I"$mqtt/main" "$mqtt/main/mqtt_carrier_espidf.c"
              "$mqtt/main/mqtt_event_validation.c" Platforms/esp32c6-idf/main/runtime_identity.c)
    else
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
        zenoh=Transports/zenoh-pico/main
        args=(-DTEST_ZENOH -I"$zenoh" -I"$facade" "$zenoh/carrier_diagnostics.c")
    fi
    "${CC:-clang}" "${common[@]}" "${args[@]}" -o check
    ./check | python3 "$here/check.py" "$transport"
done
