#!/usr/bin/env bash
# The one verification entry point for this repository.
#
# Verification is split into capability tiers because this repository is
# verified from three very different places: a laptop with no embedded
# toolchain, CI with a toolchain and no board, and a bench with a board.
#
#   repo    invariants and repository shape     needs nothing
#   core    locked Core preparation             needs swift and network
#   build   host firmware checks and the         needs a host compiler; the
#           firmware image build per profile    image part needs ESP-IDF
#   broker  broker-only checks                  self-provisions or uses a broker
#   device  flash, monitor, and smoke           needs a physical board
#
# A tier whose capability is absent reports UNAVAILABLE with the reason and is
# NOT counted as a pass. That distinction is the whole point: "I could not run
# it" and "it passed" must never look alike in a report or an issue comment.
#
# Usage:
#   Tools/verify.sh                     run every available tier
#   Tools/verify.sh --tier repo         run one tier
#   Tools/verify.sh --require core      fail if that tier cannot run
#   Tools/verify.sh --allow-skip build:static-storage:<profile>
#                                       let one named check of a required tier
#                                       skip; it is still reported as SKIP
#   Tools/verify.sh --profile <name>    limit build and device tiers
#   Tools/verify.sh --part host         run one part of the build tier: the host
#   Tools/verify.sh --part macro        checks that need a prepared Core, the
#   Tools/verify.sh --part image        macro fixture that needs none, or the
#                                       image checks
#   Tools/verify.sh --list-profiles     print the profiles the build tier builds
#
# The build tier's check list lives in this file and nowhere else. A caller
# that must not accept a skipped check passes `--require build`, which covers
# every `build:<check>` entry, and names each exception with `--allow-skip`.
#
# Exit status: 0 every attempted tier passed, 1 a tier failed, 2 a required
# tier was unavailable, 3 bad usage.

set -uo pipefail

repo_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo_root" || exit 3

requested_tier=''
required_tiers=''
allowed_skips=''
profile_filter=''
build_part=''
list_profiles=0

while [ $# -gt 0 ]; do
    case "$1" in
        --tier) requested_tier="${2:-}"; shift 2 || exit 3 ;;
        --require) required_tiers="$required_tiers ${2:-}"; shift 2 || exit 3 ;;
        --allow-skip) allowed_skips="$allowed_skips ${2:-}"; shift 2 || exit 3 ;;
        --profile) profile_filter="${2:-}"; shift 2 || exit 3 ;;
        --part) build_part="${2:-}"; shift 2 || exit 3 ;;
        --list-profiles) list_profiles=1; shift ;;
        -h|--help) sed -n '2,39p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "verify: unknown argument: $1" >&2; exit 3 ;;
    esac
done

case "$build_part" in
    ''|host|macro|image) ;;
    *) echo "verify: --part takes host, macro or image, not: $build_part" >&2; exit 3 ;;
esac

failed=0
missing_required=0
summary=''

record() {
    summary="$summary$(printf '%-7s %-12s %s' "$1" "$2" "$3")
"
}

# A required tier also covers its `tier:detail` entries: `--require device`
# fails when `device:<profile>` is unavailable. An entry such as
# `build:mqtt-host-seam` stays exact and covers only itself.
is_required() {
    local word
    for word in $required_tiers; do
        case "$1" in "$word"|"$word":*) return 0 ;; esac
    done
    return 1
}

# `--allow-skip` names one check exactly. It never covers a whole tier, so a
# caller cannot excuse checks it did not name.
may_skip() {
    local word
    for word in $allowed_skips; do
        [ "$1" = "$word" ] && return 0
    done
    return 1
}

unavailable() {
    local tier="$1" reason="$2"
    if is_required "$tier" && ! may_skip "$tier"; then
        printf '\n== %s: UNAVAILABLE but required: %s\n' "$tier" "$reason" >&2
        record REQUIRED "$tier" "$reason"
        missing_required=1
    else
        printf '\n== %s: UNAVAILABLE (%s)\n' "$tier" "$reason"
        record SKIP "$tier" "$reason"
    fi
}

wanted() {
    [ -z "$requested_tier" ] || [ "$requested_tier" = "$1" ]
}

# Whether the build tier runs this part. Without --part it runs every part.
build_part_wanted() {
    [ -z "$build_part" ] || [ "$build_part" = "$1" ]
}

# The profiles the build and device tiers cover: every Profiles/<name> that
# declares a profile.json, or the one --profile names.
profiles() {
    local found
    found="$(find Profiles -mindepth 2 -maxdepth 2 -name profile.json 2>/dev/null |
             sed 's|^Profiles/||; s|/profile.json$||' | sort)"
    if [ -n "$profile_filter" ]; then
        echo "$found" | grep -Fx "$profile_filter" || true
    else
        echo "$found"
    fi
}

# CI builds one profile per job. It reads the list from here, so a new profile
# is built without a second list to update.
if [ "$list_profiles" -eq 1 ]; then
    profiles
    exit 0
fi

# ---------------------------------------------------------------------------
# repo
# ---------------------------------------------------------------------------

if wanted repo; then
    printf '\n== repo: repository invariants\n'
    repo_failed=0
    bash Tools/check-invariants.sh || repo_failed=1
    printf '\n== repo: release manifest validator\n'
    python3 Tools/test-validate-release-manifest.py || repo_failed=1
    # The `lock-tag` rule is the only thing that catches a lock whose tag and
    # revision disagree, and it has three outcomes to get right. This drives
    # the real rule over throwaway locks and a throwaway Core checkout so a
    # weakened rule is observed here, not after a release.
    printf '\n== repo: lock-tag invariant regression\n'
    bash Tools/test-check-invariants-lock-tag.sh || repo_failed=1
    # The `doc-paths` rule is the only thing that catches a README or AGENTS
    # path that moved. This drives the real rule over throwaway docs so a
    # weakened rule is observed here, not by a reader following a dead link.
    printf '\n== repo: doc-path invariant regression\n'
    bash Tools/test-check-invariants-doc-paths.sh || repo_failed=1
    # The smoke case set is pinned separately: a validator that expects fewer
    # cases still reports a clean pass on a board, so nothing downstream can
    # catch it shrinking.
    printf '\n== repo: network settings writer\n'
    python3 Tools/test-network-settings.py || repo_failed=1
    printf '\n== repo: required-tier matching\n'
    bash Tools/test-verify-is-required.sh || repo_failed=1
    printf '\n== repo: smoke case coverage\n'
    bash Tools/check-smoke-coverage.sh || repo_failed=1
    Tests/embedded/check-profile-composition.sh || repo_failed=1
    Tests/embedded/check-application-boundary-invariants.sh || repo_failed=1
    printf '\n== repo: linked-storage audit fixtures\n'
    python3 Tools/EmbeddedApplicationMacros/linked_storage_audit.py --selftest || repo_failed=1
    printf '\n== repo: optional app static-storage capacity validation\n'
    python3 Tools/test-application-static-storage-capacity.py || repo_failed=1
    printf '\n== repo: Zenoh contract verification fixtures\n'
    python3 Tests/embedded/test-zenoh-contract-verification.py || repo_failed=1
    printf '\n== repo: first-initialization stack analyzer fixtures\n'
    python3 Tools/EmbeddedApplicationMacros/first_init_stack.py --self-test || repo_failed=1
    printf '\n== repo: first-initialization proof receipt fixtures\n'
    python3 Tools/EmbeddedApplicationMacros/final_init_proof.py --self-test || repo_failed=1
    if [ "$repo_failed" -eq 0 ]; then
        record PASS repo 'invariants hold and the smoke case set matches its baseline'
    else
        record FAIL repo 'see the violations above'
        failed=1
    fi
fi

# ---------------------------------------------------------------------------
# core
# ---------------------------------------------------------------------------

if wanted core; then
    if ! command -v swift >/dev/null 2>&1; then
        unavailable core 'swift is not on PATH, so Core preparation cannot run'
    else
        printf '\n== core: locked Core preparation\n'
        if Tools/prepare-core.sh; then
            record PASS core 'Core prepared at the locked revision'
        else
            record FAIL core 'Core preparation failed'
            failed=1
        fi
    fi
fi

# ---------------------------------------------------------------------------
# build
# ---------------------------------------------------------------------------
# Two kinds of firmware check live here. Host checks compile the real firmware
# sources with a host compiler and need no board, SDK, or broker. Image checks
# need the platform toolchain and produce the firmware image. A check that
# needs a board is never here; it is in `device`.

# Run a check script. Exit 69 from the script means its capability is absent.
# This script does not run under `set -e`, so a failing check is captured here
# instead of aborting the run before the summary.
check_script() {
    local label="$1" reason="$2"
    shift 2
    printf '\n== build: %s\n' "$label"
    "$@"
    local status=$?
    case "$status" in
        0) record PASS "build:$label" 'passed' ;;
        69) unavailable "build:$label" "$reason" ;;
        *) record FAIL "build:$label" 'check failed'; failed=1 ;;
    esac
}

if wanted build && build_part_wanted host; then
    check_script generated-corpus-first-touch \
        'Node, Swift 6.4, or a supported RISC-V object/symbol dumper is unavailable for the generated corpus first-touch fixture' \
        node Tests/embedded/test-generated-corpus-first-touch.mjs
    check_script core-cmake-helper \
        'CMake, Python, make, or a host C compiler is unavailable' \
        Tests/embedded/check-core-cmake-helper.sh
    check_script failed-build-results \
        'node is not available for the failed-build results check' \
        Tests/embedded/check-failed-build-results.sh
    check_script flash-image \
        'node is not available for the flash image check' \
        node Tests/embedded/test-flash-image.mjs
    check_script qualify-sensor-node \
        'git is not available for the sensor-node qualification check' \
        Tests/embedded/check-qualify-sensor-node.sh
    check_script network-config-cache \
        'a host C compiler or make is unavailable for the network configuration cache check' \
        Tests/embedded/check-network-config-cache.sh
    check_script rom-console \
        'no host C compiler is available for the ROM console check' \
        Tests/embedded/run-rom-console-test.sh
    check_script application-entry-report \
        'no host C compiler is available for the application entry report check' \
        Tests/embedded/run-application-entry-report-test.sh
    check_script heap-trace-status \
        'clang or swiftc is unavailable for the heap trace status fixtures' \
        Tests/embedded/run-heap-trace-status-test.sh
    check_script publish-policy \
        'swiftc is unavailable for the host publish policy fixtures' \
        Tests/embedded/run-publish-policy-test.sh
    check_script heap-trace-calibration \
        'clang, node, nm, or python3 is unavailable for the heap trace calibration controls' \
        Tests/embedded/run-heap-trace-calibration-test.sh
    check_script runtime-identity \
        'no host C compiler is available for the runtime identity check' \
        Tests/embedded/run-runtime-identity-test.sh
    check_script shared-flags \
        'no host C compiler is available for the shared flags check' \
        Tests/embedded/run-shared-flags-test.sh
    check_script network-cleanup \
        'no host C compiler is available for the network cleanup check' \
        Tests/embedded/run-network-cleanup-test.sh
    check_script network-settings \
        'no host C compiler is available for the network settings check' \
        Tests/embedded/run-network-settings-test.sh
    check_script mqtt-host-seam \
        'swiftc or a host C compiler is not available for the MQTT seam check' \
        Tests/embedded/run-mqtt-host-test.sh
    check_script profile-isolation \
        'node is not available for the profile isolation check' \
        Tests/embedded/run-profile-isolation-test.sh
    check_script unsupported-validator \
        'node is not available for the unsupported-status validator check' \
        env AXOLOTY_CORPUS_MANIFEST="$repo_root/Applications/device-smoke-agent/fixtures/manifest.json" \
            node Tests/embedded/test-unsupported-validator.mjs
    check_script sample-encoding \
        'node is not available for the sample encoding check' \
        node Tests/embedded/test-sample-encoding.mjs
    check_script presence-validator \
        'node is not available for the presence validator check' \
        node Tests/embedded/test-presence-validator.mjs
    check_script presence-host \
        'swiftc or node is not available for the presence loop check' \
        Tests/embedded/run-presence-host-test.sh
    check_script sensor-node-validator \
        'node is not available for the sensor node validator check' \
        node Tests/embedded/test-sensor-node-validator.mjs
    # The release manifest is the compatibility certificate. This runs the real
    # generator against tracked-shape fixtures, so a backend that silently takes
    # the SDK version for the wrong transport is observed rather than assumed.
    check_script manifest-generator \
        'node is not available for the release-manifest generator check' \
        node Tools/test-write-release-manifest.mjs
    check_script size-report \
        'node is not available for the size report check' \
        node Tools/test-write-size-report.mjs
    # The recovery verdicts come from the router log. These run the parser
    # and the evidence writer on log lines in zenohd's shape, no router needed.
    check_script recovery-evidence \
        'node is not available for the recovery evidence checks' \
        sh -c 'node Tests/embedded/test-router-session-analyzer.mjs && node Tests/embedded/test-recovery-record.mjs && node Tests/embedded/test-evidence-record.mjs'
    check_script recovery-load \
        'node or python3 is not available for the load and relay checks' \
        sh -c 'node Tests/embedded/test-recovery-load.mjs && python3 Tests/embedded/test-tcp-relay.py'
    # The recovery trial (docs/sensor-trial.md), without a board: declared
    # claims, the rig's host tests, the probe build option, and one rehearsed cycle
    # with the real observers and router against a synthetic device.
    check_script sensor-trial \
        'Node 22 or later, python3 or stty is not available for the sensor trial checks' \
        Tests/embedded/sensor-trial/check.sh
    check_script sensor-probes \
        'a host C compiler, python3 or a prepared Core report is not available for the sensor probe check' \
        Tests/sensor-probes/check.sh
    check_script sensor-trial-rehearsal \
        'swift, clang, Node 22 or later, curl, unzip or pkg-config is not available for the trial rehearsal' \
        Tests/embedded/sensor-trial/rig/rehearse.sh
    check_script zenoh-host-seam \
        'swiftc or a host C compiler is not available for the Zenoh seam check' \
        Tests/embedded/run-zenoh-host-test.sh
    # The C-only carrier scenario is the hardware-free half of the Zenoh
    # qualification runner. It builds the real scenario core, the bounded
    # report shim, and the transport-neutral counters against the host fake
    # carrier, runs all thirteen steps, and validates the JSON Lines stream.
    # It is not a device result; the profile gate records that separately.
    check_script zenoh-c-only-scenario \
        'a host C compiler or node is not available for the C-only carrier scenario check' \
        Tests/embedded/run-zenoh-c-only-check.sh
    # The checks above use a fake facade. This runs Core's shared contract suite
    # against the real zenoh-pico backend and a local router. It downloads the
    # pinned zenohd and zenoh-c.
    check_script zenoh-contract-suite \
        'Swift, clang, cmake, node, unzip, pkg-config, or a prepared Core is not available for the Zenoh contract suite' \
        Tests/embedded/run-zenoh-contract-suite.sh
    # The seam above trusts the preparation report. This proves it refuses a
    # report that breaks the contract, so the refusals are observed rather than
    # assumed; a seam that rejected every report would otherwise look identical.
    check_script zenoh-report-contract \
        'node, python3, swiftc, or a prepared Core report is not available for the Zenoh report contract check' \
        Tests/embedded/check-zenoh-report-validation.sh
    # The resolver's path-escape checks are the only thing standing between a
    # reported path and a directory outside the Core checkout. A pattern CMake
    # refuses to parse is indistinguishable at a glance from one that works, so
    # the check runs the real resolver and observes both the diagnostics and the
    # rejections.
    check_script cmake-escape \
        'cmake, python3, or a prepared Core report is not available for the CMake path-escape check' \
        Tests/embedded/check-cmake-escape.sh
    check_script host-smoke \
        'swiftc, a host C compiler, or the prepared Core is not available for the host smoke check' \
        Tests/embedded/run-host-smoke-test.sh

    # The sensor trial verdict is judged offline from saved traces. This runs
    # the capture test and all scripted controls through the public runner, so
    # a verdict that accepts a failing trace is observed without a board.
    check_script sensor-trial-controls \
        'node or git is not available for the sensor trial controls' \
        Tests/embedded/run-sensor-trial-controls.sh
    # The sensor conformance drivers compile the real sensor session against
    # the prepared Core for both transports and compare every observation with
    # its fixture, then replay the trace through the hosted runtime.
    check_script sensor-conformance \
        'node, python3, clang, swift, or a prepared Core is not available for the sensor conformance checks' \
        Tests/sensor-conformance/check.sh
fi

# This host-only macro fixture builds the pinned SwiftSyntax plugin from its
# Package.resolved lock and exercises entry ordering without Core, Docker, an
# SDK, or the RISC-V Embedded Swift target. It is a part of its own because CI
# can run this expensive fixture alongside Core preparation.
if wanted build && build_part_wanted macro; then
    check_script macro-first-init \
        'swift, swiftc, clang, python3, or the locked macro dependencies are unavailable' \
        Tools/EmbeddedApplicationMacros/check-first-init-unit.sh
fi

if wanted build && build_part_wanted image; then
    available_profiles="$(profiles)"
    if [ -z "$available_profiles" ]; then
        if [ -n "$profile_filter" ]; then
            unavailable build "no profile is named $profile_filter"
        else
            unavailable build 'no profile declares a build yet'
        fi
    elif ! command -v idf.py >/dev/null 2>&1; then
        unavailable build 'idf.py is not on PATH, so no firmware image can be produced'
    else
        for profile in $available_profiles; do
            printf '\n== build: %s\n' "$profile"
            if [ -x "Profiles/$profile/build.sh" ]; then
                if "Profiles/$profile/build.sh"; then
                    record PASS "build:$profile" 'image built'
                    # The build runs its post-link gates itself and fails on a
                    # violation. A gate that does not apply ends quietly inside
                    # a passing build, so each one is reported from the
                    # evidence that build left: a profile that loses its
                    # budget shows as a SKIP here, not as a green build.
                    check_script "size-budget:$profile" \
                        'the profile declares no build budget that applies to this image' \
                        Tests/embedded/check-image-gates.sh size-budget "$profile"
                    check_script "state-limit:$profile" \
                        'python3 is not available to read the linked image' \
                        Tests/embedded/check-image-gates.sh state-limit "$profile"
                    check_script "static-storage:$profile" \
                        'the application declares no applicationStaticStorageBytes, so no static-storage budget is enforced' \
                        Tests/embedded/check-image-gates.sh static-storage "$profile"
                else
                    record FAIL "build:$profile" 'build failed'
                    failed=1
                fi
            else
                record FAIL "build:$profile" 'the profile declares no executable build.sh'
                failed=1
            fi
            check_script "reproducible-build:$profile" \
                'idf.py is required to rebuild the firmware' \
                Tests/embedded/check-reproducible-build.sh "$profile"
            check_script "swift-linker:$profile" \
                'idf.py is required to link the firmware' \
                Tests/embedded/check-swift-linker.sh "$profile"
        done
    fi
fi

# ---------------------------------------------------------------------------
# broker
# ---------------------------------------------------------------------------
# A broker-only check needs a reachable MQTT broker but no board. The owned
# check self-provisions one when no operator broker is configured. Checks that
# need a broker *and* a board are device checks and belong to `device`.

if wanted broker; then
    broker_host=${AXOLOTY_MQTT_HOST:-}
    broker_port=${AXOLOTY_MQTT_PORT:-1883}
    broker_checks="$(find Tests/embedded/broker -maxdepth 1 -type f -name '*.sh' 2>/dev/null | sort)"
    if [ -z "$broker_checks" ]; then
        if [ -z "$broker_host" ]; then
            unavailable broker 'AXOLOTY_MQTT_HOST is unset and no self-provisioned broker check is owned yet'
        else
            unavailable broker 'a broker is configured, but no broker-only check is owned yet'
        fi
    elif [ -n "$broker_host" ] && ! (exec 3<>"/dev/tcp/$broker_host/$broker_port") 2>/dev/null; then
        unavailable broker "no MQTT broker is reachable at $broker_host:$broker_port"
    else
        for broker_check in $broker_checks; do
            printf '\n== broker: %s\n' "$broker_check"
            if "$broker_check"; then
                record PASS "broker:$(basename "$broker_check")" 'passed'
            else
                broker_status=$?
                if [ "$broker_status" -eq 69 ]; then
                    unavailable broker "the broker check toolchain is unavailable for $(basename "$broker_check")"
                else
                    record FAIL "broker:$(basename "$broker_check")" 'check failed'
                    failed=1
                fi
            fi
        done
    fi
fi

# ---------------------------------------------------------------------------
# device
# ---------------------------------------------------------------------------
# A device tier needs an operator to name the board. It is never inferred, and
# it never runs by accident: ordinary verification does not probe hardware.

if wanted device; then
    if [ -z "${AXOLOTY_DEVICE_PORT:-}" ]; then
        unavailable device 'AXOLOTY_DEVICE_PORT is unset, so no board is attached to this run'
    elif ! command -v idf.py >/dev/null 2>&1; then
        unavailable device 'idf.py is not on PATH, so nothing can be flashed'
    else
        for profile in $(profiles); do
            printf '\n== device: %s on %s\n' "$profile" "$AXOLOTY_DEVICE_PORT"
            if [ -x "Profiles/$profile/qualify.sh" ]; then
                status=0
                "Profiles/$profile/qualify.sh" || status=$?
                case "$status" in
                    0) record PASS "device:$profile" 'qualification passed' ;;
                    # 69 means the capability is absent on this host (for
                    # example a profile that needs a compiled host peer).
                    69) unavailable "device:$profile" 'qualification needs a capability this run does not have' ;;
                    *) record FAIL "device:$profile" 'qualification failed'; failed=1 ;;
                esac
            else
                record FAIL "device:$profile" 'the profile declares no executable qualify.sh'
                failed=1
            fi
            # A profile may own additional device gates, one per check, named
            # qualify-<check>.sh. Each writes its own evidence record and
            # records `unexecuted` when the board cannot drive it, so a gate
            # that could not run does not block the ones that could.
            for extra in Profiles/"$profile"/qualify-*.sh; do
                [ -f "$extra" ] || continue
                [ -x "$extra" ] || continue
                label=$(basename "$extra" .sh)
                printf '\n== device: %s %s on %s\n' "$profile" "$label" "$AXOLOTY_DEVICE_PORT"
                status=0
                "$extra" || status=$?
                case "$status" in
                    0) record PASS "device:$profile:$label" 'gate completed' ;;
                    # 69 means the gate ran but this run could not drive the
                    # check: it wrote its own `unexecuted` evidence record. That
                    # is a SKIP for the tier, never a pass.
                    69) unavailable "device:$profile:$label" 'the gate could not run its check on this host' ;;
                    *) record FAIL "device:$profile:$label" 'gate failed'; failed=1 ;;
                esac
            done
        done
    fi
fi

# ---------------------------------------------------------------------------

printf '\n---- verify summary ----\n%s' "$summary"

# A SKIP is a statement about this run, not about the repository. The toolchain
# lives in a container, so a bare host almost always skips everything below the
# repo tier. Say so here, where the reader actually is, rather than letting them
# conclude the work is unverifiable.
if grep -q '^SKIP' <<<"$summary"; then
    printf '\nA tier skipped. Before concluding anything is unverifiable, run\n'
    printf '"docker images" and read docs/container-builds.md: axoloty-embedded-dev,\n'
    printf 'built from .devcontainer/Dockerfile, carries Swift and ESP-IDF, and the\n'
    printf 'build and core tiers run inside it.\n'
fi

if [ "$failed" -ne 0 ]; then
    printf 'verify: FAILED\n'
    exit 1
fi
if [ "$missing_required" -ne 0 ]; then
    printf 'verify: a required tier could not run here\n'
    exit 2
fi
printf 'verify: every attempted tier passed. A SKIP line is not a pass; quote it as-is when reporting.\n'
