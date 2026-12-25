#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
# Compile the real settings loader, with the configuration header the production
# build stages, against an in-memory NVS and check what it refuses. Also check
# that no firmware source erases NVS and that a private header is refused.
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

# An NVS error must be reported, never repaired by deleting the settings.
if grep -rnE '(nvs_flash_erase|nvs_erase|esp_partition_erase|esp_wifi_restore)[a-z_]*[[:space:]]*\(' \
    "$platform/main" "$repo_root/Transports" "$repo_root/Applications" "$repo_root/Interop"; then
    echo "network settings test: firmware may not erase NVS; it holds the network settings" >&2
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

# With compiled settings, as the smoke profiles have, the image is always ready.
cat > "$tmp/compiled.c" <<'C'
#include "network_settings.h"
#include "nvs.h"
#include <stdarg.h>
void stub_log_error(const char *tag, const char *format, ...) { (void)tag; (void)format; }
esp_err_t nvs_flash_init(void) { return ESP_ERR_NVS_NO_FREE_PAGES; }
int main(void) { return axoloty_network_settings_ready() == 1 && axoloty_network_storage_init() == 0 ? 0 : 1; }
C
"$compiler" -std=gnu11 -Wall -Wextra -Werror -I "$script_dir/fixtures/network-settings" -I "$platform/main" \
    "$platform/main/network_settings.c" "$tmp/compiled.c" -o "$tmp/compiled"
"$tmp/compiled"
