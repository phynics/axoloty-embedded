#!/usr/bin/env bash
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

# Run shellcheck over every tracked .sh file. Any finding fails the check.
#
# .shellcheckrc makes shellcheck follow sourced files. A construct that is
# intended carries a `# shellcheck disable=SC....` directive at its line with
# the reason; there is no repository-wide exclusion.
#
# CI pins the shellcheck release in .github/workflows/ci.yml. Another release
# can report different findings.
#
# Exit status: 0 no finding, 1 a finding, 69 shellcheck is not on PATH.
set -euo pipefail
cd "$(dirname "$0")/.."

if ! command -v shellcheck >/dev/null 2>&1; then
    echo "check-scripts: shellcheck is not on PATH" >&2
    exit 69
fi

shellcheck --version | sed -n '2p'
status=0
git ls-files -z '*.sh' | xargs -0 shellcheck || status=1
count=$(git ls-files '*.sh' | wc -l)
if [ "$status" -ne 0 ]; then
    echo "check-scripts: shellcheck reported findings in the $count tracked .sh files" >&2
    exit 1
fi
echo "check-scripts: no finding in $count tracked .sh files"
