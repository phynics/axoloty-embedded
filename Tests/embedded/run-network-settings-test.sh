#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
# Compile the real settings loader, with the configuration header the production
# build stages, against an in-memory NVS and check what it refuses. Also check
# that this image never erases NVS, that an image with compiled settings still
# erases and retries, and that a private header is refused.
#
# Exit status: 0 passed, 1 failed, 69 no C compiler.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)
platform="$repo_root/Platforms/esp32c6-idf"
compiler=${CC:-}
if [ -z "$compiler" ]; then
    for candidate in cc clang gcc; do
        if command -v "$candidate" >/dev/null 2>&1; then compiler=$candidate; break; fi
    done
fi
if [ -z "$compiler" ] || ! command -v "$compiler" >/dev/null 2>&1; then
    echo "network settings test requires a C compiler ('$compiler')" >&2
    exit 69
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# An NVS error must not delete stored settings. Only network_settings.c may erase,
# and only with compiled settings: the test of settings in flash defines no erase
# function, so a call on that path does not link.
if grep -rnE --exclude=network_settings.c '(nvs_flash_erase|nvs_erase|esp_partition_erase|esp_wifi_restore)[a-z_]*[[:space:]]*\(' \
    "$platform/main" "$repo_root/Transports" "$repo_root/Applications" "$repo_root/Interop"; then
    echo "network settings test: only network_settings.c may erase NVS" >&2
    exit 1
fi

# shellcheck source=../../Platforms/esp32c6-idf/tools/profile-build-env.sh
. "$platform/tools/profile-build-env.sh"
mkdir -p "$tmp/project/main"
cp "$platform/main/network_bootstrap.c" "$platform/main/network_bootstrap.h" "$platform/main/network_settings.c" \
    "$platform/main/network_settings.h" "$platform/main/network_config_flash.h" "$tmp/project/main/"

# A private header would build an image that is not the release image.
: > "$tmp/private.h"
if axoloty_stage_network_config_header "$tmp/private.h" "$tmp/project" flash 2>"$tmp/refused.log"; then
    echo "network settings test: a build with settings in flash accepted a private header" >&2
    exit 1
fi
grep -q 'unset AXOLOTY_NETWORK_CONFIG_HEADER' "$tmp/refused.log"
[ ! -e "$tmp/project/main/axoloty_network_config.h" ]
axoloty_stage_network_config_header "" "$tmp/project" flash
[ "$AXOLOTY_NETWORK_STATE" = flash ]

"$compiler" -std=gnu11 -O1 -g -Wall -Wextra -Werror \
    -I "$script_dir/fixtures/network-settings" -I "$tmp/project/main" -I "$repo_root/Transports/zenoh-pico/main" \
    "$tmp/project/main/network_settings.c" "$repo_root/Transports/zenoh-pico/main/zenoh_endpoint.c" \
    "$script_dir/network-settings-test.c" -o "$tmp/network-settings-test"
"$tmp/network-settings-test"

# With compiled settings, as the smoke profiles have, the image is always ready, and
# a full partition or one with a newer format is erased once and opened again.
"$compiler" -std=gnu11 -Wall -Wextra -Werror -I "$script_dir/fixtures/network-settings" -I "$platform/main" \
    "$platform/main/network_settings.c" "$script_dir/network-settings-compiled-test.c" -o "$tmp/compiled"
"$tmp/compiled"
