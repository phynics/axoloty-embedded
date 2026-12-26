#!/usr/bin/env python3
# Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.
"""Exercise both contract checks without building Swift or starting a router."""

from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
HARNESS = HERE.parent / "zenoh-contract"
COMPONENT = HERE.parents[1] / "Platforms/esp32c6-idf/components/zenoh_pico/CMakeLists.txt"


def run(script, *args):
    return subprocess.run([sys.executable, HERE / script, *args], capture_output=True, text=True)


class ContractResults(unittest.TestCase):
    def setUp(self):
        names = (HARNESS / "expected-tests.txt").read_text().splitlines()
        self.assertEqual(len(names), 23)
        self.suite = ET.Element("testsuite", tests=str(len(names)))
        self.cases = {name: ET.SubElement(self.suite, "testcase", name=name) for name in names}
        self.router = self.cases["connectedRouterCount()"]
        ET.SubElement(self.router, "failure")

    def check(self, status=1, problem=None, known=HARNESS / "known-failures.json"):
        with tempfile.TemporaryDirectory() as work:
            xml = Path(work) / "results.xml"
            ET.ElementTree(self.suite).write(xml)
            result = run("check-zenoh-contract-results.py", xml, known, str(status))
        self.assertEqual(result.returncode, int(problem is not None), result.stderr)
        if problem:
            self.assertIn(problem, result.stderr)

    def test_complete_with_known_failure(self):
        self.check()

    def test_clean_suite_requires_zero_exit(self):
        self.router.remove(self.router.find("failure"))
        with tempfile.TemporaryDirectory() as work:
            known = Path(work) / "known-failures.json"
            known.write_text("[]")
            self.check(0, known=known)
            self.check(1, "exited with 1", known=known)

    def test_wrong_exit_with_known_failure(self):
        for status in (0, 2, 134, 139):
            with self.subTest(status=status):
                self.check(status, f"exited with {status}")

    def test_missing_passing_case_despite_reported_count(self):
        self.suite.remove(self.cases["openStateClose()"])
        self.check(problem="missing test: openStateClose()")

    def test_duplicate_cannot_replace_a_passing_case(self):
        self.cases["openStateClose()"].set("name", "malformedArguments()")
        self.check(problem="duplicate test: malformedArguments()")

    def test_error_is_not_a_known_failure(self):
        self.router.find("failure").tag = "error"
        self.check(problem="error: connectedRouterCount()")

    def test_skipped_case(self):
        ET.SubElement(self.cases["openStateClose()"], "skipped")
        self.check(problem="skipped: openStateClose()")


class FirmwareOptions(unittest.TestCase):
    def setUp(self):
        work = tempfile.TemporaryDirectory()
        self.addCleanup(work.cleanup)
        self.source = Path(work.name) / "CMakeLists.txt"
        self.template = Path(work.name) / "config.h.in"
        self.template.write_text("#define Z_FEATURE_LINK_TCP @Z_FEATURE_LINK_TCP@\n"
                                 "#define Z_BATCH_UNICAST_SIZE @BATCH_UNICAST_SIZE@\n"
                                 "#cmakedefine Z_FEATURE_UNSTABLE_API\n")

    def test_component(self):
        lines = [line for line in COMPONENT.read_text().splitlines()
                 if any(line.strip().startswith(f"set({key} ") for key in
                        ("Z_FEATURE_LINK_TCP", "BATCH_UNICAST_SIZE", "Z_FEATURE_UNSTABLE_API"))]
        self.source.write_text("\n".join(lines))
        result = run("read-zenoh-contract-options.py", self.source, self.template)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Z_FEATURE_LINK_TCP=1", result.stdout.splitlines())
        self.assertIn("BATCH_UNICAST_SIZE=1024", result.stdout.splitlines())
        self.assertIn("Z_FEATURE_UNSTABLE_API=0", result.stdout.splitlines())

    def test_unknown_disabled_option(self):
        self.source.write_text("set(Z_FEATURE_TYPO 0)\n")
        result = run("read-zenoh-contract-options.py", self.source, self.template)
        self.assertEqual(result.returncode, 1)
        self.assertIn("unknown zenoh-pico option: Z_FEATURE_TYPO", result.stderr)

    def test_unreadable_option_among_valid_settings(self):
        source = "set(Z_FEATURE_LINK_TCP 1)\nset(BATCH_UNICAST_SIZE 1024)\n"
        for original, setting in (
            ("set(Z_FEATURE_LINK_TCP 1)", "set(Z_FEATURE_LINK_TCP ON)"),
            ("set(BATCH_UNICAST_SIZE 1024)", 'set(BATCH_UNICAST_SIZE "${size}")'),
            ("set(Z_FEATURE_LINK_TCP 1)", "  SET ( Z_FEATURE_LINK_TCP 1 CACHE BOOL flag )"),
            ("set(Z_FEATURE_LINK_TCP 1)", "set(\n Z_FEATURE_LINK_TCP 1)"),
        ):
            with self.subTest(setting=setting), tempfile.TemporaryDirectory() as work:
                path = Path(work) / "CMakeLists.txt"
                path.write_text(source.replace(original, setting))
                result = run("read-zenoh-contract-options.py", path, self.template)
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn("unsupported zenoh-pico option", result.stderr)
                self.assertIn(setting.strip(), result.stderr)


if __name__ == "__main__":
    unittest.main()
