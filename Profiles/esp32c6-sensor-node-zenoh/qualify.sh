#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Qualify the esp32c6-sensor-node-zenoh profile with every check its certificate
# requires. The shared runner documents the environment and the exit status. This
# profile has no smoke corpus and does not use flash.sh.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)

SENSOR_PROFILE=esp32c6-sensor-node-zenoh
export SENSOR_PROFILE
exec "$repo_root/Tests/embedded/qualify-sensor-node.sh"
