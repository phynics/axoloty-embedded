#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Compare the contract suite's results with the recorded known failures.

Usage: check-zenoh-contract-results.py RESULTS.xml KNOWN-FAILURES.json EXIT-STATUS

Each test in expected-tests.txt must run once. Update that list when the locked
Core suite changes. The failing tests must be exactly the recorded ones, so a
fixed gap cannot stay on the list.
"""

from collections import Counter
import json
from pathlib import Path
import sys
import xml.etree.ElementTree as ElementTree

EXPECTED_TESTS = Path(__file__).resolve().parents[1] / "zenoh-contract/expected-tests.txt"


def main() -> int:
    results_path, known_path, status = sys.argv[1], sys.argv[2], int(sys.argv[3])
    try:
        cases = list(ElementTree.parse(results_path).getroot().iter("testcase"))
    except (OSError, ElementTree.ParseError) as error:
        print(f"no readable suite result (exit {status}): {error}", file=sys.stderr)
        return 1
    expected = set(EXPECTED_TESTS.read_text(encoding="utf-8").splitlines())
    counts = Counter(case.get("name", "") for case in cases)
    failed = {case.get("name", "") for case in cases if case.find("failure") is not None}
    with open(known_path, encoding="utf-8") as handle:
        known = {entry["test"]: entry for entry in json.load(handle)}

    problems = [f"missing test: {name}" for name in sorted(expected - counts.keys())]
    problems += [f"unexpected test: {name}" for name in sorted(counts.keys() - expected)]
    problems += [f"duplicate test: {name}" for name, count in counts.items() if count > 1]
    for case in cases:
        for tag in ("skipped", "error"):
            if case.find(tag) is not None:
                problems.append(f"{tag}: {case.get('name')}")
    problems += [f"new failure: {name}" for name in sorted(failed - known.keys())]
    problems += [f"listed as a known failure, but it did not fail: {name}" for name in sorted(known.keys() - failed)]
    expected_status = 1 if failed else 0
    if status != expected_status:
        problems.append(f"the test run exited with {status}, expected {expected_status} for {len(failed)} failures")

    print(f"{len(cases)} tests, {len(cases) - len(failed)} passed, {len(failed)} known failures"
          if not problems else f"{len(cases)} tests, {len(failed)} failed")
    for name in sorted(failed & known.keys()):
        print(f"  known failure: {name} ({known[name]['kind']}): {known[name]['reason']}")
    for problem in problems:
        print(f"  {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
