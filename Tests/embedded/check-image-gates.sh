#!/bin/sh
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Report one post-link gate of a profile's image build.
#
# Profiles/<profile>/build.sh runs the gates and fails on a violation. A gate
# that does not apply ends quietly inside a passing build: a profile without a
# build budget prints `size budget: not-configured`, and an application without
# `applicationStaticStorageBytes` prints `policy not configured`. This script
# reads the evidence that build left and gives each gate its own result, so a
# gate that stopped applying is reported and never counted as a pass.
#
# Usage: check-image-gates.sh size-budget|state-limit|static-storage <profile>
#
#   size-budget     the enforcement recorded in <build>/size.json
#   state-limit     re-reads the application State stride from the linked ELF
#   static-storage  the receipt in <evidence>/static-storage-policy.json
#
# Run it after the profile's build, with the same AXOLOTY_SCRATCH,
# EMBEDDED_PROOF_ROOT, EMBEDDED_BUILD_DIR, and EMBEDDED_EVIDENCE_DIR.
#
# Exit status: 0 the gate ran and held, 1 it failed or left no evidence,
# 64 bad usage, 69 the gate does not apply to this image or a tool is missing.

set -eu

if [ "$#" -ne 2 ]; then
    echo "usage: check-image-gates.sh size-budget|state-limit|static-storage <profile>" >&2
    exit 64
fi
gate=$1
profile=$2

script_dir=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
repo_root=$(git -C "$script_dir" rev-parse --show-toplevel)
profile_dir="$repo_root/Profiles/$profile"
if [ ! -f "$profile_dir/profile.json" ]; then
    echo "check-image-gates: no such profile: $profile" >&2
    exit 64
fi

scratch=${AXOLOTY_SCRATCH:-"$repo_root/.axoloty"}
AXOLOTY_PROFILE_DIR="$profile_dir"
# shellcheck source=../../Platforms/esp32c6-idf/tools/profile-build-env.sh
. "$repo_root/Platforms/esp32c6-idf/tools/profile-build-env.sh"
default_proof_root=$(axoloty_default_proof_root "$scratch")
proof_root=${EMBEDDED_PROOF_ROOT:-"$default_proof_root"}
build_dir=${EMBEDDED_BUILD_DIR:-"$proof_root/build"}
evidence_dir=${EMBEDDED_EVIDENCE_DIR:-"$proof_root/working-evidence"}

need() {
    command -v "$1" >/dev/null 2>&1 || {
        echo "check-image-gates: $1 is required for the $gate gate" >&2
        exit 69
    }
}

# Prints a field of a JSON evidence file. A missing file is a failure, not a
# skip: the build removes the file before it starts and writes it only after
# the gate ran.
read_status() {
    if [ ! -f "$1" ]; then
        echo "check-image-gates: $profile left no $(basename "$1"); build the profile first" >&2
        exit 1
    fi
    node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); const v = process.argv[2].split(".").reduce((o, k) => (o == null ? undefined : o[k]), r); if (typeof v !== "string") process.exit(1); process.stdout.write(v);' \
        "$1" "$2" || {
        echo "check-image-gates: $1 records no $2" >&2
        exit 1
    }
}

case "$gate" in
    size-budget)
        need node
        report="$build_dir/size.json"
        status=$(read_status "$report" enforcement.status)
        case "$status" in
            passed)
                # shellcheck disable=SC2016  # a JavaScript program; the shell must not expand it
                node -e 'const r = JSON.parse(require("fs").readFileSync(process.argv[1], "utf8")); for (const e of r.enforcement.results) console.log(`size budget: ${e.metric} ${e.measured} B of ${e.budget} B`);' "$report"
                ;;
            not-configured|not-applicable)
                echo "check-image-gates: $profile size budget is $status" >&2
                exit 69
                ;;
            *)
                echo "check-image-gates: $profile size budget is $status" >&2
                exit 1
                ;;
        esac
        ;;
    state-limit)
        need node
        need python3
        elf="$build_dir/axoloty-swift.elf"
        if [ ! -f "$elf" ]; then
            echo "check-image-gates: $profile left no linked image at $elf; build the profile first" >&2
            exit 1
        fi
        application_dir=$(node "$repo_root/Tools/select-profile-application.mjs" "$profile_dir")
        python3 "$repo_root/Tools/EmbeddedApplicationMacros/application_state_limit.py" \
            --elf "$elf" --app-manifest "$application_dir/app.json"
        ;;
    static-storage)
        need node
        receipt="$evidence_dir/static-storage-policy.json"
        status=$(read_status "$receipt" status)
        case "$status" in
            enforced)
                if [ ! -f "$evidence_dir/linked-static-storage-budget.json" ]; then
                    echo "check-image-gates: $profile records an enforced static-storage budget but left no report" >&2
                    exit 1
                fi
                echo "static-storage budget: enforced, report $evidence_dir/linked-static-storage-budget.json"
                ;;
            not-configured|not-applicable)
                echo "check-image-gates: $profile static-storage budget is $status" >&2
                exit 69
                ;;
            *)
                echo "check-image-gates: $profile static-storage budget is $status" >&2
                exit 1
                ;;
        esac
        ;;
    *)
        echo "check-image-gates: unknown gate: $gate" >&2
        exit 64
        ;;
esac
