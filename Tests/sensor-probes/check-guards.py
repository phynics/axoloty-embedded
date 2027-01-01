# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Every probe hook in the firmware compiles only with AXOLOTY_SENSOR_PROBES.

The four default images must not change when the probes change. A hook outside
a guard would reach them, so this check reads the conditional structure of each
firmware source that names a probe.
"""
import pathlib
import re
import subprocess
import sys

root = pathlib.Path(sys.argv[1])
axes = ("Applications", "Platforms", "Transports", "Interop", "Sources")
guard = re.compile(r'^\s*#\s*(?:if AXOLOTY_SENSOR_PROBES|ifdef AXOLOTY_SENSOR_PROBES|'
                   r'if __has_include\("sensor_probes\.h"\))\s*$')
inverse = re.compile(r"^\s*#\s*if !AXOLOTY_SENSOR_PROBES\s*$")
opening = re.compile(r"^\s*#\s*if")
closing = re.compile(r"^\s*#\s*endif")
alternative = re.compile(r"^\s*#\s*(?:else|elif|elseif)")
probe = re.compile(r"sensor_probe|axoloty_probe_spin")
files = subprocess.run(["git", "-C", str(root), "ls-files", "-z", "--", *axes],
                       check=True, capture_output=True).stdout.decode().split("\0")
failures, hooks = [], 0
for name in filter(None, files):
    if not name.endswith((".swift", ".c", ".h")):
        continue
    path = root / name
    if not path.is_file():
        continue
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    if not any(probe.search(line) for line in lines):
        continue
    # One entry per open conditional: whether its current branch is probe-only.
    stack = []
    for number, line in enumerate(lines, 1):
        if opening.match(line):
            stack.append(bool(guard.match(line)))
        elif alternative.match(line):
            if not stack:
                failures.append(f"{name}:{number}: unmatched alternative")
                break
            # The alternative of a probe branch is the release code, and the
            # alternative of `#if !AXOLOTY_SENSOR_PROBES` is not used.
            stack[-1] = False
        elif closing.match(line):
            if not stack:
                failures.append(f"{name}:{number}: unmatched #endif")
                break
            stack.pop()
        elif probe.search(line) and not line.lstrip().startswith("//"):
            hooks += 1
            if not any(stack):
                failures.append(f"{name}:{number}: probe reference outside AXOLOTY_SENSOR_PROBES: {line.strip()}")
        if inverse.match(line) and any(stack[:-1]):
            failures.append(f"{name}:{number}: inverse guard inside a probe branch")
if failures:
    print("\n".join(failures), file=sys.stderr)
    sys.exit(1)
if not hooks:
    sys.exit("no probe hook found: the guard check reads the wrong sources")
print(f"sensor probe guards: {hooks} guarded references, none outside AXOLOTY_SENSOR_PROBES")
