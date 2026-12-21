from __future__ import annotations

import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import check_swift_policy as policy
from validated_data import sequence, text


ROOT = Path(__file__).resolve().parents[1]
Graph = dict[str, dict[str, object]]


def target(graph: Graph, name: str) -> dict[str, object]:
    return next(row for row in graph.values() if row["isa"] == "PBXNativeTarget" and row["name"] == name)


def phase(graph: Graph, name: str, kind: str) -> dict[str, object]:
    phases = [graph[text(key)] for key in sequence(target(graph, name)["buildPhases"])]
    return next(row for row in phases if row["isa"] == kind)


class ModuleRulesTests(unittest.TestCase):
    def test_project_ownership(self) -> None:
        self.assertFalse(policy.check_project(ROOT))
        for change, reason in (
            ("dependency", "NaturalSwitch -> FnCommand"),
            ("duplicate", "duplicate"),
            ("location", "DeskMoteFinderService.xpc"),
            ("missing", "DeskMoteApps"),
            ("foreign", "CommandShift"),
            ("unknown", "broken-reference"),
            ("resource", "ReplayFixtures"),
            ("link", "libNaturalSwitch.a"),
        ):
            with self.subTest(change=change):
                graph = policy.project_objects(ROOT)
                self.change_graph(graph, change)
                with patch.object(policy, "project_objects", return_value=graph):
                    errors = policy.check_project(ROOT)
                self.assertIn(reason, "\n".join(errors))

    def change_graph(self, graph: Graph, change: str) -> None:
        def files(owner: str, kind: str = "PBXSourcesBuildPhase") -> list[object]:
            return sequence(phase(graph, owner, kind)["files"])

        if change == "dependency":
            fn = next(key for key, row in graph.items()
                      if row["isa"] == "PBXTargetDependency" and graph[text(row["target"])]["name"] == "FnCommand")
            target(graph, "NaturalSwitch")["dependencies"] = [fn]
        elif change == "duplicate":
            source = files("CommandShift")
            source.append(source[0])
        elif change == "location":
            phase(graph, "DeskMoteFinder", "PBXCopyFilesBuildPhase")["dstPath"] = "$(CONTENTS_FOLDER_PATH)/PlugIns"
        elif change == "missing":
            files("DeskMoteApps").pop()
        elif change == "foreign":
            files("CommandShift")[0] = files("NaturalSwitch")[0]
        elif change == "unknown":
            files("DeskMote")[0] = "broken-reference"
        elif change == "resource":
            files("DeskMote", "PBXResourcesBuildPhase").extend(files("DeskMoteTests", "PBXResourcesBuildPhase"))
        elif change == "link":
            links = files("DeskMote", "PBXFrameworksBuildPhase")
            links.remove(next(key for key in links
                              if graph[text(graph[text(key)]["fileRef"])]["path"] == "libNaturalSwitch.a"))
        else:
            self.fail(change)

    def test_adapter_imports(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)

            def source(path: str, body: str) -> None:
                file = root / path
                file.parent.mkdir(parents=True, exist_ok=True)
                file.write_text(body)

            source("App/DesktopRuntime/DeskMoteModules.swift", "import CommandShift\nimport NaturalSwitch\nimport FnCommand")
            source("App/DesktopRuntime/FullTaskbarAccessories.swift", "import DeskMoteApps")
            source("Tests/Unit/Example.swift", "@testable import DeskMoteApps")
            source("Core/Text.swift", 'let message = "import FnCommand"\n// import NaturalSwitch or canImport(DeskMoteApps)')
            source("Core/System.swift", "#if canImport(AppKit)\nimport AppKit\n#endif")
            self.assertFalse(policy.check_sources(root))
            cases = [
                ("Core/Search.swift", "import DeskMoteApps", "DeskMoteApps"),
                ("Modules/FnCommand/Monitor.swift", "import NaturalSwitch", "NaturalSwitch"),
                ("Modules/Apps/Panel.swift", "import class CommandShift.CommandShiftModule", "CommandShift"),
                ("App/DesktopViews/Panel.swift", "@preconcurrency import FnCommand", "FnCommand"),
                ("UI/Palette.swift", "#if UNUSED\nimport DeskMoteFinder\n#endif", "DeskMoteFinder"),
                ("Platform/Probe.swift", "import DeskMoteFinderService", "DeskMoteFinderService"),
                ("Core/Factory.swift", "import DeskMote", "DeskMote"),
                ("App/DesktopViews/Hidden.swift", "#if canImport(DeskMoteApps)\n"
                 "@MainActor func slot() { _ = makeProductionLeadingSlotFactory() }\n#endif", "DeskMoteApps"),
                ("Modules/NaturalSwitch/Probe.swift", "#if UNUSED\n#elseif !canImport(FnCommand)\n#endif", "FnCommand"),
            ]
            for path, code, _ in cases:
                source(path, code)
            errors = policy.check_sources(root)
            for path, _, name in cases:
                with self.subTest(path=path):
                    self.assertTrue(any(path in error and name in error for error in errors), errors)

    def test_unqualified_factory_call(self) -> None:
        def valid_settings(_: Path) -> list[str]:
            return []

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            for folder in ("App", "Core", "Platform", "UI"):
                shutil.copytree(ROOT / folder, root / folder)
            with (patch.object(sys, "argv", ["check_swift_policy.py"]),
                  patch.object(policy, "ROOT", root),
                  patch.object(policy, "check_xcode", new=valid_settings),
                  patch.object(policy, "check_inferred_types", return_value=list[str]()),
                  patch.object(policy, "check_project", return_value=list[str]()),
                  patch.object(policy, "check_sources", return_value=list[str]())):
                self.assertFalse(policy.inspect_sources())
                file = root / "App/DesktopAppLifecycle/DesktopSession.swift"
                self.assert_factory_unavailable(file, file.read_text() +
                                                "\n@MainActor func requestSlot() { _ = makeProductionLeadingSlotFactory() }\n")
                view = root / "App/DesktopViews/TaskbarView.swift"
                entry = "func installLeadingSlot(_ factory: TaskbarLeadingSlotFactory?) {"
                unexpected = "if factory == nil { _ = makeProductionLeadingSlotFactory() }"
                with self.subTest(scenario="missing attachment must not request Apps"):
                    self.assert_factory_unavailable(view, view.read_text().replace(entry, entry + "\n        " + unexpected))

    def assert_factory_unavailable(self, file: Path, changed: str) -> None:
        original = file.read_text()
        self.assertNotEqual(changed, original)
        try:
            file.write_text(changed)
            errors = "\n".join(policy.inspect_sources())
            self.assertIn(f"{file.name}:", errors)
            self.assertIn("error: cannot find 'makeProductionLeadingSlotFactory' in scope", errors)
            self.assertEqual(errors.count(": error: "), 1, errors)
        finally:
            file.write_text(original)
