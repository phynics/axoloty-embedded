#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Compare the contract suite's results with the recorded known failures.

Usage: check-zenoh-contract-results.py RESULTS.xml KNOWN-FAILURES.json EXIT-STATUS

The failing tests must be exactly the recorded ones. A listed test that passes
is an error too, so a fixed gap cannot stay on the list.
"""

import json
import sys
import xml.etree.ElementTree as ElementTree


def main() -> int:
    results_path, known_path, status = sys.argv[1], sys.argv[2], int(sys.argv[3])
    try:
        cases = list(ElementTree.parse(results_path).getroot().iter("testcase"))
    except (OSError, ElementTree.ParseError) as error:
        print(f"no readable suite result (exit {status}): {error}", file=sys.stderr)
        return 1
    skipped = [case.get("name") for case in cases if case.find("skipped") is not None]
    failed = {case.get("name") for case in cases
              if case.find("failure") is not None or case.find("error") is not None}
    with open(known_path, encoding="utf-8") as handle:
        known = {entry["test"]: entry for entry in json.load(handle)}

    problems = [f"new failure: {name}" for name in sorted(failed - known.keys())]
    problems += [f"listed as a known failure, but it did not fail: {name}" for name in sorted(known.keys() - failed)]
    problems += [f"skipped: {name}" for name in skipped]
    if not cases:
        problems.append("the suite ran no test")
    if (status != 0) != bool(failed):
        problems.append(f"the test run exited with {status}, but {len(failed)} tests failed")

    print(f"{len(cases)} tests, {len(cases) - len(failed)} passed, {len(failed)} known failures"
          if not problems else f"{len(cases)} tests, {len(failed)} failed")
    for name in sorted(failed & known.keys()):
        print(f"  known failure: {name} ({known[name]['kind']}): {known[name]['reason']}")
    for problem in problems:
        print(f"  {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
