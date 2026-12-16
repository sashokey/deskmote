from __future__ import annotations

from validated_data import sequence, text
import os
from functools import cached_property
from pathlib import Path
import shutil
import shlex
import subprocess
import tempfile
import unittest
import unittest.mock

import check_swift_policy as policy


ROOT = Path(__file__).resolve().parents[1]


class SwiftPolicyTests(unittest.TestCase):
    @cached_property
    def root(self) -> Path:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        return root

    def write(self, name: str, contents: str) -> Path:
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(contents)
        return path

    def test_rejects_erasure_but_accepts_existentials(self) -> None:
        source = self.write("NewModule/API.swift", 'func use(_ value: any Error) {}\nlet name = "Any"')
        self.assertFalse(policy.check_sources(self.root))
        source.write_text("""
            func use(_ value: Any) {}
            typealias Values = [Swift.Any]
            #if NEVER
            let erased = 1 as Any
            #endif
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)

    def test_rejects_unreviewed_storage_and_blanket_unsafe(self) -> None:
        self.write("NewModule/Example.swift", """
            @unsafe func hidden() {}
            @safe struct Storage { let pointer: UnsafeRawPointer }
        """)
        path = "Platform/CoreGraphics/WindowSpaceReaders.swift"
        self.write(path, (ROOT / path).read_text() + """
            enum SpaceNativeReader {
                nonisolated(unsafe) private static let library = dlopen("x", 0)
            }
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)

    def test_rejects_inferred_any_from_untyped_framework_result(self) -> None:
        source = self.write("Bridge.swift", "import Foundation\nlet value = UserDefaults.standard.object(forKey: \"test\")")
        self.assertIn("Any", str(policy.check_inferred_types(["-module-name", "Probe", str(source)])))
        source.write_text("import Foundation\nlet value = UserDefaults.standard.object(forKey: \"test\") as? String")
        self.assertFalse(policy.check_inferred_types(["-module-name", "Probe", str(source)]))

    def test_compiler_log_rejects_missing_or_overridden_checks(self) -> None:
        source = self.write("NewModule/Check.swift", "let value = 42")
        files = self.write("Inputs.SwiftFileList", str(source) + "\n")
        invocation = f"builtin-SwiftDriver -- /usr/bin/swiftc -module-name Check @{files} -swift-version 6"
        good = invocation + " -strict-memory-safety -warnings-as-errors"
        for command in ("", invocation, good + " -strict-concurrency=targeted", good + " -suppress-warnings"):
            with self.subTest(command=command):
                log = self.write("build.log", command)
                self.assertTrue(policy.check_build_log(log, {"Check"}))
        self.assertFalse(policy.check_build_log(self.write("build.log", good), {"Check"}))
        self.assertTrue(policy.check_build_log(self.write("build.log", good), {"Check", "Other"}))

    def test_missing_apps_suite_blocks_a_full_or_no_finder_build(self) -> None:
        files = [str(path) for path in (ROOT / "Tests").rglob("*.swift") if path.name != "AppsMenuViewTests.swift"]
        for variant in ("full", "no-finder"):
            errors = policy.check_membership("DeskMoteTests", files, variant)
            self.assertIn("AppsMenuViewTests.swift", str(errors))

    def test_direct_swift_scripts(self) -> None:
        for name in ("tool", "tool.bash", "tool.sh"):
            self.write(name, "#!/bin/bash\nswift Helper.swift\n")
        errors = policy.check_scripts(self.root)
        self.assertEqual(len(errors), 3, errors)

    def test_inferred_closure_parameters(self) -> None:
        source = self.write("Helper.swift", "import Foundation\nlet value = UserDefaults.standard.object(forKey: \"x\").map { item in String(describing: item) }")
        diagnostics = policy.check_inferred_types(["-module-name", "Probe", str(source)])
        self.assertIn("Any", str(diagnostics))

    def test_closure_parameter_cannot_inherit_api_exception(self) -> None:
        source = self.write("Modules/Apps/AppsPopup.swift", "import Foundation\nlet localMonitor = UserDefaults.standard.object(forKey: \"x\")")
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            self.assertIn("Any", str(policy.check_inferred_types(["-module-name", "Probe", str(source)])))

    def test_overload_cannot_inherit_sdk_signature_exception(self) -> None:
        self.write("App/DesktopViews/TaskbarButtonView.swift",
                   "class TaskbarButtonView { func defaultAnimation(_ argument: Any) {} }")
        self.assertIn("Any", str(policy.check_sources(self.root)))

    def test_force_operations_are_checked_in_all_source_roles(self) -> None:
        for directory in ("App", "Tests/Unit", "Scripts", "Tests/FinderFileCreator"):
            self.write(f"{directory}/Probe.swift", """
                let banner = "value! try! as!"
                let enabled = !false && 1 != 2
                let recovered = try? read() as? String
                #if NEVER
                let value = array.first!
                var name: String!
                let converted = object as! String
                let result = try! read()
                struct Item { init!() {} }
                #endif
            """)
        errors = policy.check_sources(self.root)
        for directory in ("App", "Tests/Unit", "Scripts", "Tests/FinderFileCreator"):
            with self.subTest(directory=directory):
                matches = [error for error in errors if error.startswith(directory + "/Probe.swift:")]
                self.assertEqual(len(matches), 5, matches)

    def test_unsafe_expressions_are_reviewed_by_scope_and_operation(self) -> None:
        path = "Platform/CoreGraphics/ScreenIdentity.swift"
        original = (ROOT / path).read_text()
        self.write(path, original.replace("CGDisplayCreateUUIDFromDisplayID", "other", 1))
        self.write("NewModule/Probe.swift", "func read() { _ = unsafe address.pointee }")
        errors = policy.check_sources(self.root)
        self.assertIn(path, str(errors))
        self.assertIn("NewModule/Probe.swift", str(errors))

    def test_reviewed_types_cannot_gain_unchecked_storage(self) -> None:
        for path, anchor in (
            ("Platform/Accessibility/AXWindowAccess.swift", "struct AXElementKey: Hashable, @unchecked Sendable {"),
            ("Modules/NaturalSwitch/DeviceMonitor.swift", "@safe final class DeviceMonitor: DeviceMonitoring {"),
            ("Tests/Unit/AppsMenuViewTests.swift", "class RunningFixture: NSRunningApplication, @unchecked Sendable {"),
        ):
            original = (ROOT / path).read_text()
            self.write(path, original.replace(anchor, anchor + "\nvar extra: UnsafeRawPointer?", 1))
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)

    def test_requires_memory_and_complete_concurrency(self) -> None:
        required = {"SWIFT_STRICT_MEMORY_SAFETY": "YES", "SWIFT_STRICT_CONCURRENCY": "complete"}
        settings = {"SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", **required}
        for key in required:
            missing = dict(settings)
            del missing[key]
            self.assertIn(key, str(policy.check_settings(missing, "Tool", True)))
            self.assertIn(key, str(policy.check_settings({key + "[arch=arm64]": "NO"}, "Tool", False)))
        self.assertFalse(policy.check_settings(settings, "Tool", True))

    def test_checks_each_variant(self) -> None:
        for variant in ("full", "base", "no_finder"):
            for name in ("Debug", "Release"):
                row = {"SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
                       "SWIFT_STRICT_MEMORY_SAFETY": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                       "TARGET_NAME": "Tool", "CONFIGURATION": name, "DESKMOTE_VARIANT": variant}
                self.assertFalse(policy.check_effective_settings([row], {"Tool"}, name, variant))
                wrong = {**row, "DESKMOTE_VARIANT": "unknown"}
                self.assertIn("DESKMOTE_VARIANT", str(policy.check_effective_settings([row, wrong], {"Tool"}, name, variant)))

    def test_direct_compiler_rejects_unchecked_pointer_access(self) -> None:
        line = next(line for line in (ROOT / "Scripts/test.sh").read_text().splitlines() if "xcrun swiftc" in line)
        flags = shlex.split(line.split("swiftc ", 1)[1].split(" -target", 1)[0])
        probe = self.write("Probe.swift", "func read(_ p: UnsafePointer<Int>) -> Int { p.pointee }")
        result = subprocess.run(["xcrun", "swiftc", *flags, "-typecheck", probe], capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("StrictMemorySafety", result.stderr)

    def test_project_and_compiler_invocations_meet_policy(self) -> None:
        self.assertFalse(policy.check_project(ROOT))
        self.assertFalse(policy.check_scripts(ROOT))

    def test_all_sources_have_only_reviewed_exceptions(self) -> None:
        self.assertFalse(policy.check_sources(ROOT))

    def test_replacing_one_exception_with_another_in_the_same_file_fails(self) -> None:
        name = "Platform/Accessibility/AXWindowAccess.swift"
        source = self.write(name, (ROOT / name).read_text())
        self.assertFalse(policy.check_sources(self.root))
        source.write_text("struct OtherKey: Hashable, @unchecked Sendable {}")
        errors = policy.check_sources(self.root)
        self.assertIn(name, str(errors))
        self.assertIn("OtherKey", str(errors))

    def test_qualified_declaration_location_and_multiplicity_matter(self) -> None:
        key = "struct AXElementKey: Hashable, @unchecked Sendable {}"
        path = "Platform/Accessibility/AXWindowAccess.swift"
        self.write(path, (ROOT / path).read_text() + "\n" + key)
        self.write("Tests/Unit/Other.swift", key)
        reader = "Platform/CoreGraphics/WindowSpaceReaders.swift"
        self.write(reader, (ROOT / reader).read_text() + """
            enum OtherReader {
                nonisolated (unsafe) private static let library = dlopen("x", 0)
            }
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)
        self.assertIn("OtherReader", str(errors))
        self.assertIn("Tests/Unit/Other.swift", str(errors))

    def test_comments_strings_inactive_branches_and_multiline_exceptions(self) -> None:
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

    def test_new_source_directory_is_covered_without_scanning_build_artifacts(self) -> None:
        self.write("NewModule/Helper.swift", "@preconcurrency import Foo")
        self.write("build/full/DerivedData/Generated.swift", "@preconcurrency import Bar")
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 1, errors)
        self.assertIn("NewModule/Helper.swift", str(errors))

    def test_port_cannot_reintroduce_unchecked_transfer(self) -> None:
        self.write("Modules/FnCommand/FnCommandTap.swift", "private struct QuartzTapPort: @unchecked Sendable {}")
        self.assertIn("QuartzTapPort", str(policy.check_sources(self.root)))

    def test_source_warning_control_cannot_downgrade_errors(self) -> None:
        self.write("App/Warning.swift", """
            @diagnose(DeprecatedDeclaration, as: ignored, reason: "test")
            func suppressed() {}
            @diagnose(DeprecatedDeclaration, as: warning)
            func downgraded() {}
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 2, errors)

    def test_rejects_weakened_target_settings_even_if_project_is_strict(self) -> None:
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

    def test_project_and_target_reject_warning_groups(self) -> None:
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

    def test_warning_groups_in_xcconfig_and_command_overrides(self) -> None:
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

    def test_empty_warning_groups_are_allowed(self) -> None:
        key = "SWIFT_WARNINGS_AS_WARNINGS_GROUPS"
        project = "DeskMote.xcodeproj/project.pbxproj"
        original = (ROOT / project).read_text()
        anchor = "SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;"
        self.write(project, original.replace(anchor, f'{anchor} {key} = "";', 1))
        self.write("Version.xcconfig", f"{key} =  \nAPP_VERSION = 1.0\n{key}[arch=arm64] = // empty\n")
        self.write("Scripts/build.sh", f'xcodebuild build {key}="" -configuration Release\nxcodebuild {key}= test')
        self.assertFalse(policy.check_project(self.root))
        self.assertFalse(policy.check_scripts(self.root))
        empty_values: list[str | list[str]] = ["", "  ", [], ["", "  "]]
        for empty in empty_values:
            with self.subTest(empty=empty):
                settings = {"TARGET_NAME": "Tool", "CONFIGURATION": "Debug", "SWIFT_VERSION": "6.0",
                            "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", "SWIFT_STRICT_MEMORY_SAFETY": "YES",
                            "SWIFT_STRICT_CONCURRENCY": "complete", "DESKMOTE_VARIANT": "full", key: empty}
                self.assertFalse(policy.check_effective_settings([settings], {"Tool"}, "Debug", "full"))

    def test_resolved_settings_reject_overrides_and_missing_targets(self) -> None:
        valid = {"TARGET_NAME": "Tool", "CONFIGURATION": "Release", "SWIFT_VERSION": "6.0",
                 "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                 "SWIFT_STRICT_MEMORY_SAFETY": "YES", "DESKMOTE_VARIANT": "full"}
        check = policy.check_effective_settings
        self.assertFalse(check([valid], {"Tool"}, "Release", "full"))
        self.assertIn("Other", str(check([valid], {"Tool", "Other"}, "Release", "full")))
        for key, value in (
            ("SWIFT_VERSION", "5.0"), ("SWIFT_TREAT_WARNINGS_AS_ERRORS", "NO"),
            ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", "DeprecatedDeclaration"),
            ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", ["DeprecatedDeclaration", "NoUsage"]),
            ("SWIFT_SUPPRESS_WARNINGS", "YES"), ("OTHER_SWIFT_FLAGS", "-no-warnings-as-errors"),
            ("OTHER_SWIFT_FLAGS", "-swift-version 5"), ("OTHER_SWIFT_FLAGS", "-suppress-warnings"),
        ):
            with self.subTest(key=key, value=value):
                errors = check([{**valid, key: value}], {"Tool"}, "Release", "full")
                self.assertIn("Tool", str(errors))
                self.assertIn("Release", str(errors))

    def test_all_native_build_phases_reject_overrides(self) -> None:
        objects = policy.project_objects(ROOT)
        for target in objects.values():
            if target["isa"] != "PBXNativeTarget":
                continue
            with self.subTest(target=target["name"]):
                phase = objects[text(sequence(target["buildPhases"])[0])]
                self.assertEqual(phase["isa"], "PBXShellScriptBuildPhase")
                env = {"PATH": os.environ["PATH"], "SRCROOT": str(ROOT), "TARGET_NAME": text(target["name"]),
                       "CONFIGURATION": "Debug", "SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                 "SWIFT_STRICT_MEMORY_SAFETY": "YES", "DESKMOTE_VARIANT": "full"}
                for key, value in (("SWIFT_VERSION", "5.0"), ("SWIFT_STRICT_MEMORY_SAFETY", "NO"),
                                   ("SWIFT_STRICT_CONCURRENCY", "minimal"),
                                   ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", "DeprecatedDeclaration")):
                    with self.subTest(key=key):
                        result = subprocess.run([text(phase["shellPath"]), "-c", text(phase["shellScript"])],
                                                cwd=ROOT, capture_output=True, text=True, env={**env, key: value})
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn(key, result.stderr)

    def test_xcconfig_cannot_override_policy(self) -> None:
        self.write("DeskMote.xcodeproj/project.pbxproj", (ROOT / "DeskMote.xcodeproj/project.pbxproj").read_text())
        self.write("Version.xcconfig", "SWIFT_SUPPRESS_WARNINGS = YES\n")
        self.assertIn("Version.xcconfig", str(policy.check_project(self.root)))

    def test_checks_every_compiler_command_including_array_and_continuations(self) -> None:
        good = "xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety"
        for bad in (
            "swiftc -swift-version 6", "swiftc -warnings-as-errors",
            "swiftc -swift-version 5 -warnings-as-errors",
            good + " -swift-version 5", good + " -suppress-warnings",
            good + " -no-warnings-as-errors", good + " -Wwarning DeprecatedDeclaration",
            good + " -Xfrontend -disable-availability-checking",
            good + " -strict-concurrency=minimal", good + " -strict-memory-safety:migrate",
            good.replace(" -strict-memory-safety", ""), good.replace(" -strict-concurrency=complete", ""),
            "xcrun swift -swift-version 6 -warnings-as-errors Helper.swift",
        ):
            with self.subTest(bad=bad):
                self.write("Scripts/other.sh", good + " One.swift\nother=(" + bad.replace(" ", " \\\n  ") + ")\n")
                self.assertIn("other.sh", str(policy.check_scripts(self.root)))

    def test_checks_xcodebuild_overrides_and_flags_added_after_an_array(self) -> None:
        for command in (
            "xcodebuild test SWIFT_STRICT_MEMORY_SAFETY=NO",
            '"${swift[@]}" -strict-concurrency=targeted Example.swift',
            "xcodebuild test SWIFT_VERSION=5.0",
            "xcodebuild build SWIFT_TREAT_WARNINGS_AS_ERRORS=NO",
            'xcodebuild build OTHER_SWIFT_FLAGS="-suppress-warnings"',
            '"${swift[@]}" -no-warnings-as-errors Example.swift',
        ):
            with self.subTest(command=command):
                self.write("Scripts/test.sh", command)
                self.assertTrue(policy.check_scripts(self.root))


class SwiftPolicyIntegrationTests(unittest.TestCase):
    def test_no_finder_passes_the_native_variant(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            (scripts / "lib").mkdir(parents=True)
            shutil.copyfile(ROOT / "Scripts/test.sh", scripts / "test.sh")
            shutil.copyfile(ROOT / "Scripts/fixtures/xcode.sh", scripts / "lib/xcode.sh")
            for name in ("check_localization.py", "check_static.py", "check_swift_policy.py"):
                (scripts / name).touch()
            for configuration in ("Debug", "Release"):
                result = subprocess.run(["/bin/bash", "Scripts/test.sh", "no-finder", configuration], cwd=root,
                                        env={"PATH": os.environ["PATH"], "TMPDIR": directory, "FIXTURE_PRINT_ARGUMENTS": "YES"},
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 48, result.stderr)
                options = result.stdout.splitlines()
                self.assertIn("DESKMOTE_VARIANT=no_finder", options)
                self.assertEqual(options[options.index("-configuration") + 1], configuration)
                self.assertIn("DESKMOTE_APPS_TEST_HOOKS=YES", options)

    def test_build_and_test_stop_before_xcode_on_policy_failure(self) -> None:
        for entry in ("build.sh", "test.sh"):
            with self.subTest(entry=entry), tempfile.TemporaryDirectory() as directory:
                root = Path(directory)
                scripts = root / "Scripts"
                (scripts / "lib").mkdir(parents=True)
                shutil.copyfile(ROOT / "Scripts" / entry, scripts / entry)
                shutil.copyfile(ROOT / "Scripts/fixtures/version.sh", scripts / "lib/version.sh")
                (scripts / "lib/release_binary.sh").touch()
                shutil.copyfile(ROOT / "Scripts/fixtures/xcode.sh", scripts / "lib/xcode.sh")
                (scripts / "check_static.py").touch()
                (scripts / "check_swift_policy.py").write_text("raise SystemExit(47)\n")
                result = subprocess.run(["/bin/bash", str(scripts / entry), "full"], cwd=root,
                                        env={"PATH": os.environ["PATH"], "TMPDIR": directory, "FIXTURE_PRINT_ARGUMENTS": "YES"},
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 47, result.stderr)
