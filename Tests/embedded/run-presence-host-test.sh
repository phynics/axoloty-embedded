#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
# Build the device presence loop's protocol operations against prepared Core.
set -eu
here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
root=$(CDPATH='' cd -- "$here/../.." && pwd)
app=$root/Applications/device-smoke-agent/main
for tool in node swiftc; do
    command -v "$tool" >/dev/null || exit 69
done
scratch=${AXOLOTY_SCRATCH:-"$root/.axoloty"}
report=$scratch/core-preparation.json
if [ ! -f "$report" ]; then
    # The shared report also serves the JSON host checks.
    AXOLOTY_WIRE_PROFILE='' "$root/Tools/prepare-core.sh"
fi
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for module in AxolotyWire AxolotyObjectModel AxolotyProtocol AxolotyCoatyModels AxolotyStaticRuntime; do
    source_dir=$(node -e 'process.stdout.write(require(process.argv[1]).portablePackages.find(p => p.name === process.argv[2]).sourcePath)' "$report" "$module")
    set --
    if [ "$module" = AxolotyStaticRuntime ]; then
        plugin=$(node -e 'const m = require(process.argv[1]).staticRuntimeMacro; process.stdout.write(m.executable+"#"+m.pluginModule)' "$report")
        set -- -load-plugin-executable "$plugin"
    fi
    swiftc -swift-version 6 -enable-experimental-feature Lifetimes -parse-as-library -wmo \
        -module-name "$module" -I "$work" "$@" -emit-module -emit-module-path "$work/$module.swiftmodule" \
        -c "$source_dir"/*.swift -o "$work/$module.o"
done
swiftc -swift-version 5 -enable-experimental-feature Lifetimes -parse-as-library \
    -DAXOLOTY_PRESENCE_CHECK -I "$work" "$work"/*.o "$app/StaticDeviceAgent.swift" \
    "$app/DeviceSmokeSeam.swift" "$app/PresenceSession.swift" "$app/PresenceCheck.swift" "$here/presence-host-test.swift" -o "$work/test"
"$work/test"
