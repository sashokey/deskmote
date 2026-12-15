from __future__ import annotations

import json
import pathlib
import subprocess
import sys
import tempfile
import unittest
from typing import TypedDict


class Coverage(TypedDict):
    name: str
    coveredLines: int | float
    executableLines: int
    lineCoverage: float


class Report(TypedDict):
    coveredLines: int
    executableLines: int
    lineCoverage: float
    targets: list[Coverage]


class CoverageSummaryTests(unittest.TestCase):
    def invoke(self, report: object) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as directory:
            path = pathlib.Path(directory) / "coverage.json"
            path.write_text(json.dumps(report))
            script = pathlib.Path(__file__).with_name("coverage_summary.py")
            return subprocess.run([sys.executable, "-Werror", "-B", str(script), str(path)],
                                  capture_output=True, text=True)

    def report(self) -> Report:
        return {"coveredLines": 990, "executableLines": 1000, "lineCoverage": 0.99, "targets": [
            {"name": "DeskMoteTests.xctest", "coveredLines": 900, "executableLines": 900, "lineCoverage": 1.0},
            {"name": "DeskMote.app", "coveredLines": 90, "executableLines": 100, "lineCoverage": 0.9}]}

    def test_reports_only_application_lines_even_when_tests_raise_total(self) -> None:
        result = self.invoke(self.report())
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("90.00%", result.stdout)
        self.assertIn("90/100", result.stdout)
        self.assertIn("DeskMote.app", result.stdout)
        self.assertNotIn("99.00%", result.stdout)

    def test_target_order_does_not_change_the_selected_application(self) -> None:
        report = self.report()
        report["targets"].reverse()
        result = self.invoke(report)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("90.00%", result.stdout)

    def test_missing_or_duplicate_application_target_fails(self) -> None:
        cases: list[list[Coverage]] = [[], [self.report()["targets"][0]], [self.report()["targets"][1]] * 2]
        for targets in cases:
            with self.subTest(targets=targets):
                report = self.report()
                report["targets"] = targets
                result = self.invoke(report)
                self.assertNotEqual(result.returncode, 0)

    def test_invalid_or_empty_application_counts_fail(self) -> None:
        counts: list[tuple[int | float, int]] = [(2, 1), (-1, 100), (0, 0), (True, 100), (1.5, 100)]
        for covered, executable in counts:
            with self.subTest(covered=covered, executable=executable):
                report = self.report()
                report["targets"][1]["coveredLines"] = covered
                report["targets"][1]["executableLines"] = executable
                self.assertNotEqual(self.invoke(report).returncode, 0)


if __name__ == "__main__":
    unittest.main()
