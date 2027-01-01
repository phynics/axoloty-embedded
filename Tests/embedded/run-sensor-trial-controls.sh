#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Run the offline sensor trial checks: the concurrent capture test, then every
# scripted control through the public runner (docs/sensor-trial.md). The runner
# test fails on any control whose verdict differs from its expectation. It
# needs no board, broker, or Core checkout.
#
# The runner writes only to a new directory. This check gives it one under a
# temporary directory and removes it afterwards; run the runner test by hand
# to keep the traces.
#
# Exit status: 0 passed, 1 failed, 69 a required tool is missing.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
trial="$script_dir/sensor-trial"

for tool in node git; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "run-sensor-trial-controls: $tool is required" >&2
        exit 69
    }
done

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

node "$trial/test-capture.mjs"
node "$trial/test-runner.mjs" "$work/controls"
