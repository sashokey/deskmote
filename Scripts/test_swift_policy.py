import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

import check_swift_policy as policy


ROOT = Path(__file__).resolve().parents[1]


class SwiftPolicyTests(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.root = Path(directory.name)

    def write(self, name, contents):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        return path

    def test_project_and_compiler_invocations_meet_policy(self):
        self.assertEqual(policy.check_project(ROOT), [])
        self.assertEqual(policy.check_scripts(ROOT), [])

    def test_all_sources_have_only_reviewed_exceptions(self):
        self.assertEqual(policy.check_sources(ROOT), [])

    def test_replacing_one_exception_with_another_in_the_same_file_fails(self):
        name = "Platform/Accessibility/AXWindowAccess.swift"
        source = self.write(name, "struct AXElementKey: Hashable, @unchecked Sendable {}")
        self.assertEqual(policy.check_sources(self.root), [])
        source.write_text("struct OtherKey: Hashable, @unchecked Sendable {}")
        errors = policy.check_sources(self.root)
        self.assertIn(name, str(errors))
        self.assertIn("OtherKey", str(errors))

    def test_qualified_declaration_location_and_multiplicity_matter(self):
        key = "struct AXElementKey: Hashable, @unchecked Sendable {}"
        self.write("Platform/Accessibility/AXWindowAccess.swift", key + "\n" + key)
        self.write("Tests/Unit/Other.swift", key)
        self.write("Platform/CoreGraphics/WindowSpaceReaders.swift", """
            enum OtherReader {
                nonisolated (unsafe) private static let library = dlopen("x", 0)
            }
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)
        self.assertIn("OtherReader", str(errors))
        self.assertIn("Tests/Unit/Other.swift", str(errors))

    def test_comments_strings_inactive_branches_and_multiline_exceptions(self):
        self.write("Tests/Other.swift", '''
            let sample = "@unchecked Sendable"
            /* nonisolated(unsafe) let fake = 0 */
            #if NEVER
            @preconcurrency import Foo
            #endif
            final class Surprise:
                @unchecked /* separator */
                Sendable {}
            nonisolated(unsafe)
            var counter = 0
        ''')
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)
        for text in ("preconcurrency", "Surprise", "counter"):
            self.assertIn(text, str(errors))

    def test_new_source_directory_is_covered_without_scanning_build_artifacts(self):
        self.write("NewModule/Helper.swift", "@preconcurrency import Foo")
        self.write("build/full/DerivedData/Generated.swift", "@preconcurrency import Bar")
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("NewModule/Helper.swift", str(errors))

    def test_port_cannot_reintroduce_unchecked_transfer(self):
        self.write("Modules/FnCommand/FnCommandTap.swift", "private struct QuartzTapPort: @unchecked Sendable {}")
        self.assertIn("QuartzTapPort", str(policy.check_sources(self.root)))

    def test_source_warning_control_cannot_downgrade_errors(self):
        self.write("App/Warning.swift", """
            @diagnose(DeprecatedDeclaration, as: ignored, reason: "test")
            func suppressed() {}
            @diagnose(DeprecatedDeclaration, as: warning)
            func downgraded() {}
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 2, errors)

    def test_rejects_weakened_target_settings_even_if_project_is_strict(self):
        project = "DeskMote.xcodeproj/project.pbxproj"
        original = (ROOT / project).read_text()
        for setting in (
            "SWIFT_VERSION = 5.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS = NO",
            "SWIFT_SUPPRESS_WARNINGS = YES", "SWIFT_STRICT_CONCURRENCY = minimal",
            'OTHER_SWIFT_FLAGS = "$(inherited) -Xfrontend -disable-availability-checking"',
            'OTHER_SWIFT_FLAGS = "-suppress-warnings"',
            '"SWIFT_VERSION[sdk=macosx*]" = 5.0',
        ):
            with self.subTest(setting=setting):
                before, after = original.rsplit("SWIFT_VERSION = 6.0;", 1)
                self.write(project, before + setting + ";" + after)
                errors = policy.check_project(self.root)
                self.assertIn("DeskMoteApps", str(errors))
                self.assertIn("Release", str(errors))

    def test_project_and_target_reject_warning_groups(self):
        project = "DeskMote.xcodeproj/project.pbxproj"
        original = (ROOT / project).read_text()
        key = "SWIFT_WARNINGS_AS_WARNINGS_GROUPS"
        for anchor, location, setting in (
            ("SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;", "Project Debug", f"{key} = DeprecatedDeclaration;"),
            ("PRODUCT_NAME = DeskMoteApps;", "DeskMoteApps Debug",
             f'"{key}[sdk=macosx*]" = (DeprecatedDeclaration, NoUsage,);'),
        ):
            with self.subTest(location=location):
                self.write(project, original.replace(anchor, f"{anchor} {setting}", 1))
                errors = policy.check_project(self.root)
                self.assertIn(location, str(errors))
                self.assertIn(key, str(errors))

    def test_warning_groups_in_xcconfig_and_command_overrides(self):
        key = "SWIFT_WARNINGS_AS_WARNINGS_GROUPS"
        project = "DeskMote.xcodeproj/project.pbxproj"
        self.write(project, (ROOT / project).read_text())
        for assignment in (f"{key} = DeprecatedDeclaration", f'{key}[arch=arm64] += "  DeprecatedDeclaration NoUsage"'):
            with self.subTest(assignment=assignment):
                self.write("Version.xcconfig", assignment)
                errors = policy.check_project(self.root)
                self.assertIn("Version.xcconfig", str(errors))
                self.assertIn(key, str(errors))
        for override in (f"{key}=DeprecatedDeclaration", f'{key}="  DeprecatedDeclaration NoUsage"',
                         f'"{key}=  DeprecatedDeclaration"'):
            with self.subTest(override=override):
                self.write("Scripts/test.sh", f"xcodebuild test {override}")
                self.assertIn(key, str(policy.check_scripts(self.root)))

    def test_empty_warning_groups_are_allowed(self):
        key = "SWIFT_WARNINGS_AS_WARNINGS_GROUPS"
        project = "DeskMote.xcodeproj/project.pbxproj"
        original = (ROOT / project).read_text()
        anchor = "SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;"
        self.write(project, original.replace(anchor, f'{anchor} {key} = "";', 1))
        self.write("Version.xcconfig", f"{key} =  \nAPP_VERSION = 1.0\n{key}[arch=arm64] = // empty\n")
        self.write("Scripts/build.sh", f'xcodebuild build {key}="" -configuration Release\nxcodebuild {key}= test')
        self.assertEqual(policy.check_project(self.root), [])
        self.assertEqual(policy.check_scripts(self.root), [])
        for empty in ("", "  ", [], ["", "  "]):
            with self.subTest(empty=empty):
                settings = {"TARGET_NAME": "Tool", "CONFIGURATION": "Debug", "SWIFT_VERSION": "6.0",
                            "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", key: empty}
                self.assertEqual(policy.check_effective_settings([settings], {"Tool"}, "Debug"), [])

    def test_resolved_settings_reject_overrides_and_missing_targets(self):
        valid = {"TARGET_NAME": "Tool", "CONFIGURATION": "Release", "SWIFT_VERSION": "6.0",
                 "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES"}
        check = policy.check_effective_settings
        self.assertEqual(check([valid], {"Tool"}, "Release"), [])
        self.assertIn("Other", str(check([valid], {"Tool", "Other"}, "Release")))
        for key, value in (
            ("SWIFT_VERSION", "5.0"), ("SWIFT_TREAT_WARNINGS_AS_ERRORS", "NO"),
            ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", "DeprecatedDeclaration"),
            ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", ["DeprecatedDeclaration", "NoUsage"]),
            ("SWIFT_SUPPRESS_WARNINGS", "YES"), ("OTHER_SWIFT_FLAGS", "-no-warnings-as-errors"),
            ("OTHER_SWIFT_FLAGS", "-swift-version 5"), ("OTHER_SWIFT_FLAGS", "-suppress-warnings"),
        ):
            with self.subTest(key=key, value=value):
                errors = check([{**valid, key: value}], {"Tool"}, "Release")
                self.assertIn("Tool", str(errors))
                self.assertIn("Release", str(errors))

    def test_native_app_and_test_build_phases_reject_overrides(self):
        graph = json.loads(subprocess.check_output([
            "/usr/bin/plutil", "-convert", "json", "-o", "-", ROOT / "DeskMote.xcodeproj/project.pbxproj"
        ]))
        objects = graph["objects"]
        for target in objects.values():
            if target.get("name") not in {"DeskMote", "DeskMoteTests"} or target["isa"] != "PBXNativeTarget":
                continue
            with self.subTest(target=target["name"]):
                phase = objects[target["buildPhases"][0]]
                self.assertEqual(phase["isa"], "PBXShellScriptBuildPhase")
                env = {"PATH": os.environ["PATH"], "SRCROOT": str(ROOT), "TARGET_NAME": target["name"],
                       "CONFIGURATION": "Debug", "SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES"}
                for key, value in (("SWIFT_VERSION", "5.0"), ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", "DeprecatedDeclaration")):
                    with self.subTest(key=key):
                        result = subprocess.run([phase["shellPath"], "-c", phase["shellScript"]],
                                                cwd=ROOT, capture_output=True, text=True, env={**env, key: value})
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(key, result.stderr)

    def test_xcconfig_cannot_override_policy(self):
        self.write("DeskMote.xcodeproj/project.pbxproj", (ROOT / "DeskMote.xcodeproj/project.pbxproj").read_text())
        self.write("Version.xcconfig", "SWIFT_SUPPRESS_WARNINGS = YES\n")
        self.assertIn("Version.xcconfig", str(policy.check_project(self.root)))

    def test_checks_every_compiler_command_including_array_and_continuations(self):
        good = "xcrun swiftc -swift-version 6 -warnings-as-errors"
        for bad in (
            "swiftc -swift-version 6", "swiftc -warnings-as-errors",
            "swiftc -swift-version 5 -warnings-as-errors",
            good + " -swift-version 5", good + " -suppress-warnings",
            good + " -no-warnings-as-errors", good + " -Wwarning DeprecatedDeclaration",
            good + " -Xfrontend -disable-availability-checking",
            good + " -strict-concurrency=complete",
        ):
            with self.subTest(bad=bad):
                self.write("Scripts/other.sh", good + " One.swift\nother=(" + bad.replace(" ", " \\\n  ") + ")\n")
                self.assertIn("other.sh", str(policy.check_scripts(self.root)))

    def test_checks_xcodebuild_overrides_and_flags_added_after_an_array(self):
        for command in (
            "xcodebuild test SWIFT_VERSION=5.0",
            "xcodebuild build SWIFT_TREAT_WARNINGS_AS_ERRORS=NO",
            'xcodebuild build OTHER_SWIFT_FLAGS="-suppress-warnings"',
            '"${swift[@]}" -no-warnings-as-errors Example.swift',
        ):
            with self.subTest(command=command):
                self.write("Scripts/test.sh", command)
                self.assertTrue(policy.check_scripts(self.root))


class SwiftPolicyIntegrationTests(unittest.TestCase):
    def test_build_and_test_stop_before_xcode_on_policy_failure(self):
        for entry in ("build.sh", "test.sh"):
            with self.subTest(entry=entry), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                scripts = root / "Scripts"
                (scripts / "lib").mkdir(parents=True)
                shutil.copyfile(ROOT / "Scripts" / entry, scripts / entry)
                (scripts / "lib/version.sh").write_text("deskmote_version() { echo 1.1.1; }\n")
                (scripts / "lib/release_binary.sh").touch()
                (scripts / "lib/xcode.sh").write_text("""
require_deskmote_platform() { :; }
select_deskmote_xcode() { :; }
git() { return 49; }
xcodebuild() { return 48; }
""")
                (scripts / "check_swift_policy.py").write_text("raise SystemExit(47)\n")
                result = subprocess.run(["/bin/bash", str(scripts / entry), "full"], cwd=root,
                                        env={"PATH": os.environ["PATH"], "TMPDIR": directory},
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 47, result.stderr)
