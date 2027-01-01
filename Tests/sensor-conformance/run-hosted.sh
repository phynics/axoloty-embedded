#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
set -euo pipefail
if [[ $# != 1 ]]; then echo "usage: $0 firmware.jsonl" >&2; exit 64; fi
trace=$(realpath "$1")
cd "$(dirname "$0")/../.."
here=Tests/sensor-conformance
export AXOLOTY_SCRATCH=${AXOLOTY_SCRATCH:-"$PWD/.axoloty"}
AXOLOTY_WIRE_PROFILE='' AXOLOTY_STRICT_CORE=1 Tools/prepare-core.sh >&2
report="$AXOLOTY_SCRATCH/core-preparation.json"
core=$(node -p 'require(process.argv[1]).core.sourceDir' "$report")
export AXOLOTY_SOURCE_DIR="$core"
# Core 1.10 includes the experimental limits. Exercise startup rejection
# and peer retention unless explicitly replaying an older consumer.
export AXOLOTY_HOSTED_PUBLICATION_LIMITS=${AXOLOTY_HOSTED_PUBLICATION_LIMITS:-1}
stage="$AXOLOTY_SCRATCH/hosted-conformance"
mkdir -p "$stage/Sources/HostedConformance"
cp "$here/hosted/Package.swift" Tests/zenoh-host-peer/Package.resolved "$stage/"
cp "$here/hosted/Sources/HostedConformance/HostedConformance.swift" "$stage/Sources/HostedConformance/"
build=(swift build --package-path "$stage" --disable-automatic-resolution -j 3)
"${build[@]}" --product HostedConformance >&2
bin=$("${build[@]}" --show-bin-path)
node "$here/hosted.mjs" "$trace" "$report" "$bin/HostedConformance"
