#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Emit the firmware's numeric zenoh-pico settings for the host CMake build."""

from pathlib import Path
import re
import sys


def main(path: Path, template: Path) -> None:
    config = template.read_text(encoding="utf-8")
    names = set(re.findall(r"^#define\s+\w+\s+@(\w+)@", config, re.MULTILINE))
    names.update(re.findall(r"^#cmakedefine\s+(\w+)", config, re.MULTILINE))
    # Identify declarations independently of the supported value syntax. Even
    # a split or quoted first argument must not disappear from the comparison.
    source = re.sub(r"#.*", "", path.read_text(encoding="utf-8"))
    declaration = re.compile(
        r'^[ \t]*(?:set|unset|option)[ \t]*\(\s*(?:"|\[=*\[)?(?:Z_|BATCH_|FRAG_MAX_SIZE).*',
        re.IGNORECASE | re.MULTILINE,
    )
    options = {}
    for match in declaration.finditer(source):
        line = match.group().strip()
        setting = re.fullmatch(r"set[ \t]*\([ \t]*((?:Z_|BATCH_)[A-Z0-9_]+)[ \t]+([0-9]+)[ \t]*\)", line)
        number = source.count("\n", 0, match.start()) + 1
        location = f"{path}:{number}"
        if not setting:
            sys.exit(f"{location}: unsupported zenoh-pico option: {line}")
        name, value = setting.groups()
        if name not in names:
            sys.exit(f"{location}: unknown zenoh-pico option: {name}")
        if name in options:
            sys.exit(f"{location}: duplicate zenoh-pico option: {name}")
        options[name] = value

    for name, value in options.items():
        print(f"{name}={value}")


if __name__ == "__main__":
    main(Path(sys.argv[1]), Path(sys.argv[2]))
