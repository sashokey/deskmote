import json
import os
from pathlib import Path
import shlex
import shutil
import subprocess
import sys
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent
PROJECT = SCRIPTS.parent / "DeskMote.xcodeproj/project.pbxproj"
PROBE = """import warnings
warnings.warn("DeskMote warning probe", DeprecationWarning)
raise SystemExit(73)
"""


class PythonWarningTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)
        self.scripts = self.root / "Scripts"
        (self.scripts / "lib").mkdir(parents=True)
        for name in ("build.sh", "test.sh", "package_release.sh", "lib/version.sh"):
            shutil.copyfile(SCRIPTS / name, self.scripts / name)
        (self.root / "Version.xcconfig").write_text("APP_VERSION = 1.1.1\n")
        (self.scripts / "lib/xcode.sh").write_text("""
require_deskmote_platform() { :; }
select_deskmote_xcode() { :; }
git() {
    case "$1" in
        rev-parse) printf '%040d\\n' 1 ;;
        show) cat Version.xcconfig ;;
    esac
}
xcodebuild() { :; }
codesign() { :; }
""")
        (self.scripts / "lib/release_binary.sh").write_text("""
strip_release_binary() { :; }
verify_release_binary() { :; }
""")
        for name in ("check_swift_policy", "check_release_inputs", "check_bundle",
                     "check_availability_warnings", "check_localization"):
            (self.scripts / (name + ".py")).touch()

    def assert_warning_stops(self, command):
        env = {"PATH": os.environ["PATH"], "TMPDIR": str(self.root), "SRCROOT": str(self.root)}
        result = subprocess.run(command, cwd=self.root, env=env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn("DeprecationWarning: DeskMote warning probe", result.stderr)

    def test_build_and_test_checks_stop_on_warnings(self):
        for entry, checks in (
            ("build.sh", ("check_swift_policy", "check_release_inputs", "check_availability_warnings", "check_bundle")),
            ("test.sh", ("check_swift_policy", "check_localization", "check_availability_warnings")),
        ):
            for check in checks:
                with self.subTest(entry=entry, check=check):
                    path = self.scripts / (check + ".py")
                    path.write_text(PROBE)
                    try:
                        self.assert_warning_stops(["/bin/bash", "Scripts/" + entry, "base"])
                    finally:
                        path.write_text("")

    def test_discovered_test_warning_fails_the_test_script(self):
        (self.scripts / "test_probe.py").write_text("""import unittest
import warnings

class WarningProbe(unittest.TestCase):
    def test_warning(self):
        warnings.warn("DeskMote warning probe", DeprecationWarning)
""")
        self.assert_warning_stops(["/bin/bash", "Scripts/test.sh", "base"])

    def test_archive_publisher_interpreter_stops_on_warnings(self):
        lines = (self.scripts / "package_release.sh").read_text().splitlines()
        command = shlex.split(next(line for line in lines if line.startswith("python3 ") and " -c " in line))
        self.assert_warning_stops(command[:command.index("-c") + 1] + [PROBE])

    def test_xcode_phases_stop_on_warnings(self):
        (self.scripts / "check_swift_policy.py").write_text(PROBE)
        objects = json.loads(subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", PROJECT]))["objects"]
        phases = [obj for obj in objects.values() if obj.get("name") == "Check Swift policy"]
        self.assertEqual(len(phases), 2)
        for phase in phases:
            with self.subTest(phase=phase["shellScript"]):
                self.assert_warning_stops([phase["shellPath"], "-c", phase["shellScript"]])

    def test_coverage_subprocess_stops_on_warnings(self):
        shutil.copyfile(SCRIPTS / "test_coverage_summary.py", self.scripts / "test_coverage_summary.py")
        (self.scripts / "coverage_summary.py").write_text(PROBE)
        command = """import sys
sys.path.insert(0, "Scripts")
from test_coverage_summary import CoverageSummaryTests
result = CoverageSummaryTests().invoke({})
sys.stderr.write(result.stderr)
sys.exit(result.returncode)
"""
        self.assert_warning_stops([sys.executable, "-B", "-Werror", "-c", command])

    def test_localization_entry_point_stops_on_warnings(self):
        path = self.scripts / "check_localization.py"
        path.write_text(SCRIPTS.joinpath(path.name).read_text().splitlines()[0] + "\n" + PROBE)
        path.chmod(0o755)
        self.assert_warning_stops([str(path)])
