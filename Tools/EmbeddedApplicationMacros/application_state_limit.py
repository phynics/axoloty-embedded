# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Fail an image whose application State is over its applicationStateBytes.

The generated entry compares MemoryLayout<State>.stride with the limit, and the
compiler folds that comparison: an over-limit image is an entry that always
returns -102, with the application removed. The size of the state symbol cannot
decide this, because the stride rounds the size up to an alignment that the ELF
does not record. The macro therefore also emits the stride itself as a constant,
`__axoloty_state_stride`, and this check reads that constant from the linked ELF.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import re
import struct
import sys

from linked_storage_audit import AuditError, cstring, parse_elf
from static_storage_policy import PolicyError, read_object

SHT_SYMTAB = 2
SHT_NOBITS = 8
# Swift mangling: <length><identifier>...<type>vp names a stored variable. The
# suffix leaves out its initializer (_WZ), once token (_Wz), and accessor (vau).
STATE = re.compile(r"27__axoloty_application_state.*vp$")
STRIDE = re.compile(r"22__axoloty_state_stride.*vp$")


class StateLimitError(Exception):
    """The image is over its limit, or cannot show that it is within it."""


def find_symbol(data: bytes, elf: dict, pattern: re.Pattern, label: str) -> tuple[int, int, dict]:
    """Return (address, size, section) of the one defined symbol that matches."""
    endian = "<" if elf["endianness"] == "little" else ">"
    layout = endian + ("IIIBBH" if elf["class"] == 32 else "IBBHQQ")
    sections = elf["sections"]
    found = []
    for table in (section for section in sections if section["type"] == SHT_SYMTAB):
        strings = sections[table["link"]]
        names = data[strings["offset"]:strings["offset"] + strings["size"]]
        for position in range(table["offset"], table["offset"] + table["size"], table["entry_size"]):
            row = struct.unpack_from(layout, data, position)
            if elf["class"] == 32:
                name, address, size, _, _, index = row
            else:
                name, _, _, index, address, size = row
            if name and 0 < index < len(sections) and pattern.search(cstring(names, name)):
                found.append((address, size, sections[index]))
    if len(found) != 1:
        raise StateLimitError(
            f"expected exactly one {label} symbol in the linked image, found {len(found)}; "
            "the state limit cannot be checked, so the build fails")
    return found[0]


def recorded_stride(data: bytes, elf: dict) -> int:
    address, size, section = find_symbol(data, elf, STRIDE, "state stride (__axoloty_state_stride)")
    offset = address - section["address"]
    if size != 4 or section["type"] == SHT_NOBITS or not 0 <= offset <= section["size"] - 4:
        raise StateLimitError("__axoloty_state_stride is not a 4-byte constant in the linked image")
    endian = "<" if elf["endianness"] == "little" else ">"
    return struct.unpack_from(endian + "I", data, section["offset"] + offset)[0]


def check(data: bytes, limit: object, app: str) -> str:
    """Return a summary when the state is within the limit, or raise."""
    if not isinstance(limit, int) or isinstance(limit, bool) or not 0 < limit <= 0xFFFFFFFF:
        raise StateLimitError(f"{app}: capacities.applicationStateBytes must be a positive UInt32")
    elf = parse_elf(data)
    stride = recorded_stride(data, elf)
    if stride > limit:
        raise StateLimitError(
            f"the State of application '{app}' is {stride} B (stride), {stride - limit} B over its "
            f"applicationStateBytes limit of {limit} B in app.json. The device would refuse to start "
            "it with status -102. Make the state smaller, or raise the limit in app.json")
    _, size, _ = find_symbol(data, elf, STATE, "application state (__axoloty_application_state)")
    if stride < max(size, 1):
        raise StateLimitError(f"the recorded stride of {stride} B is smaller than the {size} B state symbol")
    return f"{stride} B (stride) of {limit} B, state symbol {size} B"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--elf", type=Path, required=True)
    parser.add_argument("--app-manifest", type=Path, required=True)
    args = parser.parse_args()
    try:
        manifest = read_object(args.app_manifest, "selected app manifest")
        capacities = manifest.get("capacities")
        limit = capacities.get("applicationStateBytes") if isinstance(capacities, dict) else None
        print(f"application state limit: {check(args.elf.read_bytes(), limit, str(manifest.get('name')))}")
        return 0
    except (AuditError, PolicyError, StateLimitError, OSError, struct.error) as error:
        print(f"error: application state limit: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
