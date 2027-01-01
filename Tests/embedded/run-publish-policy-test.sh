#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
set -euo pipefail
cd "$(dirname "$0")/../.."
command -v swiftc >/dev/null 2>&1 || exit 69
work=$(mktemp -d "${TMPDIR:-/tmp}/axoloty-publish.XXXXXXXX")
trap 'rm -rf "$work"' EXIT

swiftc -swift-version 5 -import-objc-header Interop/axoloty_application_entry_v1.h \
    -I Interop -module-cache-path "$work/module-cache" \
    Sources/EmbeddedCapabilities/EmbeddedRequirements.swift \
    Sources/EmbeddedCapabilities/EmbeddedCapabilities.swift \
    Tests/embedded/publish-policy-test.swift -o "$work/publish-policy-test"
"$work/publish-policy-test"
