#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
set -euo pipefail
cd "$(dirname "$0")/../.."
here=Tests/sensor-conformance
case "${1:-}" in
    --oracle|--compare) exec node "$here/check.mjs" "$@" ;;
    ""|--encoding) ;;
    *) echo "usage: $0 [--encoding | --oracle | --compare traces.jsonl]" >&2; exit 64 ;;
esac

# Use the preparation contract for both profiles, including explicit previews.
export AXOLOTY_SCRATCH=${AXOLOTY_SCRATCH:-"$PWD/.axoloty"}
AXOLOTY_WIRE_PROFILE='' AXOLOTY_STRICT_CORE=1 Tools/prepare-core.sh >&2
report="$AXOLOTY_SCRATCH/core-preparation.json"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app=Applications/sensor-node/main
swift=(swiftc -enable-experimental-feature Lifetimes -parse-as-library)
plugin=$(node -p 'const m = require(process.argv[1]).staticRuntimeMacro; m.executable+"#"+m.pluginModule' "$report")

# The startup macro generates an ABI entry we never call. Keep the actual
# profile selection, runtime and frame handler, including file-private access.
sed '/^@EmbeddedApplication$/d' "$app/SensorNodeApplication.swift" > "$work/Application.swift"
cat "$app/SensorNodeSession.swift" "$here/Discover.swift" "$here/Boundaries.swift" "$here/Encoding.swift" "$here/Publishing.swift" > "$work/Session.swift"
python3 Tools/validate-composition.py --repo-root "$PWD" --app-manifest "$app/../app.json" \
    --emit-requirements "$work/Requirements.swift" >&2
for transport in zenoh mqtt; do
    out="$work/$transport"
    mkdir "$out"
    python3 Tools/validate-composition.py --repo-root "$PWD" \
        --profile "Profiles/esp32c6-sensor-node-$transport/profile.json" \
        --emit-carrier-bounds-header "$out/axoloty_carrier_bounds.h" >&2
    if [[ $transport == mqtt ]]; then
        json=$(node -p 'require(process.argv[1]).jsonCore.sourceDir' "$report")
        "${swift[@]}" -swift-version 6 -wmo -package-name IkigaJSON -module-name _JSONCore \
            -emit-module -emit-module-path "$out/_JSONCore.swiftmodule" -c \
            "$json"/*.swift "$json/Parser"/*.swift "$json/SIMD"/*.swift -o "$out/_JSONCore.o"
        validator=Transports/mqtt-espidf/main/mqtt_event_validation
    else
        validator=Transports/zenoh-pico/main/zenoh_sample_validation
    fi
    clang -I "$out" -c "$validator.c" -o "$out/validator.o"
    printf '#include "axoloty_application_entry_v1.h"\n#include "%s.h"\n' "$PWD/$validator" > "$out/bridge.h"
    for module in AxolotyWire AxolotyObjectModel AxolotyProtocol AxolotyCoatyModels AxolotyStaticRuntime; do
        dir=$(node -p 'require(process.argv[1]).portablePackages.find(p => p.name === process.argv[2]).sourcePath' "$report" "$module")
        flags=()
        if [[ $module == AxolotyStaticRuntime ]]; then flags=(-load-plugin-executable "$plugin"); fi
        "${swift[@]}" -swift-version 6 -wmo -module-name "$module" -I "$out" "${flags[@]}" \
            -emit-module -emit-module-path "$out/$module.swiftmodule" -c "$dir"/*.swift -o "$out/$module.o"
    done
    "${swift[@]}" -swift-version 5 -I "$out" -I Interop -import-objc-header "$out/bridge.h" \
        Sources/EmbeddedCapabilities/{EmbeddedCapabilities,EmbeddedApplicationDefinition,EmbeddedRequirements}.swift \
        "${validator%/*}/DiscoverInterest.swift" "$work"/*.swift "$app"/SensorNode{Messages,Metrics}.swift "$out"/*.o -o "$out/probe"
    "$out/probe" "$transport" encoding >&2
    "$out/probe" "$transport" publishing >&2
done
if [[ ${1:-} == --encoding ]]; then exit 0; fi
node "$here/check.mjs" --run "$work" "$report"
