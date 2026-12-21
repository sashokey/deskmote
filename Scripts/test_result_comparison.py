from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from compare_test_results import compare, executions


PREFIX = "test://com.apple.xcode/DeskMote/DeskMoteTests/"


def case(name: str, outcome: str = "Passed") -> dict[str, object]:
    return {"nodeType": "Test Case", "name": name, "nodeIdentifierURL": PREFIX + "Layout/" + name, "result": outcome}


def report(*tests: dict[str, object]) -> dict[str, object]:
    suite = {"nodeType": "Test Suite", "name": "Layout", "result": "Passed", "children": list(tests)}
    bundle = {"nodeType": "Unit test bundle", "name": "DeskMoteTests", "result": "Passed", "children": [suite]}
    return {"testNodes": [{"nodeType": "Test Plan", "name": "DeskMote", "result": "Passed", "children": [bundle]}]}


class ResultComparisonTests(unittest.TestCase):
    def test_routine_run_requires_every_declared_case(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            inventory = Path(directory) / "expected.json"
            actual = Path(directory) / "result.json"
            inventory.write_text(json.dumps(list[str](["Layout/testMenu", "Layout/testPanel"])))

            def validate(data: object) -> subprocess.CompletedProcess[str]:
                actual.write_text(json.dumps(data))
                return subprocess.run([sys.executable, "-Werror", "-B", str(Path(__file__).with_name("compare_test_results.py")),
                                       "--inventory", str(inventory), str(actual)], capture_output=True, text=True)

            menu = case("testMenu")
            panel = case("testPanel")
            with self.subTest(control=True):
                self.assertEqual(validate(report(menu, panel)).returncode, 0)
            for result, reason in ((report(menu), "missing"), (report(menu, menu), "duplicate"),
                                   (report(menu, case("testPanel", "Skipped")), "Skipped"), (report(), "empty")):
                with self.subTest(reason=reason):
                    failure = validate(result)
                    self.assertNotEqual(failure.returncode, 0)
                    self.assertIn(reason, failure.stderr)

    def test_equal_totals_can_hide_a_lost_case(self) -> None:
        first, second = case("testPanel"), case("testMenu")
        expected = executions(report(first, second))
        self.assertEqual(compare(expected, executions(report(second, first))), list[str]())
        substituted = executions(report(first, case("testPopup")))
        repeated = executions(report(first, first))
        self.assertIn("missing", "\n".join(compare(expected, substituted)))
        self.assertIn("unexpected", "\n".join(compare(expected, substituted)))
        self.assertIn("duplicate", "\n".join(compare(expected, repeated)))
        self.assertIn("duplicate", "\n".join(compare(repeated, repeated)))

    def test_preserves_parameter_identity(self) -> None:
        def parameterized(argument: str) -> dict[str, object]:
            method = case("render(_:)")
            method["children"] = [{"nodeType": "Arguments", "name": argument, "result": "Passed",
                                   "nodeIdentifierURL": PREFIX + "Layout/render(_:)?args=" + argument}]
            return method

        actual = executions(report(parameterized("left")))
        self.assertEqual(len(actual), 1)
        self.assertIn("args=left", actual[0][0])
        self.assertTrue(compare(actual, executions(report(parameterized("right")))))

    def test_rejects_nonpassing_or_empty_results(self) -> None:
        expected = executions(report(case("testMenu")))
        for status in ("Skipped", "Failed", "Expected Failure", "Unknown"):
            with self.subTest(status=status):
                self.assertTrue(compare(expected, executions(report(case("testMenu", status)))))
        invalid: list[object] = [{}, {"testNodes": []}, report(), report({"nodeType": "Test Case", "result": "Passed"})]
        for data in invalid:
            with self.subTest(data=data), self.assertRaises(ValueError):
                executions(data)
        self.assertTrue(compare([], []))
