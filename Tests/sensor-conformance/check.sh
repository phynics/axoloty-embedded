#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Run the sensor conformance checks as one build-tier check (README.md):
#
#   1. the comparator and hosted-comparison unit tests, which need only Node;
#   2. the static driver, which compiles the real sensor session against the
#      prepared Core for both transports, runs the encoding and publishing
#      checks, and compares every observation with its fixture;
#   3. the hosted comparison of the trace that step 2 wrote.
#
# Steps 2 and 3 prepare Core in strict mode through Tools/prepare-core.sh and
# use AXOLOTY_SCRATCH as every other build-tier check does.
#
# Exit status: 0 passed, 1 a comparison failed, 69 a required tool is missing.
set -euo pipefail
cd "$(dirname "$0")/../.."
here=Tests/sensor-conformance

for tool in node python3 clang swift swiftc; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "sensor conformance: $tool is required" >&2
        exit 69
    }
done

node "$here/test-replay.mjs"
node "$here/test-hosted.mjs"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
echo "== sensor conformance: static driver" >&2
"$here/run.sh" > "$work/observations.jsonl"
echo "== sensor conformance: hosted comparison" >&2
"$here/run-hosted.sh" "$work/observations.jsonl" > "$work/comparison.jsonl"
echo "sensor conformance: $(wc -l < "$work/observations.jsonl") observations matched their fixtures and the hosted runtime"
