from __future__ import annotations

from validated_data import text
from check_swift_policy import project_objects
import os
from functools import cached_property
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
PROBE = """import warnings
warnings.warn("DeskMote warning probe", DeprecationWarning)
raise SystemExit(73)
"""


class PythonWarningTests(unittest.TestCase):
    @cached_property
    def root(self) -> Path:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        scripts = root / "Scripts"
        (scripts / "lib").mkdir(parents=True)
        for name in ("build.sh", "test.sh", "package_release.sh", "lib/version.sh"):
            shutil.copyfile(SCRIPTS / name, scripts / name)
        (root / "Version.xcconfig").write_text("APP_VERSION = 1.1.1\n")
        shutil.copyfile(SCRIPTS / "fixtures/xcode.sh", scripts / "lib/xcode.sh")
        shutil.copyfile(SCRIPTS / "fixtures/binary.sh", scripts / "lib/release_binary.sh")
        shutil.copyfile(SCRIPTS / "fixtures/discovery.py", scripts / "test_discovery.py")
        for name in ("check_static", "check_swift_policy", "check_release_inputs", "check_bundle", "check_finder_layout",
                     "check_availability_warnings", "check_localization"):
            (scripts / (name + ".py")).touch()
        return root

    @property
    def scripts(self) -> Path:
        return self.root / "Scripts"

    def assert_warning_stops(self, command: list[str]) -> None:
        env = {"PATH": f"{self.root / 'bin'}:{os.environ['PATH']}", "TMPDIR": str(self.root), "SRCROOT": str(self.root)}
        result = subprocess.run(command, cwd=self.root, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("DeprecationWarning: DeskMote warning probe", result.stderr)

    def test_build_and_test_checks_stop_on_warnings(self) -> None:
        for entry, checks in (
            ("build.sh", ("check_static", "check_swift_policy", "check_release_inputs", "check_finder_layout",
                          "check_availability_warnings", "check_bundle")),
            ("test.sh", ("check_static", "check_swift_policy", "check_localization", "check_availability_warnings")),
        ):
            for check in checks:
                with self.subTest(entry=entry, check=check):
                    path = self.scripts / (check + ".py")
                    path.write_text(PROBE)
                    try:
                        self.assert_warning_stops(["/bin/bash", "Scripts/" + entry])
                    finally:
                        path.write_text("")

    def test_discovered_test_warning_fails_the_test_script(self) -> None:
        (self.scripts / "test_probe.py").write_text("""import unittest
import warnings

class WarningProbe(unittest.TestCase):
    def test_warning(self) -> None:
        warnings.warn("DeskMote warning probe", DeprecationWarning)
""")
        self.assert_warning_stops(["/bin/bash", "Scripts/test.sh"])

    def test_missing_xcode_case_fails_even_when_the_driver_succeeds(self) -> None:
        for name in ("compare_test_results.py", "validated_data.py"):
            shutil.copyfile(SCRIPTS / name, self.scripts / name)
        (self.scripts / "check_swift_policy.py").write_text("""from pathlib import Path
import sys
if "--inventory" in sys.argv:
    Path(sys.argv[-1]).write_text('["Layout/testPanel", "Layout/testMenu"]')
""")
        (self.scripts / "lib/xcode.sh").write_text("""require_deskmote_platform() { :; }
select_deskmote_xcode() { :; }
xcodebuild() { :; }
xcrun() {
    if [[ "$1" == xcresulttool ]]; then
        cat result.json
    else
        printf '#!/bin/sh\\nexit 0\\n' > "${!#}"
        chmod +x "${!#}"
    fi
}
""")
        (self.root / "result.json").write_text("""{"testNodes":[{"name":"DeskMote","nodeType":"Test Plan","result":"Passed",
"children":[{"name":"DeskMoteTests","nodeType":"Unit test bundle","result":"Passed",
"children":[{"name":"Layout","nodeType":"Test Suite","result":"Passed",
"children":[{"name":"testMenu","nodeType":"Test Case","result":"Passed",
"nodeIdentifierURL":"test://com.apple.xcode/DeskMote/DeskMoteTests/Layout/testMenu"}]}]}]}]}""")
        result = subprocess.run(["/bin/bash", "Scripts/test.sh"], cwd=self.root, capture_output=True, text=True,
                                env={"PATH": os.environ["PATH"], "TMPDIR": str(self.root)})
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing", result.stderr)
        self.assertIn("testPanel", result.stderr)

    def test_python_skip_stops_before_xcode(self) -> None:
        (self.scripts / "test_skip.py").write_text("""import unittest

class SkipProbe(unittest.TestCase):
    @unittest.skip("Unavailable input")
    def test_missing(self) -> None:
        pass
""")
        result = subprocess.run(["/bin/bash", "Scripts/test.sh"], cwd=self.root, capture_output=True, text=True,
                                env={"PATH": os.environ["PATH"], "TMPDIR": str(self.root), "FIXTURE_PRINT_ARGUMENTS": "YES"})
        self.assertEqual(result.returncode, 1, result.stderr)
        self.assertIn("skipped=1", result.stderr)
        self.assertNotIn("-scheme", result.stdout)

    def test_archive_publisher_interpreter_stops_on_warnings(self) -> None:
        (self.scripts / "publish_archive.py").write_text(PROBE)
        shutil.copyfile(SCRIPTS / "fixtures/build.sh", self.scripts / "build.sh")
        (self.root / "DeskMote.app").mkdir()
        binary = self.root / "bin"
        binary.mkdir()
        shutil.copyfile(SCRIPTS / "fixtures/git.sh", binary / "git")
        (binary / "git").chmod(0o755)
        self.assert_warning_stops(["/bin/bash", "Scripts/package_release.sh"])

    def test_xcode_phases_stop_on_warnings(self) -> None:
        (self.scripts / "check_swift_policy.py").write_text(PROBE)
        objects = project_objects(SCRIPTS.parent)
        phases = [obj for obj in objects.values() if obj.get("name") == "Check Swift policy"]
        self.assertEqual(len(phases), 8)
        isolation = [obj for obj in objects.values() if obj.get("name") == "Check test isolation"]
        self.assertEqual(len(isolation), 1)
        for phase in phases + isolation:
            with self.subTest(phase=phase["shellScript"]):
                self.assert_warning_stops([text(phase["shellPath"]), "-c", text(phase["shellScript"])])

    def test_test_module_compiler_stops_on_warnings(self) -> None:
        (self.scripts / "compile_test_modules.py").write_text(PROBE)
        phases = [obj for obj in project_objects(SCRIPTS.parent).values() if obj.get("name") == "Compile test modules"]
        self.assertEqual(len(phases), 1)
        self.assert_warning_stops([text(phases[0]["shellPath"]), "-c", text(phases[0]["shellScript"])])

    def test_coverage_subprocess_stops_on_warnings(self) -> None:
        shutil.copyfile(SCRIPTS / "test_coverage_summary.py", self.scripts / "test_coverage_summary.py")
        (self.scripts / "coverage_summary.py").write_text(PROBE)
        self.assert_warning_stops([sys.executable, "-B", "-Werror", "-m", "unittest", "discover",
                                   "-s", "Scripts", "-p", "test_coverage_summary.py", "-k", "reports_only"])

    def test_localization_entry_point_stops_on_warnings(self) -> None:
        path = self.scripts / "check_localization.py"
        path.write_text(SCRIPTS.joinpath(path.name).read_text().splitlines()[0] + "\n" + PROBE)
        path.chmod(0o755)
        self.assert_warning_stops([str(path)])
