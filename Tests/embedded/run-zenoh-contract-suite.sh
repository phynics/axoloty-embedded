#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Runs Core's shared Zenoh facade contract suite against the zenoh-pico backend.
#
# The suite, its fixture and the facade header come from the prepared Core
# commit through `git archive`, into scratch. Nothing of Core is copied into
# this repository. The backend is the production source over the pinned
# zenoh-pico, built for this host with the options the firmware component sets.
#
# The suite opens peer sessions with no endpoint, which zenoh-pico cannot do.
# Tests/zenoh-contract/backend/contract_backend.c turns them into client
# sessions to a local zenohd, which is the mode the firmware ships.
#
# The tests that fail must be exactly the ones in
# Tests/zenoh-contract/known-failures.json. A new failure and a listed test
# that passes both fail this check.
#
# This is a host check. It is not a device result.
#
# Usage: run-zenoh-contract-suite.sh [--receive-only | --reconnect-only | --try-publish-only | --pressure-only |
#                                     --retirement-only]
#
# Exit status: 0 passed, 1 failed, 69 required tool or input missing.

set -eu

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)
harness="$repo_root/Tests/zenoh-contract"
transport_main="$repo_root/Transports/zenoh-pico/main"
component="$repo_root/Platforms/esp32c6-idf/components/zenoh_pico"
bounds_include="$repo_root/Tests/host-carrier-bounds/include"

# After Core preparation, the focused checks need no Swift or the host publisher.
# The reconnect and pressure checks need a router.
only=$*
case "$only" in
    "") extra_tools="swift curl unzip pkg-config" ;;
    --receive-only|--try-publish-only) extra_tools="" ;;
    --reconnect-only|--pressure-only) extra_tools="curl unzip" ;;
    --retirement-only) extra_tools="swiftc curl unzip" ;;
    *) echo "usage: $0 [--receive-only | --reconnect-only | --try-publish-only | --pressure-only | --retirement-only]" >&2; exit 64 ;;
esac
for tool in clang cmake node python3 git tar $extra_tools; do
    command -v "$tool" >/dev/null 2>&1 || {
        echo "Zenoh contract suite requires '$tool'" >&2
        exit 69
    }
done
case "$(uname -s)-$(uname -m)" in
    Linux-x86_64) ;;
    *) echo "Zenoh contract suite: the pinned zenohd and zenoh-c archives are for Linux x86_64" >&2; exit 69 ;;
esac

scratch=${AXOLOTY_SCRATCH:-"$repo_root/.axoloty"}
report=${AXOLOTY_PREPARATION_REPORT:-"$scratch/core-preparation.json"}
[ -f "$report" ] || "$repo_root/Tools/prepare-core.sh" >&2 || true
[ -f "$report" ] || {
    echo "Zenoh contract suite: Core preparation report is missing: $report" >&2
    exit 69
}
"$repo_root/Tools/prepare-zenoh-pico.sh" >&2
pico="$scratch/zenoh-pico"

core_dir=$(node -p 'require(process.argv[1]).core.sourceDir' "$report")
core_sha=$(node -p 'require(process.argv[1]).core.sha' "$report")
facade_sha=$(node -p 'require(process.argv[1]).zenohCore.facadeHeaderSHA256' "$report")

work="$scratch/zenoh-contract"
stage="$work/package"
backend="$work/backend"
mkdir -p "$backend"
rm -rf "$stage"
cp -R "$harness" "$stage"

router_pids=''
cleanup() {
    for pid in $router_pids; do kill "$pid" 2>/dev/null || true; done
}
trap cleanup EXIT INT TERM

# Starts a zenohd with the given extra arguments and sets `port`.
start_router() {
    log=$1
    shift
    port=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
    (cd "$zenohd_dir" && exec ./zenohd -l "tcp/127.0.0.1:$port" --no-multicast-scouting "$@") > "$log" 2>&1 &
    router_pids="$router_pids $!"
    python3 - "$port" <<'PY' || { cat "$log" >&2; exit 1; }
import socket, sys, time
for _ in range(100):
    try:
        socket.create_connection(("127.0.0.1", int(sys.argv[1])), 1).close()
        sys.exit(0)
    except OSError:
        time.sleep(0.1)
sys.exit("Zenoh contract suite: the router did not start")
PY
}

# --- Core's part, from the exact commit -------------------------------------
# The report is the only source of Core paths.
core_package=$(node -p '
const path = require("path"), { core, zenohCore } = require(process.argv[1]);
path.relative(core.sourceDir, path.resolve(zenohCore.sourceDir, "../.."));
' "$report")
archive="$work/core.tar"
git -c safe.directory="$core_dir" -C "$core_dir" archive -o "$archive" "$core_sha" \
    "$core_package/ContractSuite" \
    "$core_package/Sources/AxolotyZenohContract" \
    "$core_package/Sources/CAxolotyZenoh/include/axoloty_zenoh.h"
tar -xf "$archive" -C "$stage" --strip-components="$(printf '%s\n' "$core_package" | tr / '\n' | wc -l)"
actual_sha=$(sha256sum "$stage/Sources/CAxolotyZenoh/include/axoloty_zenoh.h" | cut -d' ' -f1)
[ "$actual_sha" = "$facade_sha" ] || {
    echo "Zenoh contract suite: the facade header does not match the preparation report" >&2
    exit 1
}
# The suite reads the receive queue length from the header, where Core has its host
# length. The staged copy gets the firmware's. A second #define does not work:
# Swift keeps reading the first one.
queue_frames=$(sed -n 's/^#define ZENOH_PICO_QUEUE_CAPACITY \([0-9]*\)$/\1/p' "$transport_main/zenoh_carrier_bounds.h")
sed -i "s/^#define AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY .*/#define AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY $queue_frames/" \
    "$stage/Sources/CAxolotyZenoh/include/axoloty_zenoh.h"
# shellcheck disable=SC2015  # the block runs when either test fails
[ -n "$queue_frames" ] &&
    grep -qx "#define AXOLOTY_ZENOH_RECEIVE_QUEUE_CAPACITY $queue_frames" \
        "$stage/Sources/CAxolotyZenoh/include/axoloty_zenoh.h" || {
    echo "Zenoh contract suite: cannot set the firmware's receive queue length" >&2
    exit 1
}
contract=$(node -p 'require(process.argv[1]).contractVersion' \
    "$stage/Sources/AxolotyZenohContract/Resources/axoloty-zenoh-facade-v2.json")

# --- zenoh-pico with the firmware's options ---------------------------------
topic_bytes=$(sed -n 's/^#define AXOLOTY_CARRIER_MAX_TOPIC_BYTES //p' "$bounds_include/axoloty_carrier_bounds.h")
payload_bytes=$(sed -n 's/^#define AXOLOTY_CARRIER_MAX_PAYLOAD_BYTES //p' "$bounds_include/axoloty_carrier_bounds.h")
cat > "$work/frag.cmake" <<CMAKE
include("$component/fragmentation.cmake")
axoloty_zenoh_pico_frag_max_size($payload_bytes $topic_bytes size)
file(WRITE "$work/frag.txt" "\${size}")
CMAKE
cmake -P "$work/frag.cmake"
{
    echo "FRAG_MAX_SIZE=$(cat "$work/frag.txt")"
    python3 "$script_dir/read-zenoh-contract-options.py" "$component/CMakeLists.txt" "$pico/include/zenoh-pico/config.h.in"
} > "$work/options.txt"
# The firmware's redirects. zenoh-pico's project() reads this, in its own directory.
cat > "$work/transport-lock.cmake" <<CMAKE
include("$component/transport_lock.cmake")
axoloty_zenoh_pico_lock_transport("\${CMAKE_CURRENT_SOURCE_DIR}")
CMAKE
set --
while IFS= read -r option; do set -- "$@" "-D$option"; done < "$work/options.txt"
# build_pico NAME C-FLAGS CMAKE-OPTION... leaves a library in $work/NAME.
build_pico() {
    name=$1
    flags=$2
    shift 2
    cmake -S "$pico" -B "$work/$name" -DCMAKE_BUILD_TYPE=Release -DCMAKE_C_COMPILER=clang \
        -DCMAKE_C_FLAGS="$flags" -DCMAKE_PROJECT_INCLUDE="$work/transport-lock.cmake" \
        -DCMAKE_POSITION_INDEPENDENT_CODE=ON -DBUILD_SHARED_LIBS=OFF -DBUILD_TESTING=OFF \
        -DBUILD_TOOLS=OFF -DBUILD_EXAMPLES=OFF "$@" > "$work/$name-configure.log" 2>&1 || {
        tail -n 20 "$work/$name-configure.log" >&2
        exit 1
    }
    cmake --build "$work/$name" -j2 > "$work/$name-build.log" 2>&1 || {
        tail -n 20 "$work/$name-build.log" >&2
        exit 1
    }
}
build_pico pico "" "$@"
pico_config=$(find "$work/pico" "$pico/include" -name config.h -path '*zenoh-pico*' | head -n 1)
pico_library=$(find "$work/pico" -name 'libzenohpico*.a' | head -n 1)
[ -n "$pico_config" ] && [ -n "$pico_library" ] || {
    echo "Zenoh contract suite: the zenoh-pico build left no config.h or library" >&2
    exit 1
}
# An option zenoh-pico's own build ignores would test another configuration.
python3 - "$work/options.txt" "$pico_config" "$pico/include/zenoh-pico/config.h.in" <<'PY'
import re, sys
options = dict(line.strip().split("=") for line in open(sys.argv[1]))
defined = dict(re.findall(r"^#define (\w+) (\S+)", open(sys.argv[2]).read(), re.M))
aliases = {"FRAG_MAX_SIZE": "Z_FRAG_MAX_SIZE", "BATCH_UNICAST_SIZE": "Z_BATCH_UNICAST_SIZE",
           "BATCH_MULTICAST_SIZE": "Z_BATCH_MULTICAST_SIZE"}
# A `#cmakedefine` option that is 0 is left undefined, on the device as well.
optional = set(re.findall(r"^#cmakedefine\s+(\w+)", open(sys.argv[3]).read(), re.M))
host = {name: defined.get(aliases.get(name, name), "0" if name in optional else "missing") for name in options}
wrong = [f"{name}: firmware {value}, host {host[name]}" for name, value in options.items() if host[name] != value]
if len(options) < 30 or wrong:
    sys.exit("Zenoh contract suite: the host zenoh-pico differs from the firmware's:\n  " + "\n  ".join(wrong))
PY

# --- The backend, exporting the facade only ---------------------------------
# zenoh-pico and zenoh-c define the same names. Hiding zenoh-pico's lets the
# test publisher in the same process use the real zenoh-c.
printf '{ global: axoloty_zenoh_*; local: *; };\n' > "$work/exports.map"
pico_include=$(dirname -- "$(dirname -- "$pico_config")")
compile() {
    output=$1
    shift
    clang -std=gnu11 -O1 -g -fPIC -Wall -Wextra -DZENOH_LINUX -DZENOH_C_STANDARD=11 \
        -I "$harness/backend" -I "$transport_main" -I "$component" -I "$bounds_include" \
        -I "$stage/Sources/CAxolotyZenoh/include" -isystem "$pico_include" -isystem "$pico/include" \
        "$@" -o "$backend/$output"
}
compile facade.o -Daxoloty_zenoh_open=axoloty_zenoh_backend_open -c "$transport_main/zenoh_pico_facade.c"
# The same source with its own open, for a program that is not the suite.
compile facade-direct.o -c "$transport_main/zenoh_pico_facade.c"
compile diagnostics.o -c "$transport_main/carrier_diagnostics.c"
compile link.o -c "$transport_main/zenoh_link.c"
compile queue.o -c "$transport_main/zenoh_pico_queue.c"
compile checksum.o -c "$transport_main/zenoh_checksum.c"
compile validation.o -c "$transport_main/zenoh_sample_validation.c"
# Every program needs the implementations of the redirected calls.
compile transport-lock.o -c "$component/transport_lock.c"
compile tcp-deadline.o -c "$component/tcp_deadline.c"
if [ -z "$only" ] || [ "$only" = --try-publish-only ]; then
    compile try-publish "$harness/try-publish.c" "$transport_main/zenoh_try_publish.c" \
        -I "$repo_root/Interop" -DAXOLOTY_TRY_PUBLISH=1 -DAXOLOTY_BACKGROUND_PUBLISH=1 \
        "$transport_main/axoloty_carrier_v1.c" \
        "$component/transport_lock.c" -Wl,--wrap=_z_send_n_msg,--wrap=_z_link_send_wbuf \
        -Wl,--wrap=send,--wrap=_z_new_transport,--wrap=axoloty_transport_lock_within \
        "$backend/queue.o" "$backend/diagnostics.o" "$backend/link.o" "$backend/validation.o" "$backend/checksum.o" \
        "$backend/tcp-deadline.o" "$pico_library" -lpthread -lrt -lm
    "$backend/try-publish"
    [ "$only" != --try-publish-only ] || exit 0
fi
# Drive the callback directly so the failed allocation can only belong to
# the conversion. Leave the shared library and the other tests untouched.
compile receive-sample "$harness/receive-sample.c" -Wl,--wrap=z_malloc \
    "$backend/queue.o" "$backend/diagnostics.o" "$backend/link.o" "$backend/validation.o" "$backend/checksum.o" \
    "$backend/transport-lock.o" "$backend/tcp-deadline.o" "$pico_library" -lpthread -lrt -lm
"$backend/receive-sample"
[ "$only" != --receive-only ] || exit 0

zenohd_dir=$("$script_dir/provision-zenohd.sh" "$scratch/zenohd")

# Manual diagnostic. Two nine-second pauses and one early resume, outside CI.
if [ "$only" = --pressure-only ]; then
    compile timeout.o -DAXOLOTY_PROBE_SEND_TIMEOUT=1 -c "$component/tcp_deadline.c"
    for variant in tcp-deadline timeout; do
        compile "pressure-$variant" "$harness/synchronous-pressure.c" -Wl,--wrap=send \
            "$backend/queue.o" "$backend/diagnostics.o" "$backend/link.o" "$backend/validation.o" "$backend/checksum.o" \
            "$backend/transport-lock.o" "$backend/$variant.o" "$pico_library" -lpthread -lrt -lm
    done
    start_router "$work/pressure-router.log"
    python3 "$harness/synchronous-pressure.py" "$port" "$backend/pressure-tcp-deadline" "$backend/pressure-timeout"
    exit 0
fi

# --- Stream retirement through the carrier table ------------------------------
# The production Swift carrier and C table over the backend above, against a
# router. `send` is wrapped to cut one write short and count every
# later write on that stream. The allocator is wrapped to fail on request,
# and the open and the close to record their order. Embedded Swift, as in the
# firmware.
if [ -z "$only" ] || [ "$only" = --retirement-only ]; then
    carrier="$work/carrier"
    rm -rf "$carrier"
    mkdir -p "$carrier"
    swift_sources() {
        for source in "$1"/*.swift; do
            [ -f "$source" ] && printf '%s\n' "$source"
        done
    }
    json_core_dir=$(node -p 'require(process.argv[1]).jsonCore.sourceDir' "$report")
    wire_dir=$(node -p 'require(process.argv[1]).portablePackages[0].sourcePath' "$report")
    zenoh_core_dir=$(node -p 'require(process.argv[1]).zenohCore.sourceDir' "$report")
    facade_modulemap=$(node -p 'require(process.argv[1]).zenohCore.moduleMap' "$report")
    # shellcheck disable=SC2016  # a JavaScript program; the shell must not expand it
    unicode_tables=$(swiftc -print-target-info | node -e '
const info = JSON.parse(require("fs").readFileSync(0, "utf8"));
process.stdout.write(`${info.paths.runtimeResourcePath}/embedded/${info.target.moduleTriple}/libswiftUnicodeDataTables.a`);
')
    [ -f "$unicode_tables" ] || {
        echo "Zenoh contract suite: the Swift toolchain has no Embedded Swift for this host" >&2
        exit 69
    }
    embedded="-swift-version 6 -enable-experimental-feature Embedded -enable-experimental-feature Lifetimes -parse-as-library -wmo"
    # shellcheck disable=SC2046,SC2086  # source lists and options, split on purpose
    {
        swiftc $embedded -package-name IkigaJSON -module-name _JSONCore \
            -emit-module -emit-module-path "$carrier/_JSONCore.swiftmodule" \
            -c $(swift_sources "$json_core_dir") $(swift_sources "$json_core_dir/Parser") \
            $(swift_sources "$json_core_dir/SIMD") -o "$carrier/_JSONCore.o" &&
        swiftc $embedded -module-name AxolotyWire -I "$carrier" \
            -emit-module -emit-module-path "$carrier/AxolotyWire.swiftmodule" \
            -c $(swift_sources "$wire_dir") -o "$carrier/AxolotyWire.o" &&
        swiftc $embedded -module-name AxolotyZenohCore -I "$carrier" \
            -Xcc -fmodule-map-file="$facade_modulemap" \
            -emit-module -emit-module-path "$carrier/AxolotyZenohCore.swiftmodule" \
            -c $(swift_sources "$zenoh_core_dir") -o "$carrier/AxolotyZenohCore.o"
    } > "$carrier/core-build.log" 2>&1 || {
        tail -n 30 "$carrier/core-build.log" >&2
        exit 1
    }
    cat > "$carrier/bridge.h" <<'BRIDGE'
#include "axoloty_carrier_v1.h"
#include "axoloty_platform_v1.h"
#include "zenoh_host_test.h"
BRIDGE
    compile carrier-table.o -I "$repo_root/Interop" -c "$transport_main/axoloty_carrier_v1.c"
    compile stream-retirement.o -I "$repo_root/Interop" -c "$harness/stream-retirement.c"
    swiftc -enable-experimental-feature Embedded -parse-as-library -wmo -D EMBEDDED_ZENOH_HOST_TEST \
        -I "$carrier" -I "$transport_main" -I "$script_dir" -I "$repo_root/Interop" \
        -import-objc-header "$carrier/bridge.h" \
        -Xcc -I"$transport_main" \
        -Xcc -fmodule-map-file="$facade_modulemap" \
        -Xcc -fmodule-map-file="$script_dir/zenoh_host_test.modulemap" \
        "$transport_main/ZenohCarrier.swift" \
        "$repo_root/Tests/host-carrier-bounds/Sources/HostCarrierBounds/CarrierBounds.swift" \
        "$backend/stream-retirement.o" "$backend/carrier-table.o" "$backend/facade-direct.o" \
        "$backend/queue.o" "$backend/diagnostics.o" "$backend/link.o" "$backend/validation.o" "$backend/checksum.o" \
        "$backend/transport-lock.o" "$backend/tcp-deadline.o" \
        "$carrier/_JSONCore.o" "$carrier/AxolotyWire.o" "$carrier/AxolotyZenohCore.o" \
        "$unicode_tables" "$pico_library" -Xlinker --wrap=send -Xlinker --wrap=z_malloc \
        -Xlinker --wrap=z_open -Xlinker --wrap=z_close -Xlinker --wrap=axoloty_transport_forget_end \
        -Xlinker -lpthread -Xlinker -lrt -Xlinker -lm \
        -o "$backend/stream-retirement" > "$carrier/build.log" 2>&1 || {
        grep -E 'error|undefined' "$carrier/build.log" >&2 || tail -n 30 "$carrier/build.log" >&2
        exit 1
    }
    # The short lease makes the executor try a keep-alive within a second.
    start_router "$work/retirement-router.log" --cfg 'transport/link/tx/lease:2000'
    "$backend/stream-retirement" "$port" "${router_pids##* }" || {
        tail -n 40 "$work/retirement-router.log" >&2
        exit 1
    }
    [ "$only" != --retirement-only ] || exit 0
fi

# --- The facade against zenoh-pico's reconnect ------------------------------
# AddressSanitizer reports a use of the link that the reconnect frees.
# ThreadSanitizer does not start in CI's container. The short lease makes
# zenoh-pico notice a cut connection in under a second.
build_pico pico-asan "-fsanitize=address -g" "$@"
compile reconnect-serialization -fsanitize=address -fuse-ld=lld "$harness/reconnect-serialization.c" \
    -Wl,--wrap=connect,--wrap=poll \
    -Wl,--wrap=_z_client_reopen_task_fn,--wrap=_z_send_n_msg,--wrap=_z_transport_clear,--wrap=_zp_unicast_fetch_zid \
    "$transport_main/zenoh_pico_facade.c" "$transport_main/zenoh_pico_queue.c" \
    "$transport_main/carrier_diagnostics.c" "$transport_main/zenoh_link.c" "$transport_main/zenoh_checksum.c" \
    "$transport_main/zenoh_sample_validation.c" "$component/transport_lock.c" "$component/tcp_deadline.c" \
    "$(find "$work/pico-asan" -name 'libzenohpico*.a' | head -n 1)" -lpthread -lrt -lm
start_router "$work/reconnect-router.log" --cfg 'transport/link/tx/lease:2000'
"$backend/reconnect-serialization" "$port"
[ "$only" != --reconnect-only ] || exit 0

zenoh_c=$("$script_dir/provision-zenoh-c.sh" "$scratch/zenoh-host")
compile contract.o -c "$harness/backend/contract_backend.c"
clang -shared -Wl,--version-script="$work/exports.map" -Wl,--no-undefined \
    -o "$backend/libaxoloty_zenoh_pico.so" \
    "$backend/facade.o" "$backend/queue.o" "$backend/diagnostics.o" "$backend/link.o" "$backend/validation.o" "$backend/checksum.o" "$backend/contract.o" \
    "$backend/transport-lock.o" "$backend/tcp-deadline.o" "$pico_library" -lpthread -lrt -lm

# --- Build and run ----------------------------------------------------------
export AXOLOTY_ZENOH_CONTRACT_BACKEND="$backend"
export PKG_CONFIG_PATH="$zenoh_c/lib/pkgconfig"
export LD_LIBRARY_PATH="$zenoh_c/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
swift build --build-tests --package-path "$stage" --scratch-path "$work/swift" > "$work/swift-build.log" 2>&1 || {
    grep -E 'error|undefined|ld[^ ]*: ' "$work/swift-build.log" >&2 || tail -n 30 "$work/swift-build.log" >&2
    exit 1
}

start_router "$work/router.log"
export AXOLOTY_ZENOH_CONTRACT_ROUTER="tcp/127.0.0.1:$port"

# Link separately so only this test injects an undeclare failure.
compile failed-undeclare "$harness/failed-undeclare.c" -Wl,--wrap=z_undeclare_subscriber \
    "$backend/facade.o" "$backend/queue.o" "$backend/diagnostics.o" "$backend/link.o" "$backend/validation.o" \
    "$backend/checksum.o" "$backend/contract.o" "$backend/transport-lock.o" "$backend/tcp-deadline.o" "$pico_library" -lpthread -lrt -lm
"$backend/failed-undeclare"

rm -f "$work"/results*.xml
suite_status=0
swift test --skip-build --package-path "$stage" --scratch-path "$work/swift" \
    --xunit-output "$work/results.xml" > "$work/suite.log" 2>&1 || suite_status=$?

# The suite cannot hold an unsubscribe on its way to the router, so this does.
clang -std=gnu11 -O1 -g -Wall -Wextra -I "$stage/Sources/CAxolotyZenoh/include" \
    -I "$stage/Sources/CAxolotyZenohTestSupport/include" -isystem "$zenoh_c/include" \
    "$harness/unsubscribe-in-flight.c" "$stage/Sources/CAxolotyZenohTestSupport/test_publisher.c" \
    -L "$backend" -laxoloty_zenoh_pico -Wl,-rpath,"$backend" -L "$zenoh_c/lib" -lzenohc \
    -o "$work/unsubscribe-in-flight"
in_flight_status=0
python3 "$harness/unsubscribe-in-flight.py" "$port" "$work/unsubscribe-in-flight" || in_flight_status=1

# The suite opens peer sessions only, so it cannot tell what the backend refuses.
clang -std=gnu11 -O1 -g -Wall -Wextra -I "$stage/Sources/CAxolotyZenoh/include" \
    "$harness/refused-configurations.c" -L "$backend" -laxoloty_zenoh_pico -Wl,-rpath,"$backend" \
    -o "$work/refused-configurations"
refused_status=0
"$work/refused-configurations" "$AXOLOTY_ZENOH_CONTRACT_ROUTER" || refused_status=1

echo "Zenoh facade contract $contract, Core $core_sha"
python3 "$script_dir/check-zenoh-contract-results.py" \
    "$work/results-swift-testing.xml" "$harness/known-failures.json" "$suite_status" || {
    # CI keeps no files, so the output has to be enough to diagnose a failure.
    issues=$(awk '/recorded an issue/ { show = 1; print; next } /^↳/ { if (show) print; next } { show = 0 }' \
        "$work/suite.log")
    if [ -n "$issues" ]; then
        echo "Every failed assertion, known failures included:" >&2
        printf '%s\n' "$issues" | head -n 200 >&2
    else
        echo "The suite recorded no failed assertion. The end of its log:" >&2
        tail -n 40 "$work/suite.log" >&2
    fi
    echo "Zenoh contract suite: the full log is $work/suite.log" >&2
    exit 1
}
[ "$in_flight_status" -eq 0 ] && [ "$refused_status" -eq 0 ]
