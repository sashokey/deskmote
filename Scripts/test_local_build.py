from __future__ import annotations

import json
import os
import plistlib
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path
from xml.etree import ElementTree

from validated_data import dictionaries, json_value, mapping, sequence, text


ROOT = Path(__file__).resolve().parents[1]
FIXTURES = ROOT / "Scripts/fixtures"


def write_version_config(root: Path, version: str) -> None:
    config = root / "Version.xcconfig"
    config.write_text(f"APP_VERSION = {version}\n")


class LocalBuildTests(unittest.TestCase):
    def test_misplaced_xpc_stops_before_signing(self) -> None:
        for owner in ("extension", "host"):
            with self.subTest(owner=owner), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                scripts = shutil.copytree(ROOT / "Scripts", root / "Scripts")
                write_version_config(root, "1.42.2")
                for check in ("static", "swift_policy", "release_inputs", "availability_warnings", "bundle"):
                    (scripts / ("check_" + check + ".py")).write_text("")
                shutil.copyfile(FIXTURES / "xcode.sh", scripts / "lib/xcode.sh")
                shutil.copyfile(FIXTURES / "binary.sh", scripts / "lib/release_binary.sh")
                calls = root / "signatures"
                env = {"PATH": os.environ["PATH"], "FIXTURE_SIGN_LOG": str(calls), "FIXTURE_XPC_LOCATION": owner}
                result = subprocess.run(["/bin/bash", "Scripts/build.sh"], cwd=root, env=env, capture_output=True, text=True)
                if owner == "extension":
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertEqual(len(calls.read_text().splitlines()), 3)
                else:
                    self.assertFalse(calls.exists(), "Signing began with XPC embedded in the host")
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn("Misplaced XPC service: Contents/XPCServices/DeskMoteFinderService.xpc", result.stderr)

    def test_all_commands_reject_selectors(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            lib = scripts / "lib"
            lib.mkdir(parents=True)
            for name in ("version.sh", "xcode.sh", "release_binary.sh"):
                (lib / name).write_text('touch setup-started\nexit 91\n')
            for command in ("test.sh", "build.sh", "package_release.sh"):
                shutil.copyfile(ROOT / "Scripts" / command, scripts / command)
                for args in (["base"], ["full"], ["no-finder"], ["Debug"], ["Release"], ["full", "Release"]):
                    with self.subTest(command=command, args=args):
                        result = subprocess.run(["/bin/bash", str(scripts / command), *args],
                                                cwd=root, capture_output=True, text=True)
                        self.assertEqual(result.returncode, 2, result.stderr)
                        self.assertIn("Usage:", result.stderr)
                        self.assertFalse((root / "setup-started").exists())

    def test_finder_is_the_only_extension_in_the_app(self) -> None:
        graph = subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-",
                                         str(ROOT / "DeskMote.xcodeproj/project.pbxproj")])
        objects = dictionaries(mapping(json_value(graph))["objects"])
        products = [text(objects[text(objects[text(key)]["fileRef"])]["path"])
                    for phase in objects.values() if phase["isa"] == "PBXCopyFilesBuildPhase"
                    and phase["dstSubfolderSpec"] == "13" for key in sequence(phase["files"])]
        self.assertEqual(products, list[str](["DeskMoteFinder.appex"]))

    def test_widget_has_no_target_or_implicit_embed(self) -> None:
        project = ROOT / "DeskMote.xcodeproj/project.pbxproj"
        graph = subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", str(project)])
        objects = dictionaries(mapping(json_value(graph))["objects"])
        targets = {text(obj["name"]) for obj in objects.values() if obj.get("isa") == "PBXNativeTarget"}
        self.assertTrue({"DeskMoteFinder", "DeskMoteFinderService", "DeskMoteApps"} <= targets)
        for value in (b"DeskMoteWidgets", b"WidgetRecovery.swift", b"DESKMOTE_WIDGET", b"VARIANT_TARGETS_no_widget"):
            self.assertNotIn(value, graph)

    def test_scheme_runs_only_hostless_unit_tests_without_the_app_launch_environment(self) -> None:
        project = ROOT / "DeskMote.xcodeproj"
        scheme = ElementTree.parse(project / "xcshareddata/xcschemes/DeskMote.xcscheme")
        action = scheme.find("TestAction")
        if action is None:
            self.fail("Missing TestAction")
        self.assertEqual(action.get("shouldUseLaunchSchemeArgsEnv"), "NO")
        graph = subprocess.check_output([
            "/usr/bin/plutil", "-convert", "json", "-o", "-", str(project / "project.pbxproj"),
        ])
        objects = dictionaries(mapping(json_value(graph))["objects"])
        testables = action.findall("./Testables/TestableReference/BuildableReference")
        self.assertTrue(testables)
        for reference in testables:
            target = objects[reference.attrib["BlueprintIdentifier"]]
            self.assertEqual(target["productType"], "com.apple.product-type.bundle.unit-test")
            configurations = sequence(objects[text(target["buildConfigurationList"])]["buildConfigurations"])
            for configuration in configurations:
                settings = mapping(objects[text(configuration)]["buildSettings"])
                self.assertFalse(settings.get("TEST_HOST"))
                self.assertFalse(settings.get("BUNDLE_LOADER"))

    def test_no_widget_alias_is_rejected_before_build_setup(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            scripts = Path(directory) / "Scripts"
            (scripts / "lib").mkdir(parents=True)
            for name in ("xcode.sh", "release_binary.sh"):
                (scripts / "lib" / name).write_text("require_deskmote_platform() { return 42; }\n")
            shutil.copyfile(Path(__file__).with_name("build.sh"), scripts / "build.sh")
            result = subprocess.run(["/bin/bash", str(scripts / "build.sh"), "no-widget"],
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 2, result.stderr)

    def test_release_diagnostic_scan_rejects_dev_fill_check(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            binary = Path(directory) / "DeskMote"
            binary.write_bytes(b"ordinary app text\x00")
            command = ["/bin/bash", str(FIXTURES / "diagnostics.sh"), str(binary)]
            clean = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
            self.assertEqual(clean.returncode, 0, clean.stderr)
            for marker in (b"--deskmote-dev-fill-check", b"DevFillCheck"):
                with self.subTest(marker=marker):
                    binary.write_bytes(b"ordinary app text\x00" + marker + b"\x00")
                    result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0, result.stderr)
                    self.assertIn("test entry", result.stderr)

    def test_apps_strings_table_matches_catalog(self) -> None:
        import check_bundle

        check_apps_table = check_bundle.check_apps_table
        with tempfile.TemporaryDirectory() as directory:
            app = Path(directory) / "DeskMote.app"
            resources = app / "Contents/Resources"
            expected = {
                language: {"Pinned": value}
                for language, value in (("en", "Pinned"), ("ru", "Закреплённые"), ("de", "Angeheftet"))
            }
            catalog = Path(directory) / "Apps.xcstrings"
            contents = {"strings": {"Pinned": {"localizations": {
                language: {"stringUnit": {"value": entries["Pinned"]}}
                for language, entries in expected.items()
            }}}}
            catalog.write_text(json.dumps(contents))
            with self.assertRaisesRegex(SystemExit, "Missing Apps"):
                check_apps_table(app, catalog)
            for language, entries in expected.items():
                table = resources / f"{language}.lproj/Apps.strings"
                table.parent.mkdir(parents=True)
                table.write_bytes(plistlib.dumps(entries))
            check_apps_table(app, catalog)
            english = resources / "en.lproj/Apps.strings"
            english.write_bytes(plistlib.dumps(dict[str, str]()))
            with self.subTest(defect="missing key"), self.assertRaisesRegex(SystemExit, "Unexpected Apps translation for en: Pinned"):
                check_apps_table(app, catalog)
            english.write_bytes(plistlib.dumps(expected["en"]))
            wrong = {"Pinned": "Pinned"}
            (resources / "ru.lproj/Apps.strings").write_bytes(plistlib.dumps(wrong))
            with self.assertRaisesRegex(SystemExit, "Unexpected Apps translation"):
                check_apps_table(app, catalog)

    def test_failed_archive_verification_leaves_the_release_name_available(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            (scripts / "lib").mkdir(parents=True)
            write_version_config(root, "1.29.1")
            (root / "DeskMote.app").mkdir()
            test_bin = root / "bin"
            test_bin.mkdir()
            git = test_bin / "git"
            shutil.copyfile(FIXTURES / "git.sh", git)
            git.chmod(0o755)
            shutil.copyfile(FIXTURES / "build.sh", scripts / "build.sh")
            (scripts / "check_bundle.py").write_text("raise SystemExit(31)\n")
            shutil.copyfile(Path(__file__).with_name("package_release.sh"), scripts / "package_release.sh")
            shutil.copyfile(Path(__file__).with_name("publish_archive.py"), scripts / "publish_archive.py")
            shutil.copyfile(Path(__file__).with_name("lib") / "version.sh", scripts / "lib/version.sh")
            environment = {"PATH": f"{test_bin}:{os.environ['PATH']}", "TMPDIR": directory}

            def package() -> subprocess.CompletedProcess[str]:
                return subprocess.run(["/bin/bash", "Scripts/package_release.sh"], cwd=root,
                                      env=environment, capture_output=True, text=True)

            archive = root / "dist/DeskMote-1.29.1.zip"
            failed = package()
            self.assertEqual(failed.returncode, 31, failed.stderr)
            self.assertFalse(archive.exists())
            (scripts / "check_bundle.py").write_text(
                'import warnings\nwarnings.warn("archive warning probe", DeprecationWarning)\n')
            warned = package()
            self.assertEqual(warned.returncode, 1, warned.stderr)
            self.assertIn("DeprecationWarning: archive warning probe", warned.stderr)
            self.assertFalse(archive.exists())
            (scripts / "check_bundle.py").write_text("")
            executable = root / "DeskMote.app/Contents/MacOS/DeskMote"
            executable.parent.mkdir(parents=True)
            shutil.copyfile(FIXTURES / "installation.sh", executable)
            executable.chmod(0o755)
            for option, value in (("FIXTURE_MODULES", "0"), ("FIXTURE_COMMIT", "2"), ("FIXTURE_EXIT", "1"),
                                  ("FIXTURE_WARNING", "1")):
                with self.subTest(option=option):
                    environment[option] = value
                    failed_startup = package()
                    del environment[option]
                    self.assertNotEqual(failed_startup.returncode, 0)
                    self.assertIn("installation", failed_startup.stderr)
                    self.assertFalse(archive.exists())
            calls = root / "build-calls"
            environment["FIXTURE_BUILD_CALLS"] = str(calls)
            retried = package()
            self.assertEqual(retried.returncode, 0, retried.stderr)
            self.assertTrue(archive.is_file())
            self.assertTrue(calls.exists())
            self.assertEqual(calls.read_text().splitlines(), list[str](["0"]))

    def test_local_build_reads_version_from_xcode_configuration(self) -> None:
        scripts = Path(__file__).resolve().parent
        revision = "1" * 40
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            (root / "Scripts/lib").mkdir(parents=True)
            shutil.copyfile(scripts / "build.sh", root / "Scripts/build.sh")
            shutil.copyfile(scripts / "lib/version.sh", root / "Scripts/lib/version.sh")
            (root / "Scripts/check_static.py").touch()
            (root / "Scripts/check_swift_policy.py").touch()
            (root / "Scripts/lib/release_binary.sh").touch()
            shutil.copyfile(FIXTURES / "xcode.sh", root / "Scripts/lib/xcode.sh")
            command = ["/bin/bash", "Scripts/build.sh"]
            environment = {"PATH": os.environ["PATH"], "DESKMOTE_VERSION": "42", "FIXTURE_REVISION": revision}
            write_version_config(root, "1.42.2")
            result = subprocess.run(command, cwd=root, env=environment, capture_output=True, text=True)
            self.assertEqual(result.returncode, 42, result.stderr)
            options = result.stderr.splitlines()
            self.assertIn(f"DESKMOTE_SOURCE_REVISION={revision}", options)
            self.assertEqual(options[options.index("-configuration") + 1], "Release")
            self.assertFalse(any(value.startswith("DESKMOTE_VARIANT=") for value in options))
            self.assertNotIn("MARKETING_VERSION=", result.stderr)
            self.assertNotIn("CURRENT_PROJECT_VERSION=", result.stderr)
            for status in (" M Core/Window.swift", "M  Scripts/test.sh", "?? Extra.swift"):
                with self.subTest(status=status):
                    result = subprocess.run(command, cwd=root, env={**environment, "FIXTURE_STATUS": status},
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 2, result.stderr)
                    self.assertIn("clean", result.stderr)
                    self.assertNotIn("DESKMOTE_SOURCE_REVISION=", result.stderr)
            for failure in ("status", "archive", "changed-head"):
                with self.subTest(failure=failure):
                    result = subprocess.run(command, cwd=root, env={**environment, "FIXTURE_GIT_FAILURE": failure},
                                            capture_output=True, text=True)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertNotIn("DESKMOTE_SOURCE_REVISION=", result.stderr)
            result = subprocess.run(command, cwd=root, env={**environment, "FIXTURE_PINNED_TREE": "YES",
                                                            "FIXTURE_ORIGINAL_ROOT": str(root.resolve())},
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 42, result.stderr)
            self.assertIn(f"archived {revision}", result.stderr)
            write_version_config(root, "1.42.3")
            result = subprocess.run(command, cwd=root, env=environment, capture_output=True, text=True)
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("must match the source commit", result.stderr)
            for invalid_version in ("v42", "42.0.0", "1.42.0"):
                with self.subTest(version=invalid_version):
                    write_version_config(root, invalid_version)
                    result = subprocess.run(command, cwd=root, env=environment,
                                            capture_output=True, text=True)
                    self.assertEqual(result.returncode, 2, result.stderr)
