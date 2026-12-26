from __future__ import annotations

from validated_data import sequence, text
import os
from functools import cached_property
from pathlib import Path
import shutil
import shlex
import subprocess
import sys
import tempfile
import unittest
import unittest.mock
from xml.etree import ElementTree

import check_swift_policy as policy


ROOT = Path(__file__).resolve().parents[1]
ADDITIONAL_FLAGS = ("-strict-concurrency=complete -require-explicit-sendable "
                    "-enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny")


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

    def test_desktop_fixtures_must_isolate_system_effects(self) -> None:
        self.write("Tests/Unit/Local.swift", """
            TaskbarScreenOrchestrator(runtime: runtime, windowAdjustmentEnabled: false)
            TaskbarScreenOrchestrator(runtime: runtime, windowPoller: poller, makeHeightFallback: { _ in fixture })
            coordinator.setupDockPanel(makeDockPanel: detached)
            StripOrderStore(defaults: memory)
            center.post(name: NSWorkspace.didActivateApplicationNotification, object: nil)
            FinderSync(targetedURL: target, submit: send, signalFailure: recordFailure)
        """)
        self.write("Extensions/FinderFileCreator/Live.swift", "FinderSync(targetedURL: target, submit: send)")
        self.assertFalse(policy.check_sources(self.root))
        cases = [
            ("Tests/Unit/Panel.swift", "coordinator.setupDockPanel { makeView($0) }"),
            ("Tests/Unit/Display.swift", "TaskbarScreenOrchestrator(runtime: runtime)"),
            ("Tests/Unit/Height.swift", "TaskbarScreenOrchestrator(windowPoller: poller)"),
            ("Tests/Unit/Capture.swift", "TaskbarScreenOrchestrator(makeHeightFallback: makeFallback)"),
            ("Tests/Unit/Real.swift", "TaskbarScreenOrchestrator(windowAdjustmentEnabled: true)"),
            ("Tests/Unit/Order.swift", "StripOrderStore()"),
            ("Tests/Unit/Standard.swift", "StripOrderStore(defaults: .standard)"),
            ("Tests/Unit/Missing.swift", "TaskbarScreenOrchestrator(windowPoller: nil, makeHeightFallback: fixture)"),
            ("Tests/Unit/Workspace.swift", "NSWorkspace.shared.notificationCenter.post(name: event, object: nil)"),
            ("Tests/FinderFileCreator/Alerts.swift", "FinderSync(targetedURL: target, submit: send)"),
            ("Tests/FinderFileCreator/Sound.swift", "FinderSync.init(targetedURL: target, submit: send, signalFailure: NSSound.beep)"),
            ("Tests/FinderFileCreator/Explicit.swift", "FinderSync.init(targetedURL: target, submit: send)"),
        ]
        for path, code in cases:
            self.write(path, code)
        errors = policy.check_sources(self.root)
        for path, _ in cases:
            with self.subTest(path=path):
                self.assertTrue(any(error.startswith(f"{path}:1:") for error in errors), errors)
        self.assertEqual(len(errors), len(cases))

    def test_resolved_desktop_dependencies_cannot_hide_behind_aliases(self) -> None:
        fixture = self.write("Tests/Unit/Fixture.swift", """import AppKit
typealias Tone = NSSound
typealias Workspace = NSWorkspace
@MainActor func exercise() {
    AppKit.NSSound.beep()
    _ = AppKit.NSWorkspace.shared
    Tone.beep()
    _ = Workspace.shared
    let shared = UserDefaults.standard
    _ = StripOrderStore(defaults: shared)
    let store: StripOrderStore = .init()
    _ = store
}
""")
        model = self.write("App/Store.swift", """import Foundation
struct StripOrderStore {
    init(defaults: UserDefaults = .standard) {}
}
""")
        flags = ["-module-name", "Probe", "-parse-as-library", str(model), str(fixture)]
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            errors = policy.check_inferred_types(flags)
            for line, name in ((5, "NSSound.beep"), (6, "NSWorkspace.shared"), (7, "NSSound.beep"),
                               (8, "NSWorkspace.shared"), (9, "UserDefaults.standard"), (11, "StripOrderStore.defaults")):
                with self.subTest(line=line):
                    self.assertTrue(any(f"Fixture.swift:{line}:" in error and name in error for error in errors), errors)
            self.assertEqual(len(errors), 6, errors)
            fixture.write_text("""import Foundation
struct Tone { static func beep() {} }
func exercise(_ defaults: UserDefaults) {
    Tone.beep()
    _ = StripOrderStore(defaults: defaults)
}
""")
            self.assertFalse(policy.check_inferred_types(flags))

    def test_panel_defaults_are_checked_across_extensions(self) -> None:
        model = self.write("App/PanelSetup.swift", "")
        fixture = self.write("Tests/Unit/Panel.swift", """
func exercise(_ panel: PanelCoordinator) {
    panel.setupDockPanel()
    panel.setupDockPanel(makeDockPanel: {})
}
""")
        flags = ["-module-name", "Probe", "-parse-as-library", str(model), str(fixture)]
        method = "func setupDockPanel(makeTaskbarView: () -> Void = {}, makeDockPanel: () -> Void = {}) {}"
        for owner in ("class PanelCoordinator", "class PanelCoordinator {}\nextension PanelCoordinator"):
            with self.subTest(owner=owner), unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
                model.write_text(owner + " { " + method + " }")
                errors = policy.check_inferred_types(flags)
                self.assertEqual(len(errors), 1, errors)
                self.assertIn("Panel.swift:3:", errors[0])
                self.assertIn("PanelCoordinator.makeDockPanel", errors[0])

    def test_implicit_finder_initializer_requires_failure_feedback(self) -> None:
        fixture = self.write("Tests/FinderFileCreator/Fixture.swift", """
func exercise() {
    let sync: FinderSync = .init(targetedURL: { nil }, submit: { _, _ in .failed })
    _ = sync
}
""")
        folder = ROOT / "Extensions/FinderFileCreator"
        flags = ["-module-name", "Probe", "-parse-as-library", str(folder / "FinderSync.swift"),
                 str(folder / "FinderFileCreationIPC.swift"), str(fixture)]
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            errors = policy.check_inferred_types(flags)
            self.assertEqual(len(errors), 1, errors)
            self.assertIn("Fixture.swift:3:", errors[0])
            self.assertIn("FinderSync.signalFailure", errors[0])
            fixture.write_text(fixture.read_text().replace(".failed })", ".failed }, signalFailure: {})"))
            self.assertFalse(policy.check_inferred_types(flags))

    def test_zero_argument_finder_construction_uses_live_effects(self) -> None:
        fixture = self.write("Tests/FinderFileCreator/Implicit.swift", """typealias Creator = FinderSync
func exercise() {
    let sync: FinderSync = .init()
    _ = sync
    _ = Creator()
    let create: () -> FinderSync = Creator.init
    _ = create
}
""")
        folder = ROOT / "Extensions/FinderFileCreator"
        flags = ["-module-name", "Probe", "-parse-as-library", str(folder / "FinderSync.swift"),
                 str(folder / "FinderFileCreationIPC.swift"), str(fixture)]
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            errors = policy.check_inferred_types(flags)
        self.assertEqual(len(errors), 3, errors)
        for line in (3, 5, 6):
            self.assertTrue(any(f"Implicit.swift:{line}:" in error and "FinderSync.init()" in error for error in errors))

    def test_explicit_trailing_handlers_remain_isolated(self) -> None:
        model = self.write("App/PanelSetup.swift", """class PanelCoordinator {
    func setupDockPanel(makeTaskbarView: () -> Void = {}, makeDockPanel: () -> Void = {}) {}
}
""")
        fixture = self.write("Tests/FinderFileCreator/Trailing.swift", """func exercise(_ panel: PanelCoordinator) {
    panel.setupDockPanel(makeTaskbarView: {}) {}
    _ = FinderSync(targetedURL: { nil }, submit: { _, _ in .failed }) {}
}
""")
        folder = ROOT / "Extensions/FinderFileCreator"
        flags = ["-module-name", "Probe", "-parse-as-library", str(folder / "FinderSync.swift"),
                 str(folder / "FinderFileCreationIPC.swift"), str(model), str(fixture)]
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            self.assertFalse(policy.check_inferred_types(flags))
        self.assertFalse(policy.check_sources(self.root))
        fixture.write_text("panel.setupDockPanel {}\n_ = FinderSync(targetedURL: { nil }) { _, _ in .failed }")
        self.assertEqual(len(policy.check_sources(self.root)), 2)

    def test_screen_defaults_follow_the_resolved_constructor(self) -> None:
        model = self.write("App/Screen.swift", """import Foundation
@MainActor final class TaskbarScreenOrchestrator {
    init(startCoordinator: () -> Bool = { true }, windowAdjustmentEnabled: Bool = true,
         windowPoller: Int? = nil, makeHeightFallback: (() -> Int)? = nil) {}
}
struct SettingsCoordinator {
    init(defaults: UserDefaults = .standard) {}
}
""")
        fixture = self.write("Tests/Unit/Display.swift", """typealias ScreenSession = TaskbarScreenOrchestrator
@MainActor func exercise() {
    let screen: TaskbarScreenOrchestrator = .init()
    _ = screen
    _ = ScreenSession(windowAdjustmentEnabled: false)
    _ = ScreenSession(startCoordinator: { false })
    _ = ScreenSession(startCoordinator: { false }, windowAdjustmentEnabled: true, windowPoller: 2)
    _ = ScreenSession(startCoordinator: { false }, windowPoller: nil, makeHeightFallback: { 3 })
    _ = ScreenSession(startCoordinator: { false }, windowAdjustmentEnabled: false)
    _ = ScreenSession(startCoordinator: { false }, windowPoller: 2, makeHeightFallback: { 3 })
    _ = SettingsCoordinator()
    _ = ScreenSession(startCoordinator: { false }, windowAdjustmentEnabled: true, windowPoller: .none, makeHeightFallback: { 3 })
    _ = ScreenSession(startCoordinator: { false }, windowAdjustmentEnabled: true, windowPoller: 2, makeHeightFallback: Optional.none)
    _ = ScreenSession(startCoordinator: { false }, windowPoller: .some(2), makeHeightFallback: Optional.some({ 3 }))
    let missing: Int? = nil
    _ = ScreenSession(startCoordinator: { false }, windowPoller: missing, makeHeightFallback: { 3 })
}
""")
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            errors = policy.check_inferred_types(["-module-name", "Probe", "-parse-as-library", str(model), str(fixture)])
        for line, name in ((3, "startCoordinator"), (5, "startCoordinator"), (6, "windowPoller"),
                           (7, "makeHeightFallback"), (8, "windowPoller"), (11, "SettingsCoordinator.defaults"),
                           (12, "windowPoller"), (13, "makeHeightFallback"), (16, "windowPoller")):
            with self.subTest(line=line):
                self.assertTrue(any(f"Display.swift:{line}:" in error and name in error for error in errors), errors)
        for line in (9, 10, 14):
            self.assertFalse(any(f"Display.swift:{line}:" in error for error in errors), errors)

    def test_apps_requires_exact_shared_view_sources(self) -> None:
        app = str(self.write("Modules/Apps/View.swift", ""))
        hierarchy = str(self.write("UI/ViewHierarchy.swift", ""))
        press = str(self.write("UI/ButtonPress.swift", ""))
        other = str(self.write("UI/Unrelated.swift", ""))
        files = [app, hierarchy, press]
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            self.assertFalse(policy.check_membership("DeskMoteApps", files))
            self.assertIn("missing source UI/ButtonPress.swift",
                          str(policy.check_membership("DeskMoteApps", files[:-1])))
            self.assertIn("unexpected source", str(policy.check_membership("DeskMoteApps", files + [other])))
            self.assertIn("duplicate Swift input", str(policy.check_membership("DeskMoteApps", files + [press])))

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
        source = self.write("Modules/Check/Check.swift", "let value = 42")
        files = self.write("Inputs.SwiftFileList", str(source) + "\n")
        invocation = f"builtin-SwiftDriver -- /usr/bin/swiftc -module-name Check @{files} -swift-version 6"
        good = invocation + " -strict-memory-safety -warnings-as-errors " + ADDITIONAL_FLAGS
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            self.assertFalse(policy.check_build_log(self.write("build.log", good), {"Check"}))
            for command, reason in (("", "coverage"), (invocation, "Swift requires"),
                                    (good + " -strict-concurrency=targeted", "forbidden"),
                                    (good + " -suppress-warnings", "forbidden")):
                with self.subTest(command=command):
                    errors = policy.check_build_log(self.write("build.log", command), {"Check"})
                    self.assertIn(reason, str(errors))
                    self.assertNotIn("unexpected source", str(errors))
            missing_target = policy.check_build_log(self.write("build.log", good), {"Check", "Other"})
            self.assertEqual(len(missing_target), 1)
            self.assertEqual(missing_target[0], "Unexpected Swift target coverage: ['Other']")

    def test_driver_rejects_uninspected_response_files_and_options(self) -> None:
        source = self.write("Modules/Check/Check.swift", "let value = 42")
        flags = "-swift-version 6 -strict-memory-safety -warnings-as-errors " + ADDITIONAL_FLAGS
        files = self.write("Check.SwiftFileList", str(source) + "\n")
        extra = self.write("Additional.rsp", "-suppress-warnings\n")
        invocation = f"builtin-SwiftDriver -- swiftc -module-name Check {flags} @{files}"
        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            for option in (f"@{extra}", f"-filelist {extra}"):
                with self.subTest(option=option):
                    log = self.write("build.log", f"{invocation} {option}")
                    self.assertIn("uninspected", str(policy.check_build_log(log, {"Check"})))
            for invalid in ("-suppress-warnings", f"@{extra}"):
                with self.subTest(invalid=invalid):
                    files.write_text(f"{source}\n{invalid}\n")
                    self.assertIn("uninspected", str(policy.check_build_log(self.write("build.log", invocation), {"Check"})))

    def test_driver_and_auxiliary_commands_must_use_checked_mode(self) -> None:
        source = self.write("Modules/Check/Check.swift", "let value = 42")
        flags = "-swift-version 6 -strict-memory-safety -warnings-as-errors " + ADDITIONAL_FLAGS
        weakened = [flags.replace(option, "") for option in (
            "-strict-concurrency=complete", "-require-explicit-sendable", "-enforce-exclusivity=checked",
            "-enable-upcoming-feature ExistentialAny",
        )]
        weakened.extend(flags + " " + option for option in (
            "-Ounchecked", "-remove-runtime-asserts", "-assert-config Unchecked",
            "-enforce-exclusivity=unchecked", "-disable-actor-data-race-checks",
            "-enable-upcoming-feature ExistentialAny:migrate", "-Xfrontend -disable-dynamic-actor-isolation",
        ))
        for options in weakened:
            with self.subTest(options=options), unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
                command = f"swiftc -module-name Check {options} {source}"
                self.write("other.sh", command)
                self.assertTrue(policy.check_scripts(self.root))
                log = self.write("build.log", "builtin-SwiftDriver -- " + command)
                self.assertRegex(str(policy.check_build_log(log, {"Check"})), "Swift requires|forbidden")

    def test_compiler_rejects_implicit_existentials_and_invalid_sendability(self) -> None:
        for code, reason in (
            ("protocol Value {}\nfunc use(_ value: Value) {}", "any Value"),
            ("class Ref {}\npublic struct Box: Sendable { let ref: Ref }", "Sendable"),
        ):
            with self.subTest(reason=reason):
                source = self.write("Probe.swift", code)
                errors = policy.check_inferred_types(["-module-name", "Probe", str(source)])
                self.assertIn(reason, str(errors))

    def test_public_types_need_explicit_isolation_or_sendability(self) -> None:
        self.write("Module.swift", """
            public struct Box { public let id: Int }
            public enum Result { case ready }
            public final class Service {}
            @MainActor public final class View {}
            public struct Key: Hashable, Sendable {}
            public actor Store {}
        """)
        errors = policy.check_sources(self.root)
        self.assertEqual(len(errors), 3, errors)
        for name in ("Box", "Result", "Service"):
            self.assertIn(name, str(errors))

    def test_each_target_requires_effective_driver_flags(self) -> None:
        targets = {"DeskMote", "DeskMoteTests", "DeskMoteApps", "CommandShift", "NaturalSwitch", "FnCommand",
                   "DeskMoteFinder", "DeskMoteFinderService"}
        rows = [{"TARGET_NAME": target, "CONFIGURATION": "Release",
                 "SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
                 "SWIFT_STRICT_MEMORY_SAFETY": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                 "OTHER_SWIFT_FLAGS": ADDITIONAL_FLAGS} for target in sorted(targets)]
        self.assertFalse(policy.check_effective_settings(rows, targets))
        for row in rows:
            with self.subTest(target=row["TARGET_NAME"]):
                row["OTHER_SWIFT_FLAGS"] = "-strict-concurrency=complete"
                errors = policy.check_effective_settings(rows, targets)
                self.assertIn(row["TARGET_NAME"], str(errors))
                row["OTHER_SWIFT_FLAGS"] = ADDITIONAL_FLAGS

    def test_release_is_the_only_configuration(self) -> None:
        objects = policy.project_objects(ROOT)
        owners = [row for row in objects.values() if row["isa"] in {"PBXNativeTarget", "PBXProject"}]
        self.assertEqual(len(owners), 9)
        for owner in owners:
            with self.subTest(owner=owner.get("name", "project")):
                group = objects[text(owner["buildConfigurationList"])]
                names = [text(objects[text(key)]["name"]) for key in sequence(group["buildConfigurations"])]
                self.assertEqual(names, list[str](["Release"]))
                self.assertEqual(group["defaultConfigurationName"], "Release")
        scheme = ElementTree.parse(ROOT / "DeskMote.xcodeproj/xcshareddata/xcschemes/DeskMote.xcscheme")
        actions = ["TestAction", "LaunchAction", "ProfileAction", "AnalyzeAction", "ArchiveAction"]
        values = [element.attrib["buildConfiguration"] for name in actions for element in scheme.findall(name)]
        self.assertEqual(values, list[str](["Release"] * 5))

    def test_project_rejects_stale_configuration_references(self) -> None:
        for defect in ("default", "orphan", "duplicate", "dangling", "missing"):
            with self.subTest(defect=defect):
                graph = policy.project_objects(ROOT)
                project = next(value for value in graph.values() if value["isa"] == "PBXProject")
                configs = graph[text(project["buildConfigurationList"])]
                entries = sequence(configs["buildConfigurations"])
                if defect == "default":
                    configs["defaultConfigurationName"] = "Preview"
                elif defect == "orphan":
                    graph["extra"] = {**graph[text(entries[0])], "name": "Preview"}
                elif defect == "duplicate":
                    entries.append(entries[0])
                elif defect == "dangling":
                    entries[0] = "unknown"
                else:
                    entries.clear()
                with unittest.mock.patch.object(policy, "project_objects", return_value=graph):
                    try:
                        errors = policy.check_project(ROOT)
                    except KeyError as error:
                        self.fail(f"Missing configuration diagnostic for {error}")
                    self.assertIn("configuration", str(errors).lower())

    def test_project_must_keep_all_eight_targets_and_release(self) -> None:
        project = "DeskMote.xcodeproj/project.pbxproj"
        original = (ROOT / project).read_text()
        for name in ("DeskMoteFinderService", "Release"):
            with self.subTest(name=name):
                self.write(project, original.replace(f"name = {name};", "name = Other;"))
                self.assertIn(name, str(policy.check_project(self.root)))

    def test_source_membership_is_exact_for_every_target(self) -> None:
        extra = self.write("Unrelated.swift", "struct Unrelated {}")
        for name in sorted(policy.TARGETS):
            with self.subTest(name=name):
                paths = sorted(str(path) for path in policy.expected_sources(name))
                self.assertTrue(paths)
                self.assertFalse(policy.check_membership(name, paths))
                self.assertIn("missing source", str(policy.check_membership(name, paths[1:])))
                for other in (str(extra), paths[0]):
                    self.assertTrue(policy.check_membership(name, paths + [other]))

    def test_only_the_app_can_use_the_generated_asset_source_from_its_own_build(self) -> None:
        source = self.write("App/Entry.swift", "struct Entry {}")
        log = self.root / "xcodebuild.log"
        flags = "-swift-version 6 -strict-memory-safety -warnings-as-errors " + ADDITIONAL_FLAGS
        prefix = "Build/Intermediates.noindex/DeskMote.build"
        suffix = "DeskMote.build/DerivedSources/GeneratedAssetSymbols.swift"

        def verify(target: str, generated: Path, directory: str) -> list[str]:
            listing = self.write(f"{directory}/{target}.build/Objects-normal/arm64/{target}.SwiftFileList",
                                 f"{source}\n{generated}\n")
            log.write_text(f"builtin-SwiftDriver -- swiftc -module-name {target} {flags} @{listing}")
            return policy.check_build_log(log, {target})

        with unittest.mock.patch.object(policy, "ROOT", self.root.resolve()):
            for directory in (f"{prefix}/Release", f"DerivedData/{prefix}/Release"):
                asset = self.write(f"{directory}/{suffix}", "struct Generated {}")
                self.assertFalse(verify("DeskMote", asset, directory))
                self.assertTrue(verify("DeskMoteTests", asset, directory))
                self.assertTrue(verify("DeskMote", asset, f"{prefix}/Preview"))
            for path in ("GeneratedAssetSymbols.swift", f"{prefix}/Release/Other.build/DerivedSources/GeneratedAssetSymbols.swift",
                         f"{prefix}/Release/DeskMote.build/DerivedSources/Other.swift"):
                self.assertTrue(verify("DeskMote", self.write(path, "struct Other {}"), f"{prefix}/Release"))

    def test_missing_apps_suite_blocks_testing(self) -> None:
        files = [str(path) for path in (ROOT / "Tests").rglob("*.swift") if path.name != "AppsMenuViewTests.swift"]
        errors = policy.check_membership("DeskMoteTests", files)
        self.assertIn("AppsMenuViewTests.swift", str(errors))

    def test_direct_swift_scripts(self) -> None:
        for name in ("tool", "tool.bash", "tool.sh"):
            self.write(name, "#!/bin/bash\nswift Helper.swift\n")
        errors = policy.check_scripts(self.root)
        self.assertEqual(len(errors), 3, errors)

    def test_direct_inspection_rejects_missing_finder_files_and_safety_downgrades(self) -> None:
        for arguments, reason in (
            (["Tests/FinderFileCreator/FileCreatorTests.swift"], "FileCreator.swift"),
            (["-Ounchecked", "Extensions/FinderFileCreator/FileCreator.swift"], "-Ounchecked"),
        ):
            with self.subTest(reason=reason):
                command = ["check_swift_policy.py", "--direct", "FinderFileCreatorTests",
                           "-swift-version", "6", "-strict-memory-safety", "-warnings-as-errors",
                           *ADDITIONAL_FLAGS.split(), "-parse-as-library", *arguments]
                with unittest.mock.patch.object(sys, "argv", command):
                    self.assertIn(reason, str(policy.inspect_sources()))

    def test_settings_cannot_disable_runtime_checks(self) -> None:
        for key, value in (("SWIFT_OPTIMIZATION_LEVEL", "-Ounchecked"),
                           ("SWIFT_ENFORCE_EXCLUSIVE_ACCESS", "off"),
                           ("OTHER_SWIFT_FLAGS", "-Xfrontend -remove-runtime-asserts")):
            with self.subTest(key=key):
                self.assertTrue(policy.check_settings({key: value}, "Tool", False))

    def test_driver_log_rejects_non_swift_warnings(self) -> None:
        for warning in ("ld: warning: duplicate library", "warning: skipped input", "file.m:1:3: warning: invalid"):
            with self.subTest(warning=warning):
                log = self.write("build.log", warning)
                self.assertIn(warning, str(policy.check_build_log(log, set())))

    def test_missing_reviewed_files_fail_a_repository_scan(self) -> None:
        self.write("Scripts/SwiftExceptions.swift", (ROOT / "Scripts/SwiftExceptions.swift").read_text())
        self.write("Scripts/SwiftSafety.json", (ROOT / "Scripts/SwiftSafety.json").read_text())
        with unittest.mock.patch.object(policy, "ROOT", self.root):
            errors = policy.check_sources(self.root)
        self.assertIn("AXWindowAccess.swift", str(errors))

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
        settings = {"SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
                    "OTHER_SWIFT_FLAGS": ADDITIONAL_FLAGS, **required}
        for key in required:
            missing = dict(settings)
            del missing[key]
            self.assertIn(key, str(policy.check_settings(missing, "Tool", True)))
            self.assertIn(key, str(policy.check_settings({key + "[arch=arm64]": "NO"}, "Tool", False)))
        self.assertFalse(policy.check_settings(settings, "Tool", True))

    def test_resolved_configuration_must_match_release(self) -> None:
        row = {"SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES",
               "SWIFT_STRICT_MEMORY_SAFETY": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
               "TARGET_NAME": "Tool", "CONFIGURATION": "Release", "OTHER_SWIFT_FLAGS": ADDITIONAL_FLAGS}
        self.assertFalse(policy.check_effective_settings([row], {"Tool"}))
        self.assertIn("Release", str(policy.check_effective_settings([{**row, "CONFIGURATION": "Preview"}], {"Tool"})))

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
        self.write("build/release/DerivedData/Generated.swift", "@preconcurrency import Bar")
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
            ("SWIFT_TREAT_WARNINGS_AS_ERRORS = YES;", "Project Release", f"{key} = DeprecatedDeclaration;"),
            ("PRODUCT_NAME = DeskMoteApps;", "DeskMoteApps Release",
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
                settings = {"TARGET_NAME": "Tool", "CONFIGURATION": "Release", "SWIFT_VERSION": "6.0",
                            "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", "SWIFT_STRICT_MEMORY_SAFETY": "YES",
                            "SWIFT_STRICT_CONCURRENCY": "complete", key: empty,
                            "OTHER_SWIFT_FLAGS": ADDITIONAL_FLAGS}
                self.assertFalse(policy.check_effective_settings([settings], {"Tool"}))

    def test_resolved_settings_reject_overrides_and_missing_targets(self) -> None:
        valid = {"TARGET_NAME": "Tool", "CONFIGURATION": "Release", "SWIFT_VERSION": "6.0",
                 "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                 "SWIFT_STRICT_MEMORY_SAFETY": "YES",
                 "OTHER_SWIFT_FLAGS": ADDITIONAL_FLAGS}
        check = policy.check_effective_settings
        self.assertFalse(check([valid], {"Tool"}))
        with self.subTest(problem="duplicate"):
            self.assertIn("duplicate", str(check([valid, valid], {"Tool"})))
        with self.subTest(problem="unknown target"):
            other = {**valid, "TARGET_NAME": "Unknown"}
            self.assertIn("Unknown", str(check([valid, other], {"Tool"})))
        self.assertIn("Other", str(check([valid], {"Tool", "Other"})))
        for key, value in (
            ("SWIFT_VERSION", "5.0"), ("SWIFT_TREAT_WARNINGS_AS_ERRORS", "NO"),
            ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", "DeprecatedDeclaration"),
            ("SWIFT_WARNINGS_AS_WARNINGS_GROUPS", ["DeprecatedDeclaration", "NoUsage"]),
            ("SWIFT_SUPPRESS_WARNINGS", "YES"), ("OTHER_SWIFT_FLAGS", "-no-warnings-as-errors"),
            ("OTHER_SWIFT_FLAGS", "-swift-version 5"), ("OTHER_SWIFT_FLAGS", "-suppress-warnings"),
        ):
            with self.subTest(key=key, value=value):
                errors = check([{**valid, key: value}], {"Tool"})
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
                       "CONFIGURATION": "Release", "SWIFT_VERSION": "6.0", "SWIFT_TREAT_WARNINGS_AS_ERRORS": "YES", "SWIFT_STRICT_CONCURRENCY": "complete",
                 "SWIFT_STRICT_MEMORY_SAFETY": "YES",
                 "OTHER_SWIFT_FLAGS": ADDITIONAL_FLAGS}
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
        good = "xcrun swiftc -swift-version 6 -warnings-as-errors -strict-memory-safety " + ADDITIONAL_FLAGS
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
    def test_release_test_invocation_keeps_access_private(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            scripts = root / "Scripts"
            (scripts / "lib").mkdir(parents=True)
            shutil.copyfile(ROOT / "Scripts/test.sh", scripts / "test.sh")
            shutil.copyfile(ROOT / "Scripts/fixtures/xcode.sh", scripts / "lib/xcode.sh")
            shutil.copyfile(ROOT / "Scripts/fixtures/discovery.py", scripts / "test_discovery.py")
            for name in ("check_localization.py", "check_static.py", "check_swift_policy.py"):
                (scripts / name).touch()
            result = subprocess.run(["/bin/bash", "Scripts/test.sh"], cwd=root,
                                    env={"PATH": os.environ["PATH"], "TMPDIR": directory, "FIXTURE_PRINT_ARGUMENTS": "YES"},
                                    capture_output=True, text=True)
            self.assertEqual(result.returncode, 48, result.stderr)
            options = result.stdout.splitlines()
            self.assertEqual(options[options.index("-configuration") + 1], "Release")
            self.assertFalse(any(value.startswith("DESKMOTE_VARIANT=") for value in options))
            self.assertNotIn("DESKMOTE_APPS_TEST_HOOKS=YES", options)
            self.assertNotIn("ENABLE_TESTABILITY=YES", options)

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
                result = subprocess.run(["/bin/bash", str(scripts / entry)], cwd=root,
                                        env={"PATH": os.environ["PATH"], "TMPDIR": directory, "FIXTURE_PRINT_ARGUMENTS": "YES"},
                                        capture_output=True, text=True)
                self.assertEqual(result.returncode, 47, result.stderr)
