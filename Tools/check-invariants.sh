#!/usr/bin/env bash
# Mechanically enforces the ownership invariants stated in AGENTS.md.
#
# Every rule here exists because prose alone did not stop the mistake. A rule
# is the enforceable half of an invariant: when the invariant changes, change
# the rule in the same commit.
#
# Needs only bash, git, grep, and python3. It never compiles, flashes, or
# probes hardware, so it runs in every environment including CI and a
# toolchain-free checkout.
#
# Exit status: 0 all rules pass, 1 one or more violations, 2 bad usage.

set -uo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root" || exit 2

violations=0
checked=0
skipped=0

fail() {
    printf 'VIOLATION [%s] %s\n' "$1" "$2" >&2
    violations=$((violations + 1))
}

pass() {
    printf 'ok       [%s] %s\n' "$1" "$2"
    checked=$((checked + 1))
}

skip() {
    printf 'skipped  [%s] %s\n' "$1" "$2"
    skipped=$((skipped + 1))
}

# Tracked files only. An untracked scratch file is not a repository claim, and
# .axoloty/ holds the fetched Core checkout, which is never ours to judge.
tracked() {
    git ls-files -- "$@" 2>/dev/null | grep -v '^\.axoloty/' | while IFS= read -r file; do
        [ -e "$file" ] && printf '%s\n' "$file"
    done
}

# Source files under an axis directory, excluding documentation.
axis_sources() {
    tracked "$1" | grep -E '\.(swift|c|h|cpp|hpp|cmake|txt|yml|yaml|json|csv|defaults|sh)$' || true
}

CORE_MODULES='AxolotyWire AxolotyObjectModel AxolotyProtocol AxolotyCoatyModels AxolotyStaticRuntime'

# ---------------------------------------------------------------------------
# 1. The lock is well formed and authoritative.
# ---------------------------------------------------------------------------

lock_revision=''
if [ ! -f axoloty-core.lock.json ]; then
    fail lock 'axoloty-core.lock.json is missing'
else
    lock_report="$(python3 - axoloty-core.lock.json <<'PY'
import json, re, sys
try:
    with open(sys.argv[1]) as handle:
        document = json.load(handle)
except (OSError, ValueError) as error:
    print("ERR the lock is not readable JSON: %s" % error)
    raise SystemExit(0)
problems = []
if document.get("schemaVersion") != 1:
    problems.append("schemaVersion must be 1, found %r" % document.get("schemaVersion"))
core = document.get("core")
if not isinstance(core, dict):
    problems.append("core must be an object")
    core = {}
revision = core.get("revision", "")
if not re.fullmatch(r"[0-9a-f]{40}", str(revision)):
    problems.append("core.revision must be 40 lowercase hexadecimal characters, found %r" % revision)
if core.get("revisionFormat") != "git-commit-sha1":
    problems.append("core.revisionFormat must be git-commit-sha1")
if core.get("identity") != "phynics/axoloty":
    problems.append("core.identity must be phynics/axoloty, found %r" % core.get("identity"))
for field in ("url", "version", "consumerContractPath"):
    if not core.get(field):
        problems.append("core.%s is required" % field)
for problem in problems:
    print("ERR " + problem)
if not problems:
    print("REV " + revision)
PY
)"
    while IFS= read -r line; do
        case "$line" in
            ERR*) fail lock "${line#ERR }" ;;
            REV*) lock_revision="${line#REV }" ;;
        esac
    done <<< "$lock_report"
    [ -n "$lock_revision" ] && pass lock "Core revision ${lock_revision:0:12} is well formed"
fi

# 1b. A lock tag names the locked revision.
# ---------------------------------------------------------------------------
# A null tag means the lock sits between Core releases; release certificates
# refuse it. A non-null tag is a claim that the revision is that release, so
# it must resolve to exactly the locked commit. Resolve it through the local
# Core checkout when AXOLOTY_SOURCE_DIR names one, otherwise through the
# lock's URL. When neither is reachable, report a skip, never a pass.

lock_tag="$(python3 -c 'import json,sys; t=json.load(open(sys.argv[1])).get("core",{}).get("tag"); print(t or "")' axoloty-core.lock.json 2>/dev/null || true)"
lock_url="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("core",{}).get("url",""))' axoloty-core.lock.json 2>/dev/null || true)"
if [ -z "$lock_revision" ]; then
    skip lock-tag 'the lock revision could not be read'
elif [ -z "$lock_tag" ]; then
    pass lock-tag "the lock names no Core tag; ${lock_revision:0:12} is between releases and cannot be certified"
else
    tag_revision=''
    if [ -n "${AXOLOTY_SOURCE_DIR:-}" ] && git -C "$AXOLOTY_SOURCE_DIR" rev-parse --git-dir >/dev/null 2>&1; then
        tag_revision="$(git -C "$AXOLOTY_SOURCE_DIR" rev-parse -q --verify "refs/tags/${lock_tag}^{commit}" 2>/dev/null || true)"
    fi
    if [ -z "$tag_revision" ] && [ -n "$lock_url" ]; then
        tag_refs="$(timeout 30 git ls-remote --tags "$lock_url" "refs/tags/${lock_tag}" "refs/tags/${lock_tag}^{}" 2>/dev/null || true)"
        tag_revision="$(printf '%s\n' "$tag_refs" | awk '/\^\{\}$/ { print $1; found=1; exit } END { }')"
        [ -n "$tag_revision" ] || tag_revision="$(printf '%s\n' "$tag_refs" | awk 'NF { print $1; exit }')"
    fi
    if [ -z "$tag_revision" ]; then
        skip lock-tag "could not resolve Core tag ${lock_tag} without a Core checkout or network access"
    elif [ "$tag_revision" != "$lock_revision" ]; then
        fail lock-tag "the lock names ${lock_tag} but pins ${lock_revision:0:12}; ${lock_tag} is ${tag_revision:0:12}"
    else
        pass lock-tag "Core tag ${lock_tag} is the locked revision ${lock_revision:0:12}"
    fi
fi

# ---------------------------------------------------------------------------
# 2. No portable Core source is copied into this repository.
# ---------------------------------------------------------------------------
# Portable packages are compiled in place from the locked checkout. A copy
# forks the one-Core invariant silently, so three independent signals look for
# one: a module-named directory, a local target declaration, and, when a Core
# checkout is reachable, a filename collision with real portable sources.

copy_violation=0
for module in $CORE_MODULES _JSONCore; do
    hits="$(tracked '*' | grep -E "(^|/)${module}/" || true)"
    if [ -n "$hits" ]; then
        fail core-copy "a directory named ${module}/ holds tracked files; portable Core is compiled in place, never copied"
        copy_violation=1
    fi
done

manifest_hits="$(tracked '*/Package.swift' 'Package.swift' || true)"
for manifest in $manifest_hits; do
    for module in $CORE_MODULES; do
        if grep -qE "\.(target|systemLibrary)\([^)]*name:[[:space:]]*\"${module}\"" "$manifest" 2>/dev/null; then
            fail core-copy "$manifest declares $module as a local target; depend on the prepared Core report instead"
            copy_violation=1
        fi
    done
done

# A Core checkout is used here for comparison only, never to build from. The
# build boundary stays exactly as docs/core-dependency.md states it:
# Tools/prepare-core.sh and its report. AXOLOTY_CORE_COMPARE_DIR is the
# explicit opt-in for a reviewer or an agent that already has a checkout to
# hand and wants the strongest available copied-source signal.
core_dir=''
if [ -n "${AXOLOTY_CORE_COMPARE_DIR:-}" ] && [ -d "${AXOLOTY_CORE_COMPARE_DIR}" ]; then
    core_dir="$AXOLOTY_CORE_COMPARE_DIR"
elif [ -n "${AXOLOTY_SOURCE_DIR:-}" ] && [ -d "${AXOLOTY_SOURCE_DIR}" ]; then
    core_dir="$AXOLOTY_SOURCE_DIR"
elif [ -d .axoloty/core ]; then
    core_dir="$(find .axoloty/core -maxdepth 1 -mindepth 1 -type d | head -1)"
fi

if [ -n "$core_dir" ] && [ -d "$core_dir/Packages" ]; then
    core_names="$(find "$core_dir/Packages" -name '*.swift' -type f -printf '%f\n' 2>/dev/null | sort -u)"
    # `Package.swift` is a manifest, not portable source. Core's per-package
    # manifests share the name with this repository's host-peer manifest, and
    # a name collision there says nothing about copied source.
    local_names="$(tracked '*.swift' | grep -vE '(^|/)Package\.swift$' | xargs -r -n1 basename 2>/dev/null | sort -u)"
    # `main.swift` is an executable entry point. Core ships benchmark and
    # downstream-consumer entry points under `Packages/` that are not portable
    # source, so the shared name says nothing about copied source.
    collisions="$(comm -12 <(echo "$core_names") <(echo "$local_names") 2>/dev/null | grep -vx 'main\.swift' || true)"
    if [ -n "$collisions" ]; then
        fail core-copy "these filenames also exist in portable Core, which suggests copied source: $(echo "$collisions" | tr '\n' ' ')"
        copy_violation=1
    else
        pass core-copy 'no tracked Swift filename collides with portable Core source'
    fi
else
    skip core-copy 'no Core checkout reachable, so the filename comparison did not run (set AXOLOTY_CORE_COMPARE_DIR to a checkout to enable it; name and manifest rules still applied)'
fi

[ "$copy_violation" -eq 0 ] && pass core-copy 'no module-named directory and no local Core target declaration'

# ---------------------------------------------------------------------------
# 2b. The host peer pins the same Core revision as the lock.
# ---------------------------------------------------------------------------
# Package.swift consumes the Axoloty host runtime as a pinned git dependency.
# The lock is the single source of truth for the Core this repository speaks
# to, so a package revision that drifts from the lock is a silent
# incompatibility. Move the lock and the package together or not at all.

if [ -f Package.swift ]; then
    package_revision="$(grep -oE 'revision:[[:space:]]*"[0-9a-f]{40}"' Package.swift | head -1 | grep -oE '[0-9a-f]{40}' || true)"
    if [ -z "$package_revision" ]; then
        fail host-peer-lock 'Package.swift pins no 40-character Core revision'
    elif [ -z "$lock_revision" ]; then
        skip host-peer-lock 'the lock revision could not be read'
    elif [ "$package_revision" != "$lock_revision" ]; then
        fail host-peer-lock "Package.swift pins ${package_revision:0:12} but the lock is ${lock_revision:0:12}"
    else
        pass host-peer-lock "the host peer pins the locked Core revision ${lock_revision:0:12}"
    fi
else
    skip host-peer-lock 'no host peer manifest exists yet'
fi

# ---------------------------------------------------------------------------
# 3. An application names no board, SDK, or broker.
# ---------------------------------------------------------------------------
# An application is what the firmware does. The moment it can name ESP-IDF or
# MQTT, the application x platform x transport axes stop being separable and
# the second board becomes a rewrite.

boundary_violation_start=$violations
app_tokens='esp32|esp-idf|esp_idf|idf_component|freertos|nvs_flash|esp_wifi|sdkconfig|partitions\.csv|mqtt|zenoh|zenoh_pico|zenoh-pico'
app_sources="$(axis_sources 'Applications/*')"
app_bad=0
for file in $app_sources; do
    hits="$(python3 - "$file" "$app_tokens" <<'PY'
import re
import sys

path, token_pattern = sys.argv[1:]
text = open(path, encoding="utf-8").read()
# This exact label is frozen validator data, not a carrier dependency.
text = re.sub(r'"exchange:mqttConnect"', '""', text, flags=re.IGNORECASE)
pattern = re.compile(token_pattern, re.IGNORECASE)
for line_number, line in enumerate(text.splitlines(), 1):
    if pattern.search(line):
        print(f"{line_number}:{line}")
        break
PY
    )"
    if [ -n "$hits" ]; then
        fail application-neutral "$file names a board, SDK, or broker: $(echo "$hits" | head -1 | cut -c1-120)"
        app_bad=1
    fi
done
if [ -z "$app_sources" ]; then
    skip application-neutral 'Applications/ holds no source yet'
elif [ "$app_bad" -eq 0 ]; then
    pass application-neutral 'no application names a board, SDK, or broker'
fi

# Applications are Swift-only. This is a repository boundary, so inspect all
# tracked application paths (including files axis_sources does not classify).
app_native_bad=0
for file in $(tracked 'Applications/*'); do
    case "$file" in
        *.c|*.h|*.cc|*.cpp|*.cxx|*.hpp|*.hxx|*.m|*.mm|*.modulemap)
            fail application-pure-swift "$file is a C-family, Objective-C, header, or module-map application artifact"
            app_native_bad=1
            ;;
    esac
done
if [ "$app_native_bad" -eq 0 ]; then
    pass application-pure-swift 'no C-family, Objective-C, header, or module-map application artifacts'
fi

# The platform consumes selected application inputs through generic paths. It
# must not import a named application module or probe an Applications layout.
platform_application_tokens='Applications/|device-smoke-agent|StaticDeviceAgentInterop|static_device_agent|axoloty_static_agent_'
platform_application_bad=0
for file in $(tracked 'Platforms/*'); do
    hits="$(grep -nE "$platform_application_tokens" "$file" 2>/dev/null | head -1 || true)"
    if [ -n "$hits" ]; then
        fail platform-generic-application "$file contains a platform reference to an application path or name: $(echo "$hits" | cut -c1-120)"
        platform_application_bad=1
    fi
done
[ "$platform_application_bad" -eq 0 ] && pass platform-generic-application 'platform code has no named application path, import, or probe'

if [ "${1:-}" = '--application-boundary-only' ]; then
    boundary_violations=$((violations - boundary_violation_start))
    printf '\ncheck-invariants: application-boundary-only: %d violation(s)\n' "$boundary_violations"
    [ "$boundary_violations" -eq 0 ] && exit 0 || exit 1
fi

# ---------------------------------------------------------------------------
# 4. A transport contains no protocol rule.
# ---------------------------------------------------------------------------
# A transport owns carrier mechanics. Every protocol rule lives in
# AxolotyProtocol, which is Axoloty's to own. A rule that gets restated in a
# transport is a second source of truth that no Core test covers.

protocol_tokens='import AxolotyProtocol|import AxolotyCoatyModels|ProtocolProcessor|ProtocolSubscriptionRegistry|BorrowedProtocolFrame|InlineProtocolActionSink|coaty/3|/((ADV|DAD|DSC|RSV|ASC|IOV|CHN)(:|/))|axoloty/test/agent-(ready|observed)|axoloty_static_agent_|axoloty_agent_test|network_agent_(role|scenario)|AGENT_(ADVERTISE|DISCOVER|RESOLVE|DEADVERTISE)_BIT'
protocol_operation_tokens='ProtocolLocalOperation|WireEventType|StaticDeviceAgent|StaticAgentAction|StaticAgentMessageKind|AgentExchange'
transport_sources="$(axis_sources 'Transports/*')"
transport_bad=0
for file in $transport_sources; do
    scan_tokens="$protocol_tokens"
    case "$file" in
        *.swift|*.c|*.h|*.cpp|*.hpp) scan_tokens="$scan_tokens|$protocol_operation_tokens" ;;
    esac
    hits="$(grep -nE "$scan_tokens" "$file" 2>/dev/null | head -3 || true)"
    if [ -n "$hits" ]; then
        fail transport-carrier-only "$file contains a protocol topic or operation: $(echo "$hits" | head -1 | cut -c1-120)"
        transport_bad=1
    fi
done
if [ -z "$transport_sources" ]; then
    skip transport-carrier-only 'Transports/ holds no source yet'
elif [ "$transport_bad" -eq 0 ]; then
    pass transport-carrier-only 'no transport states a protocol rule'
fi

# ---------------------------------------------------------------------------
# 5. A platform owns no protocol behavior.
# ---------------------------------------------------------------------------

# The wire benchmark is a measurement fixture. It mirrors AxolotyWire's JSON
# scanning in C for on-device timing, is not linked into any firmware image,
# and is not platform integration; it is exempt from the protocol-rule scan.
platform_sources="$(axis_sources 'Platforms/*' | grep -v '/benchmark/' || true)"
platform_bad=0
for file in $platform_sources; do
    scan_tokens="$protocol_tokens"
    case "$file" in
        *.swift|*.c|*.h|*.cpp|*.hpp) scan_tokens="$scan_tokens|$protocol_operation_tokens" ;;
    esac
    hits="$(grep -nE "$scan_tokens" "$file" 2>/dev/null | head -3 || true)"
    if [ -n "$hits" ]; then
        fail platform-integration-only "$file contains a protocol topic or operation: $(echo "$hits" | head -1 | cut -c1-120)"
        platform_bad=1
    fi
done
if [ -z "$platform_sources" ]; then
    skip platform-integration-only 'Platforms/ holds no source yet'
elif [ "$platform_bad" -eq 0 ]; then
    pass platform-integration-only 'no platform states a protocol rule'
fi

# ---------------------------------------------------------------------------
# 5b. One neutral platform dispatcher owns the image entry point.
# ---------------------------------------------------------------------------

main_component='Platforms/esp32c6-idf/main/CMakeLists.txt'
normal_entry='Platforms/esp32c6-idf/main/Esp32c6AppMain.c'
entry_bad=0
if [ ! -f "$normal_entry" ] || ! grep -Eq 'void[[:space:]]+app_main[[:space:]]*\(' "$normal_entry"; then
    fail application-entry 'normal ESP-IDF image has no C app_main entry point'
    entry_bad=1
elif ! grep -Fq 'axoloty_application_main(' "$normal_entry"; then
    fail application-entry 'normal platform entry does not call the neutral application dispatcher'
    entry_bad=1
fi
# Literal CMake source reference; the ${...} is a CMake variable, not shell.
main_entry_ref="\"\${CMAKE_CURRENT_LIST_DIR}/Esp32c6AppMain.c\""
if [ ! -f "$main_component" ] ||
   ! grep -Fq 'if(NOT AXOLOTY_QUALIFICATION_CARRIER_SCENARIO)' "$main_component" ||
   ! grep -Fq "$main_entry_ref" "$main_component" ||
   ! grep -Fq 'set(AXOLOTY_QUALIFICATION_CARRIER_SCENARIO ON)' "$main_component"; then
    fail application-entry 'normal and carrier-qualification entry selection is not mutually exclusive'
    entry_bad=1
fi
[ "$entry_bad" -eq 0 ] && pass application-entry 'normal image has one app_main, uses the neutral application dispatcher, and qualification selects its own entry'

# ---------------------------------------------------------------------------
# 6. Never read Core outside the prepared report.
# ---------------------------------------------------------------------------
# Parent-directory discovery and root .build scanning were the exact failures
# the pre-split gate in axoloty#845 had to disprove. They do not come back.

escape_bad=0
for file in $(tracked '*.sh' '*.cmake' 'CMakeLists.txt' '*/CMakeLists.txt' '*.py' '*.yml' '*.yaml'); do
    [ "$file" = 'Tools/check-invariants.sh' ] && continue
    if grep -nE '\.\./\.\./\.\.|axoloty/\.build|/\.build/' "$file" >/dev/null 2>&1; then
        fail core-boundary "$file discovers Core by path or reads a Core .build directory; use Tools/prepare-core.sh and its report"
        escape_bad=1
    fi
done
[ "$escape_bad" -eq 0 ] && pass core-boundary 'no parent-directory discovery and no Core .build read'

# ---------------------------------------------------------------------------
# 6b. ESP-IDF compiles the prepared Core modules in dependency order.
# ---------------------------------------------------------------------------
# Core owns the portable package list. This repository owns the CMake
# integration that consumes those paths and publishes each importable module
# before the next component compiles. Keep these assertions with the firmware,
# not in Core source-policy checks.

component_root='Platforms/esp32c6-idf/components'
source_resolver='Platforms/common/axoloty-core.cmake'
main_component='Platforms/esp32c6-idf/main/CMakeLists.txt'
component_order_bad=0
require_component_text() {
    file="$1"
    text="$2"
    description="$3"
    if [ ! -f "$file" ] || ! grep -Fq "$text" "$file"; then
        fail core-component-order "$description"
        component_order_bad=1
    fi
}

if [ ! -d "$component_root" ]; then
    skip core-component-order 'no ESP-IDF component tree exists yet'
else
    require_component_text "$source_resolver" "file(GLOB collected_sources \"\${source_directory}/*.swift\")" 'the common helper does not collect reported Swift sources'
    require_component_text 'Platforms/esp32c6-idf/cmake/axoloty-source.cmake' "include(\"\${AXOLOTY_COMMON_CORE_HELPER}\")" 'the SDK compatibility wrapper does not include the common helper'
    require_component_text 'Platforms/esp32c6-idf/cmake/axoloty-source.cmake' 'AXOLOTY_REPOSITORY_ROOT' 'the staged SDK wrapper does not resolve the common helper through the repository input'
    for component in axoloty_wire axoloty_object_model axoloty_protocol axoloty_coaty_models axoloty_zenoh_core; do
        require_component_text "$component_root/$component/CMakeLists.txt" 'axoloty_collect_swift_sources(' "$component does not use the common prepared-source collector"
    done
    binding_report="$(python3 - "$component_root" <<'PY'
from pathlib import Path
import re
import sys
root = Path(sys.argv[1])
for name in ("wire", "object_model", "protocol", "coaty_models", "zenoh_core"):
    path = root / ("axoloty_" + name) / "CMakeLists.txt"
    text = re.sub(r"(?m)#.*$", "", path.read_text()) if path.is_file() else ""
    prefix = "AXOLOTY_" + name.upper()
    pattern = (r"axoloty_collect_swift_sources\s*\(\s*" + re.escape(prefix + "_SOURCES")
               + r'\s+"\$\{' + re.escape(prefix + "_SOURCE_DIR") + r'\}"\s+')
    if not re.search(pattern, text):
        print(f"{name} component collector is not bound to {prefix}_SOURCE_DIR")
PY
)"
    while IFS= read -r line; do
        if [ -n "$line" ]; then
            fail core-component-order "$line"
            component_order_bad=1
        fi
    done <<< "$binding_report"
    for variable in AXOLOTY_WIRE_SOURCE_DIR AXOLOTY_OBJECT_MODEL_SOURCE_DIR AXOLOTY_PROTOCOL_SOURCE_DIR AXOLOTY_COATY_MODELS_SOURCE_DIR AXOLOTY_STATIC_RUNTIME_SOURCE_DIR; do
        require_component_text "$source_resolver" "$variable" "$source_resolver does not resolve $variable from the preparation report"
    done
    require_component_text "$component_root/axoloty_wire/CMakeLists.txt" "\"\${AXOLOTY_WIRE_SOURCE_DIR}\"" 'the wire component does not compile the prepared AxolotyWire sources'
    require_component_text "$component_root/axoloty_wire/CMakeLists.txt" 'add_custom_target(axoloty_wire_module_alias' 'the wire component does not publish its importable module alias'
    require_component_text "$component_root/axoloty_object_model/CMakeLists.txt" "\"\${AXOLOTY_OBJECT_MODEL_SOURCE_DIR}\"" 'the object-model component does not compile the prepared sources'
    require_component_text "$component_root/axoloty_object_model/CMakeLists.txt" 'axoloty_wire_module_alias' 'the object-model component does not wait for AxolotyWire'
    require_component_text "$component_root/axoloty_object_model/CMakeLists.txt" 'add_custom_target(axoloty_object_model_module_alias' 'the object-model component does not publish its importable module alias'
    require_component_text "$component_root/axoloty_protocol/CMakeLists.txt" "\"\${AXOLOTY_PROTOCOL_SOURCE_DIR}\"" 'the protocol component does not compile the prepared sources'
    require_component_text "$component_root/axoloty_protocol/CMakeLists.txt" 'axoloty_object_model_module_alias' 'the protocol component does not wait for AxolotyObjectModel'
    require_component_text "$component_root/axoloty_protocol/CMakeLists.txt" 'add_custom_target(axoloty_protocol_module_alias' 'the protocol component does not publish its importable module alias'
    require_component_text "$component_root/axoloty_coaty_models/CMakeLists.txt" "\"\${AXOLOTY_COATY_MODELS_SOURCE_DIR}\"" 'the Coaty-model component does not compile the prepared sources'
    require_component_text "$component_root/axoloty_coaty_models/CMakeLists.txt" 'axoloty_object_model_module_alias' 'the Coaty-model component does not wait for AxolotyObjectModel'
    require_component_text "$component_root/axoloty_static_runtime/CMakeLists.txt" 'AXOLOTY_STATIC_RUNTIME_SOURCE_DIR' 'the static-runtime component does not compile prepared sources'
    require_component_text "$component_root/axoloty_static_runtime/CMakeLists.txt" 'axoloty_protocol_module_alias' 'the static-runtime component does not wait for AxolotyProtocol'
    require_component_text "$main_component" 'axoloty_static_runtime_module_alias' 'the main component does not wait for AxolotyStaticRuntime'
    require_component_text "$source_resolver" 'AXOLOTY_ZENOH_CORE_SOURCE_DIR' "$source_resolver does not resolve AXOLOTY_ZENOH_CORE_SOURCE_DIR from the preparation report"
    require_component_text "$component_root/axoloty_zenoh_core/CMakeLists.txt" "\"\${AXOLOTY_ZENOH_CORE_SOURCE_DIR}\"" 'the Zenoh-core component does not compile the prepared AxolotyZenohCore sources'
    require_component_text "$component_root/axoloty_zenoh_core/CMakeLists.txt" 'axoloty_wire_module_alias' 'the Zenoh-core component does not wait for AxolotyWire'
    require_component_text "$component_root/axoloty_zenoh_core/CMakeLists.txt" "fmodule-map-file=\${AXOLOTY_ZENOH_FACADE_MODULE_MAP}" 'the Zenoh-core component does not bind the Core-generated facade module map'
    require_component_text "$component_root/axoloty_zenoh_core/CMakeLists.txt" 'AXOLOTY_ZENOH_FACADE_MODULE_DIR' 'the Zenoh-core component does not add the generated facade module-map directory to Swift Clang search paths'
    require_component_text "$component_root/axoloty_zenoh_core/CMakeLists.txt" 'add_custom_target(axoloty_zenoh_core_module_alias' 'the Zenoh-core component does not publish its importable module alias'
    require_component_text "$main_component" 'axoloty_zenoh_core_module_alias' 'the main component does not wait for AxolotyZenohCore'
    [ "$component_order_bad" -eq 0 ] && pass core-component-order 'ESP-IDF compiles prepared Core modules and preserves their import order'
fi

# ---------------------------------------------------------------------------
# 6c. The selected transport owns its carrier sources and components.
# ---------------------------------------------------------------------------
# The platform main component composes a selected transport manifest. Keep
# platform Wi-Fi requirements unconditional, and ensure only the MQTT manifest
# selects ESP-MQTT code/component metadata.

main_component='Platforms/esp32c6-idf/main/CMakeLists.txt'
platform_network='Platforms/esp32c6-idf/main/network_bootstrap.c'
mqtt_manifest='Transports/mqtt-espidf/main/idf_sources.cmake'
zenoh_manifest='Transports/zenoh-pico/main/idf_sources.cmake'
composition_report="$(python3 - "$main_component" "$platform_network" "$mqtt_manifest" "$zenoh_manifest" <<'PY'
import re
import sys

main_path, network_path, mqtt_path, zenoh_path = sys.argv[1:]
problems = []

def read(path):
    try:
        with open(path, encoding="utf-8") as source:
            return source.read()
    except OSError as error:
        problems.append(f"{path} is unavailable: {error}")
        return ""

def set_values(text, name):
    match = re.search(r"(?ms)^set\(" + re.escape(name) + r"\s*(.*?)\)", text)
    if not match:
        return None
    block = re.sub(r"(?m)#.*$", "", match.group(1))
    return re.findall(r'"([^"\n]*)"|([^\s()]+)', block)

def flattened(values):
    if values is None:
        return []
    return [quoted or bare for quoted, bare in values]

main = read(main_path)
network = read(network_path)
mqtt = read(mqtt_path)
zenoh = read(zenoh_path)

requires_match = re.search(r"(?s)PRIV_REQUIRES(.*?)LDFRAGMENTS", main)
requires = requires_match.group(1) if requires_match else ""
for component in ("esp_wifi", "esp_event", "esp_netif", "nvs_flash"):
    if not re.search(r"\b" + component + r"\b", requires):
        problems.append(f"platform PRIV_REQUIRES does not include {component}")
if re.search(r"\bmqtt\b", requires):
    problems.append("platform PRIV_REQUIRES still includes mqtt")
if "${AXOLOTY_TRANSPORT_IDF_REQUIRES}" not in requires:
    problems.append("platform PRIV_REQUIRES does not include selected transport requirements")

sources_match = re.search(r"(?s)SRCS(.*?)PRIV_INCLUDE_DIRS", main)
sources = sources_match.group(1) if sources_match else ""
if '"network_bootstrap.c"' not in sources:
    problems.append("platform sources do not include network_bootstrap.c")
if "${AXOLOTY_TRANSPORT_C_SOURCES}" not in sources:
    problems.append("platform sources do not include selected transport C sources")
if 'if(IS_DIRECTORY "${AXOLOTY_TRANSPORT_DIR}/include")' not in main or \
   "${AXOLOTY_TRANSPORT_INCLUDE_DIRS}" not in main:
    problems.append("platform does not treat a transport include directory as optional")
for token in ("mqtt_client.h", "mqtt_event_validation.h", "esp_mqtt_client_", "MQTT_EVENT_"):
    if token in network:
        problems.append(f"platform network source contains MQTT mechanic {token}")

mqtt_sources = flattened(set_values(mqtt, "AXOLOTY_TRANSPORT_C_SOURCES"))
mqtt_requires = flattened(set_values(mqtt, "AXOLOTY_TRANSPORT_IDF_REQUIRES"))
for source in ("mqtt_carrier_espidf.c", "mqtt_event_validation.c"):
    if not any(source in entry for entry in mqtt_sources):
        problems.append(f"MQTT manifest does not select {source}")
if "mqtt" not in mqtt_requires:
    problems.append("MQTT manifest does not require the mqtt component")

zenoh_sources = flattened(set_values(zenoh, "AXOLOTY_TRANSPORT_C_SOURCES"))
zenoh_requires = flattened(set_values(zenoh, "AXOLOTY_TRANSPORT_IDF_REQUIRES"))
zenoh_swift_sources = flattened(set_values(zenoh, "AXOLOTY_TRANSPORT_SWIFT_SOURCES"))
for source in ("zenoh_sample_validation.c", "zenoh_checksum.c", "zenoh_pico_queue.c", "zenoh_pico_facade.c", "zenoh_endpoint.c"):
    if not any(source in entry for entry in zenoh_sources):
        problems.append("Zenoh manifest no longer selects %s" % source)
for source in ("ZenohCarrier.swift", "ZenohNetworkProbe.swift"):
    if not any(source in entry for entry in zenoh_swift_sources):
        problems.append("Zenoh manifest no longer selects %s" % source)
if "EmbeddedZenohClient.swift" in str(zenoh_swift_sources):
    problems.append("Zenoh manifest still selects the superseded EmbeddedZenohClient.swift")
if "zenoh_pico" not in zenoh_requires:
    problems.append("Zenoh manifest does not require zenoh_pico")
if "axoloty_zenoh_core" not in zenoh_requires:
    problems.append("Zenoh manifest does not require axoloty_zenoh_core")
if "mqtt" in zenoh_requires or any("mqtt" in entry.lower() for entry in zenoh_sources):
    problems.append("Zenoh manifest selects an MQTT component or source")

for problem in problems:
    print(problem)
PY
)"
if [ -z "$composition_report" ]; then
    pass transport-composition 'platform Wi-Fi remains required; MQTT sources and mqtt component are transport-selected'
else
    while IFS= read -r line; do
        [ -n "$line" ] && fail transport-composition "$line"
    done <<< "$composition_report"
fi

# ---------------------------------------------------------------------------
# 6d. The Zenoh backend implements the Core-owned facade ABI.
# ---------------------------------------------------------------------------
# The C seam the `zenoh-pico` backend implements is Axoloty's, and Core is the
# only source of it. The header must therefore be resolved from the Core
# preparation report, must be supplied to the transport as an include directory,
# and must fail the build when it is absent -- for a profile that selected the
# Zenoh transport, and only for that profile. A silent fallback to a
# firmware-local copy of the ABI is the exact mistake these rules exclude.
#
# The report is the only channel. A resolver that reconstructs a Core-relative
# path is the same mistake in a different shape, so the absence of that shape
# is a rule here too, not a review habit.

facade_resolver='Platforms/common/axoloty-core.cmake'
facade_manifest='Transports/zenoh-pico/main/idf_sources.cmake'
facade_host_seam='Tests/embedded/run-zenoh-host-test.sh'
facade_bad=0
facade_require() {
    file="$1"
    text="$2"
    description="$3"
    if [ ! -f "$file" ] || ! grep -Fq "$text" "$file"; then
        fail zenoh-facade-resolution "$description"
        facade_bad=1
    fi
}
facade_forbid() {
    file="$1"
    text="$2"
    description="$3"
    if [ -f "$file" ] && grep -Fq "$text" "$file"; then
        fail zenoh-facade-resolution "$description"
        facade_bad=1
    fi
}
facade_require "$facade_resolver" 'zenohCore facadeHeader' \
    'the platform does not read the Core-owned facade header path from the preparation report'
facade_require "$facade_resolver" 'zenohCore sourceDir' \
    'the platform does not read the Core-owned Zenoh module source directory from the preparation report'
facade_require "$facade_resolver" 'zenohCore moduleMap' \
    'the platform does not read the Core-generated Zenoh module map from the preparation report'
facade_require "$facade_resolver" 'facadeHeaderSHA256' \
    'the platform does not check the facade header against the report SHA-256'
facade_require "$facade_resolver" 'file(SHA256' \
    'the platform computes no SHA-256 of the facade header, so the reported digest is never checked'
facade_require "$facade_resolver" 'AXOLOTY_ZENOH_FACADE_HEADER_SHA256_LENGTH' \
    'the platform checks the digest is 64 lowercase hexadecimal characters, so a truncated or padded value is never compared'
# Resolving a reported path into the variable that holds it and then comparing
# that variable with itself accepts every spelling, including one that escapes.
# The resolved value needs its own variable for the check to mean anything.
facade_require "$facade_resolver" 'AXOLOTY_ZENOH_FACADE_MODULE_MAP_REAL' \
    'the platform resolves the module map into the variable that holds it, so its canonicality check compares a path with itself'
facade_require "$facade_resolver" 'is a directory, not a file' \
    'the platform does not reject a reported module map that names a directory'
facade_require "$facade_resolver" 'AXOLOTY_ZENOH_FACADE_INCLUDE_DIR' \
    'the platform does not publish the facade include directory to the transport'
# The pre-report resolver kept one Core-relative path and reached for it when
# the report carried nothing. That fallback is removed; its absence is enforced.
facade_forbid "$facade_resolver" 'AXOLOTY_ZENOH_FACADE_RELATIVE_PATH' \
    'the platform reconstructs a Core-relative facade header path instead of reading the preparation report'
facade_forbid "$facade_manifest" 'Packages/' \
    'the Zenoh transport names a Core package path instead of the value the preparation report resolved'
facade_require "$facade_manifest" 'AXOLOTY_ZENOH_FACADE_INCLUDE_DIR' \
    'the Zenoh transport does not request the Core facade include directory'
facade_require "$facade_manifest" 'axoloty_zenoh.h' \
    'the Zenoh transport does not name the Core facade header it implements'
facade_require "$facade_manifest" 'FATAL_ERROR' \
    'the Zenoh transport does not fail closed when the Core facade header is absent'
facade_require 'Platforms/esp32c6-idf/tools/build.sh' 'AXOLOTY_ZENOH_PICO_REPORT' \
    'the selected Zenoh profile does not prepare and export its pinned dependency report before idf.py'
facade_require 'Platforms/esp32c6-idf/tools/build.sh' 'Tools/prepare-zenoh-pico.sh' \
    'the selected Zenoh profile does not reach dependency preparation through Tools/prepare-zenoh-pico.sh'
facade_require 'Tests/embedded/run-network-test.sh' 'createEmbeddedZenohNetworkValidator' \
    'the network device harness does not select the Zenoh-specific validator for the Zenoh profile'
facade_require 'Tests/embedded/run-network-test.sh' 'AXOLOTY_NETWORK_PROFILE' \
    'the network device harness has no profile selector for profile-specific network evidence'

# The host seam compiles against the same report, so it enforces the same
# contract. An optional digest or a locally generated module map there would let
# the host check pass against declarations the firmware image refuses, which is
# the one thing a host seam is for.
# Exactly the fields the seam consumes. A name it does not read is a field it
# cannot misuse, and requiring one would make the rule drift from the code.
# Anchored on the call, not on the field name: the seam's refusal messages
# repeat every field name, so a bare name check would pass on a message alone.
for field in zenohCore.facadeHeader zenohCore.facadeHeaderSHA256 zenohCore.moduleMap core.sourceDir staticRuntimeMacro.scratchDir; do
    facade_require "$facade_host_seam" "require_field $field " \
        "the host Zenoh seam does not require $field from the preparation report"
done
facade_require "$facade_host_seam" 'fail_contract' \
    'the host Zenoh seam has no way to fail on a malformed report'
facade_forbid "$facade_host_seam" 'MODULEMAP' \
    'the host Zenoh seam generates a module map of its own instead of using the one Core published'
if [ "$facade_bad" -eq 0 ]; then
    pass zenoh-facade-resolution 'the Zenoh backend builds against the Core-owned facade header resolved from the preparation report, with its SHA-256 checked, and fails closed without it'
fi

# ---------------------------------------------------------------------------
# 7. A profile is one declarative application x platform x transport selection.
# ---------------------------------------------------------------------------

profile_dirs="$(find Profiles -mindepth 1 -maxdepth 1 -type d 2>/dev/null | sort || true)"
if [ -z "$profile_dirs" ]; then
    skip profile-shape 'no profile exists yet'
else
    for profile in $profile_dirs; do
        manifest="$profile/profile.json"
        if [ ! -f "$manifest" ]; then
            fail profile-shape "$profile has no profile.json"
            continue
        fi
        report="$(python3 - "$manifest" "$lock_revision" "$repo_root" <<'PY'
import json, os, sys
manifest_path, lock_revision, repo_root = sys.argv[1], sys.argv[2], sys.argv[3]
try:
    with open(manifest_path) as handle:
        profile = json.load(handle)
except (OSError, ValueError) as error:
    print("ERR %s is not readable JSON: %s" % (manifest_path, error))
    raise SystemExit(0)

problems = []
for field in ("name", "application", "platform", "transport"):
    if not profile.get(field):
        problems.append("%s is missing required field %r" % (manifest_path, field))

# One transport, chosen at compile time. A list here is the beginning of a
# plugin system the epic explicitly refused.
transport = profile.get("transport")
if isinstance(transport, (list, tuple, dict)):
    problems.append("%s selects %d transports; a profile selects exactly one"
                    % (manifest_path, len(transport)))

for field, axis in (("application", "Applications"), ("platform", "Platforms"), ("transport", "Transports")):
    value = profile.get(field)
    if isinstance(value, str) and value:
        target = os.path.join(repo_root, axis, value)
        if not os.path.isdir(target):
            problems.append("%s names %s %r, but %s/%s does not exist"
                            % (manifest_path, field, value, axis, value))

core = profile.get("core") or {}
claimed = core.get("revision") if isinstance(core, dict) else None
if not claimed:
    problems.append("%s does not record core.revision; a profile claims an exact Axoloty revision" % manifest_path)
elif lock_revision and claimed != lock_revision:
    problems.append("%s claims Core %s but the lock is at %s" % (manifest_path, claimed[:12], lock_revision[:12]))

for problem in problems:
    print("ERR " + problem)
PY
)"
        if [ -n "$report" ]; then
            while IFS= read -r line; do
                [ -n "$line" ] && fail profile-shape "${line#ERR }"
            done <<< "$report"
        else
            pass profile-shape "$manifest selects one application, platform, and transport at the locked Core revision"
        fi
    done
fi

# ---------------------------------------------------------------------------
# 7b. No private Core reference.
# ---------------------------------------------------------------------------
# The pre-split firmware validate wrapper ran this as a ripgrep content scan
# and failed closed on a match. It is a rule here instead of a build-time scan
# so that it runs on every checkout, with or without a toolchain, and so that
# no evidence record can claim it passed without it having run.
#
# Firmware must never name Core's package layout, its build directory, its
# private support tests, or the pre-split resolver scripts. Those are the exact
# couplings the split had to disprove.

private_tokens='Packages/|/\.build/|Tests/Support|resolve-embedded-core|prepare-embedded-core'

private_bad=0
# Prose and harness logs are excluded: docs must be able to quote an original
# Axoloty path when recording provenance, and .testing/ holds captured tool
# output rather than firmware source. Every firmware file stays in the scan.
#
# There is no exception. The Core preparation report publishes every Core path
# this repository needs, including the Axoloty Zenoh facade header
# (`zenohCore.facadeHeader`, phynics/axoloty#974), so a firmware file that
# hardcoded a Core package path was reaching around the supported channel. That
# fallback and the exception that permitted it are both gone.
for file in $(tracked '*' | grep -vE '^(\.testing/|docs/|\.github/|README\.md|AGENTS\.md|[A-Za-z]+/AGENTS\.md|Tools/check-invariants\.sh)'); do
    [ -f "$file" ] || continue
    hits="$(grep -nE "$private_tokens" "$file" 2>/dev/null | head -2 || true)"
    if [ -n "$hits" ]; then
        fail private-reference "$file names Core's private layout: $(echo "$hits" | head -1 | cut -c1-110)"
        private_bad=1
    fi
done
[ "$private_bad" -eq 0 ] && pass private-reference 'no tracked firmware file names Core package layout, .build, private support tests, or a pre-split resolver'

# ---------------------------------------------------------------------------
# 8. No committed credentials.
# ---------------------------------------------------------------------------
# Device paths, credentials, reachability, and live timing belong in operator
# configuration, never in the tree.

secret_bad=0
for file in $(tracked '*' | grep -vE '^(docs/|\.github/|README\.md|AGENTS\.md|Tools/check-invariants\.sh)'); do
    [ -f "$file" ] || continue
    hits="$(grep -nEi '(ssid|psk|passphrase|password|broker_user|mqtt_pass)[[:space:]]*[:=][[:space:]]*"[^"]{3,}"' "$file" 2>/dev/null |
            grep -vEi '"(|CONFIG_[A-Z0-9_]+|\$\{[^}]+\}|<[^>]+>|changeme|placeholder|example|redacted|TODO)"' | head -2 || true)"
    if [ -n "$hits" ]; then
        fail no-credentials "$file appears to hold a literal credential: $(echo "$hits" | head -1 | cut -c1-100)"
        secret_bad=1
    fi
done
[ "$secret_bad" -eq 0 ] && pass no-credentials 'no literal Wi-Fi or broker credential is tracked'

# ---------------------------------------------------------------------------
# 9. Evidence records are well formed, and a claim carries evidence.
# ---------------------------------------------------------------------------
# See docs/evidence.md. Unexecuted is a legal, honest state. A pass without a
# device, an artifact checksum, and a Core commit is not evidence. A record
# that names a Core revision must name the lock's revision: after a lock raise,
# a stale passed record is a compatibility claim for a revision the repository
# no longer ships, and it must not survive a checkout silently. Imported
# evidence is exempt because its importedFrom block records where it came
# from.

evidence_files="$(tracked 'docs/evidence/*.json' || true)"
if [ -z "$evidence_files" ]; then
    skip evidence 'no evidence record exists yet'
else
    evidence_bad=0
    for record in $evidence_files; do
        report="$(python3 - "$record" "$lock_revision" <<'PY'
import json, re, sys
path, lock_revision = sys.argv[1], sys.argv[2]
try:
    with open(path) as handle:
        record = json.load(handle)
except (OSError, ValueError) as error:
    print("ERR %s is not readable JSON: %s" % (path, error))
    raise SystemExit(0)

problems = []
if record.get("schemaVersion") != 1:
    problems.append("%s: schemaVersion must be 1" % path)

status = record.get("status")
allowed = {"passed", "failed", "unexecuted"}
if status not in allowed:
    problems.append("%s: status must be one of %s, found %r" % (path, sorted(allowed), status))

for field in ("profile", "check", "recordedAt"):
    if not record.get(field):
        problems.append("%s: %s is required" % (path, field))

tier = record.get("tier")
if tier not in {"build", "component", "device", None}:
    problems.append("%s: tier must be build, component, or device when present, found %r" % (path, tier))

if status in {"passed", "failed"}:
    # An executed claim names what ran it and what it ran. A build runs in a
    # container and has no device; a component check compiles one pinned
    # component and has no firmware image; a device run must name the board and
    # the protocol it drove. Requiring the device fields of a build record made
    # an honest passed build unrepresentable.
    if tier == "component":
        required = ["component", "artifactSHA256", "coreRevision", "result", "toolchain"]
    else:
        required = ["firmwareSHA256", "coreRevision", "result"]
        if tier == "build":
            # A build record also names the firmware source revision it built.
            # Without it, an artifact checksum and a Core revision describe a
            # build that cannot be located in this repository's history, and a
            # record whose other fields were refreshed kept naming a revision
            # from three commits earlier without anything noticing: the image
            # embeds no revision string, so the field is out-of-band and can
            # only be checked by being mandatory. Presence is all this enforces;
            # the value itself rests on the build provenance.
            required.extend(["firmwareRevision", "toolchain"])
        else:
            required.extend(["device", "protocol"])
    for field in required:
        if not record.get(field):
            problems.append("%s: an executed %s record must name %s"
                            % (path, tier or "device", field))
    firmware_revision = str(record.get("firmwareRevision", ""))
    if firmware_revision and not re.fullmatch(r"[0-9a-f]{40}", firmware_revision):
        problems.append("%s: firmwareRevision must be a full 40-character commit SHA" % path)
    checksum = str(record.get("firmwareSHA256", ""))
    if checksum and not re.fullmatch(r"[0-9a-f]{64}", checksum):
        problems.append("%s: firmwareSHA256 must be 64 lowercase hexadecimal characters" % path)
    artifact = str(record.get("artifactSHA256", ""))
    if artifact and not re.fullmatch(r"[0-9a-f]{64}", artifact):
        problems.append("%s: artifactSHA256 must be 64 lowercase hexadecimal characters" % path)
    revision = str(record.get("coreRevision", ""))
    if revision and not re.fullmatch(r"[0-9a-f]{40}", revision):
        problems.append("%s: coreRevision must be a full 40-character commit SHA" % path)
elif status == "unexecuted":
    if not record.get("reason"):
        problems.append("%s: an unexecuted record must state a reason" % path)

# A record describes one Core revision. After the lock moves, a record for the
# superseded revision is stale, and a "passed" one is worse: it reads as a
# compatibility claim for the current lock while describing the old one.
# Imported evidence keeps its original revision and cites its origin, so it is
# exempt.
revision_value = record.get("coreRevision")
if revision_value and not record.get("importedFrom") and lock_revision:
    if revision_value != lock_revision:
        problems.append(
            "%s: coreRevision %s does not match the locked Core revision %s; "
            "regenerate or remove the record when the lock moves"
            % (path, str(revision_value)[:12], lock_revision[:12]))

for problem in problems:
    print("ERR " + problem)
PY
)"
        if [ -n "$report" ]; then
            while IFS= read -r line; do
                [ -n "$line" ] && fail evidence "${line#ERR }"
            done <<< "$report"
            evidence_bad=1
        fi
    done
    [ "$evidence_bad" -eq 0 ] && pass evidence "$(echo "$evidence_files" | wc -l | tr -d ' ') evidence record(s) are well formed"
fi

# ---------------------------------------------------------------------------
# 10. A release manifest is a certificate, and VERSION names the cycle.
# ---------------------------------------------------------------------------
# See docs/releases.md. A release manifest is a compatibility claim for one
# profile at one exact Axoloty revision. It is produced by the build, and this
# rule re-checks it against the lock, VERSION, the profile, and docs/evidence
# on every checkout. A preview manifest is never a certificate and is never
# tracked here. A rule, not a prose promise, so the format cannot rot silently.

version_value=''
if [ ! -f VERSION ]; then
    fail release 'VERSION is missing; the embedded version has no source'
else
    version_value="$(cat VERSION)"
    version_report="$(python3 - VERSION <<'PY'
import json, re, sys
version_text = open(sys.argv[1]).read().strip()
match = re.fullmatch(r"(\d+\.\d+\.\d+)-embedded\.([1-9]\d*)", version_text)
if not match:
    print("ERR VERSION is not <base>-embedded.<revision>: %r" % version_text)
    raise SystemExit(0)
try:
    with open("axoloty-core.lock.json") as handle:
        lock_version = json.load(handle).get("core", {}).get("version")
except (OSError, ValueError):
    lock_version = None
if lock_version is None:
    print("ERR could not read the lock version to check VERSION")
elif match.group(1) != lock_version:
    print("ERR VERSION base %s does not match the lock version %s" % (match.group(1), lock_version))
PY
)"
    version_bad=0
    while IFS= read -r line; do
        case "$line" in
            ERR*) fail release "${line#ERR }"; version_bad=1 ;;
        esac
    done <<< "$version_report"
    [ "$version_bad" -eq 0 ] && pass release "VERSION ${version_value} tracks the locked Axoloty version"
fi

# Revocation records share the release tree but are not compatibility
# certificates. Validate them only through their certificate's revocation
# lookup, not as manifests themselves.
manifest_files="$(tracked 'releases/*/*.json' | while IFS= read -r manifest; do
    case "$manifest" in
        releases/revocations/*) ;;
        *) printf '%s\n' "$manifest" ;;
    esac
done || true)"
if [ -z "$manifest_files" ]; then
    skip release 'no tracked release manifest exists yet'
else
    for manifest in $manifest_files; do
        if manifest_report="$(python3 Tools/validate-release-manifest.py "$repo_root" "$manifest" --require-qualified --allow-revoked 2>&1)"; then
            case "$manifest_report" in
                revoked*) skip release "${manifest_report#revoked  \[release-manifest\] }" ;;
                *) pass release "$manifest is a valid, qualified profile certificate" ;;
            esac
        else
            while IFS= read -r line; do
                [ -n "$line" ] && fail release "${line#VIOLATION \[release-manifest\] }"
            done <<< "$manifest_report"
        fi
    done
fi

# ---------------------------------------------------------------------------
# 11. Every Swift throw is typed.
# ---------------------------------------------------------------------------
# Embedded Swift rejects untyped `throws` because it needs an `any Error`
# existential. Host-only code here (the peers and seams under Tests/) compiles
# either way, so without this rule an untyped throw survives until someone
# moves the code toward the device. Spell every error type: `throws(E)`.
# `rethrows` is unaffected. Comments and string literals are ignored.

swift_files="$(tracked '*.swift' | while IFS= read -r file; do [ -f "$file" ] && printf '%s\n' "$file"; done)"
if [ -z "$swift_files" ]; then
    skip typed-throws 'no tracked Swift source'
else
    untyped_report="$(printf '%s\n' "$swift_files" | python3 -c '
import re, sys
untyped = re.compile(r"\bthrows\b(?!\s*\()")
for path in sys.stdin.read().split():
    in_block = in_multiline = False
    for number, line in enumerate(open(path, encoding="utf-8"), 1):
        text = ""
        index = 0
        while index < len(line):
            if in_block:
                end = line.find("*/", index)
                if end < 0:
                    index = len(line)
                else:
                    in_block, index = False, end + 2
            elif in_multiline:
                end = line.find("\"\"\"", index)
                if end < 0:
                    index = len(line)
                else:
                    in_multiline, index = False, end + 3
            elif line.startswith("//", index):
                break
            elif line.startswith("/*", index):
                in_block, index = True, index + 2
            elif line.startswith("\"\"\"", index):
                in_multiline, index = True, index + 3
            elif line[index] == "\"":
                index += 1
                while index < len(line) and line[index] != "\"":
                    index += 2 if line[index] == "\\" else 1
                index += 1
            else:
                text += line[index]
                index += 1
        if untyped.search(text):
            print(f"{path}:{number}: {line.strip()}")
')"
    if [ -z "$untyped_report" ]; then
        pass typed-throws 'every Swift throws clause names its error type'
    else
        while IFS= read -r line; do
            fail typed-throws "untyped throws, spell throws(ErrorType): $line"
        done <<< "$untyped_report"
    fi
fi

# ---------------------------------------------------------------------------
# 12. Every path named by README.md or AGENTS.md resolves.
# ---------------------------------------------------------------------------
# The entry-point docs are what a reader opens first, and a relative link or a
# backticked repository path that no longer resolves sends that reader to a
# file that moved or never existed. Prose review does not catch the drift, so
# the sweep is a rule. A reference may resolve from the file's own directory
# or from the repository root; absolute URLs, anchors, and non-path tokens
# (a repository name, a branch) are ignored. A skip is not a pass: it means no
# README.md or AGENTS.md is tracked at all.

doc_files="$(tracked | grep -E '(^|/)(README|AGENTS)\.md$' || true)"
if [ -z "$doc_files" ]; then
    skip doc-paths 'no README.md or AGENTS.md is tracked'
else
    doc_report="$(printf '%s\n' "$doc_files" | python3 -c '
import os, re, sys
files = [f for f in sys.stdin.read().split() if f]
link_re = re.compile(r"\[[^\]]*\]\(([^)]+)\)")
tok_re = re.compile(chr(96) + "([^" + chr(96) + "\\n]+)" + chr(96))
known_top = ("Applications/", "Platforms/", "Profiles/", "Transports/", "Tools/", "docs/", "Tests/", "releases/", ".devcontainer/", ".github/")

def looks_like_path(token):
    if "/" not in token:
        return False
    if token.startswith(("http://", "https://", "mailto:", "#", "AXOLOTY_", "coaty/", "phynics/", ".axoloty")):
        return False
    if any(c in token for c in "<>{}*"):
        return False
    if " " in token:
        return False
    token = token.rstrip("/")
    if token.startswith(known_top):
        return True
    last = token.rsplit("/", 1)[-1]
    return "." in last and not last.startswith(".")

def is_external(url):
    return url.startswith(("http://", "https://", "mailto:", "#", "//"))

seen = set()
for path in files:
    if path in seen:
        continue
    seen.add(path)
    base = os.path.dirname(path)
    text = open(path, encoding="utf-8").read()
    references = []
    for match in link_re.finditer(text):
        url = match.group(1).strip()
        if not is_external(url):
            references.append(url)
    for match in tok_re.finditer(text):
        token = match.group(1).strip()
        if looks_like_path(token):
            references.append(token)
    for reference in references:
        target = reference.split("#", 1)[0].split("?", 1)[0]
        if not target:
            continue
        candidates = [target]
        if base:
            candidates.append(os.path.join(base, target))
        if not any(os.path.exists(os.path.normpath(candidate)) for candidate in candidates):
            print("%s\t%s" % (path, reference))
')"
    if [ -z "$doc_report" ]; then
        pass doc-paths 'every path referenced by README.md and AGENTS.md resolves'
    else
        while IFS=$'\t' read -r doc_file doc_reference; do
            [ -n "$doc_file" ] && fail doc-paths "$doc_file references $doc_reference, which does not resolve"
        done <<< "$doc_report"
    fi
fi

# ---------------------------------------------------------------------------

printf '\ncheck-invariants: %d passed, %d skipped, %d violation(s)\n' "$checked" "$skipped" "$violations"
[ "$violations" -eq 0 ] || exit 1
