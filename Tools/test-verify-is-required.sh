#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
# Drives the real is_required and may_skip functions from Tools/verify.sh over
# small cases: a required tier covers its tier:detail entries, an exact entry
# covers only itself, and --allow-skip excuses exactly the check it names. It
# needs only bash.
set -u
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
eval "$(sed -n '/^is_required() {/,/^}/p; /^may_skip() {/,/^}/p' "$repo_root/Tools/verify.sh")"
failures=0
check() {
    # shellcheck disable=SC2034  # read by the sourced is_required
    required_tiers=$1
    if is_required "$2"; then got=required; else got=optional; fi
    if [ "$got" != "$3" ]; then
        echo "FAIL: --require '${1# }' and '$2' gave $got, expected $3" >&2
        failures=$((failures + 1))
    fi
}
check ' device' device required
check ' device' device:esp32c6-mqtt required
check ' device' device:esp32c6-mqtt:gate required
check ' device' devices optional
check ' build:host-smoke' build optional
check ' build:host-smoke' build:host-smoke required
check ' build:host-smoke' build:other optional
check ' build:host-smoke' build:host-smoke-2 optional
check '' device optional
check ' build' build:static-storage:esp32c6-zenoh required

# --allow-skip never widens: it takes one exact check name, not a tier and not
# a prefix, so requiring a tier and excusing one check leaves the rest required.
check_skip() {
    # shellcheck disable=SC2034  # read by the sourced may_skip
    allowed_skips=$1
    if may_skip "$2"; then got=allowed; else got=refused; fi
    if [ "$got" != "$3" ]; then
        echo "FAIL: --allow-skip '${1# }' and '$2' gave $got, expected $3" >&2
        failures=$((failures + 1))
    fi
}
check_skip ' build:static-storage:esp32c6-sensor-node-mqtt' build:static-storage:esp32c6-sensor-node-mqtt allowed
check_skip ' build:static-storage:esp32c6-sensor-node-mqtt' build:static-storage:esp32c6-sensor-node-zenoh refused
check_skip ' build:static-storage:esp32c6-sensor-node-mqtt' build:static-storage refused
check_skip ' build' build:host-smoke refused
check_skip ' build:host-smoke' build refused
check_skip '' build:host-smoke refused
[ "$failures" -eq 0 ] || exit 1
echo "verify is_required and may_skip cases passed"
