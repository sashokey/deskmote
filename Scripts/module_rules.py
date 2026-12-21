from __future__ import annotations

import os
import subprocess
import tempfile
from collections import Counter
from pathlib import Path

from validated_data import sequence, text


Graph = dict[str, dict[str, object]]
LIBRARIES = {"DeskMoteApps", "CommandShift", "NaturalSwitch", "FnCommand"}
DEPENDENCIES = {
    "DeskMote": LIBRARIES | {"DeskMoteFinder"},
    "DeskMoteFinder": {"DeskMoteFinderService"},
    "DeskMoteTests": LIBRARIES | {"DeskMote"},
}
PRODUCTS = {
    "DeskMote": ("DeskMote.app", "application"),
    "DeskMoteFinder": ("DeskMoteFinder.appex", "app-extension"),
    "DeskMoteFinderService": ("DeskMoteFinderService.xpc", "xpc-service"),
    "DeskMoteTests": ("DeskMoteTests.xctest", "bundle.unit-test"),
    **{name: (f"lib{name}.a", "library.static") for name in LIBRARIES},
}
RESOURCES = {
    "DeskMote": {"Resources/AppIcon.icon", "Resources/Localizable.xcstrings", "Resources/InfoPlist.xcstrings",
                 "Modules/Apps/Resources/Apps.xcstrings"},
    "DeskMoteTests": {"Tests/ReplayFixtures"},
}
EMBEDS = {
    "DeskMote": ("DeskMoteFinder.appex", "13", ""),
    "DeskMoteFinder": ("DeskMoteFinderService.xpc", "16", "$(CONTENTS_FOLDER_PATH)/XPCServices"),
}
COMPOSITION = {
    "App/DesktopAppLifecycle/DeskMoteApp.swift",
    "App/DesktopAppLifecycle/AppDelegate.swift",
    "App/DesktopRuntime/DeskMoteModules.swift",
    "App/DesktopRuntime/FullTaskbarAccessories.swift",
}


def mismatch(owner: str, role: str, found: list[str], expected: set[str]) -> list[str]:
    counts = Counter(found)
    errors = [f"{owner} -> {item}: duplicate {role}" for item in sorted(counts) if counts[item] > 1]
    errors.extend(f"{owner} -> {item}: unexpected {role}" for item in sorted(counts.keys() - expected))
    errors.extend(f"{owner} -> {item}: missing {role}" for item in sorted(expected - counts.keys()))
    return errors


def references(objects: Graph, keys: object, kind: str) -> list[dict[str, object]]:
    result = []
    for key in sequence(keys):
        item = objects[text(key)]
        if item["isa"] != kind:
            raise ValueError(f"{key}: expected {kind}")
        result.append(item)
    return result


def file_paths(objects: Graph, group: str) -> dict[str, str]:
    paths: dict[str, str] = {}
    seen: set[str] = set()

    def visit(key: str, parent: Path) -> None:
        if key in seen:
            raise ValueError(f"duplicate project reference {key}")
        seen.add(key)
        entry = objects[key]
        tree = text(entry["sourceTree"])
        segment = Path(text(entry.get("path", "")))
        if tree not in {"<group>", "SOURCE_ROOT", "BUILT_PRODUCTS_DIR"} or segment.is_absolute() or ".." in segment.parts:
            raise ValueError(f"Unexpected location for {key}: {tree}/{segment}")
        path = parent / segment if tree == "<group>" else segment
        if entry["isa"] == "PBXGroup":
            for child in sequence(entry["children"]):
                visit(text(child), path)
        elif entry["isa"] == "PBXFileReference":
            paths[key] = str(path)
        else:
            raise ValueError(f"Unexpected reference {key}")

    visit(group, Path())
    return paths


def dependency_names(objects: Graph, project: str, target: dict[str, object]) -> list[str]:
    names = []
    for dep in references(objects, target["dependencies"], "PBXTargetDependency"):
        key = text(dep["target"])
        other = objects[key]
        proxy = objects[text(dep["targetProxy"])]
        if (other["isa"] != "PBXNativeTarget" or proxy["isa"] != "PBXContainerItemProxy"
                or proxy["containerPortal"] != project or proxy["remoteGlobalIDString"] != key
                or proxy["remoteInfo"] != other["name"]):
            raise ValueError(f"{target['name']}: inconsistent dependency {key}")
        names.append(text(other["name"]))
    return names


def product_errors(objects: Graph, target: dict[str, object]) -> list[str]:
    name = text(target["name"])
    product = objects[text(target["productReference"])]
    filename, kind = PRODUCTS[name]
    if (product["isa"] != "PBXFileReference" or product["sourceTree"] != "BUILT_PRODUCTS_DIR"
            or product["path"] != filename or target["productType"] != "com.apple.product-type." + kind):
        return [f"{name}: expected {kind} {filename}"]
    return []


def phase_inputs(objects: Graph, paths: dict[str, str], target: dict[str, object]) -> dict[str, list[str]]:
    result: dict[str, list[str]] = {}
    for key in sequence(target["buildPhases"]):
        phase = objects[text(key)]
        kind = text(phase["isa"])
        if kind == "PBXShellScriptBuildPhase":
            continue
        if kind not in {"PBXSourcesBuildPhase", "PBXResourcesBuildPhase", "PBXFrameworksBuildPhase", "PBXCopyFilesBuildPhase"}:
            raise ValueError(f"{target['name']}: unknown phase {kind}")
        if kind in result:
            raise ValueError(f"{target['name']}: duplicate {kind}")
        files = references(objects, phase["files"], "PBXBuildFile")
        inputs = []
        for entry in files:
            ref = text(entry["fileRef"])
            product = kind in {"PBXFrameworksBuildPhase", "PBXCopyFilesBuildPhase"}
            if (objects[ref]["sourceTree"] == "BUILT_PRODUCTS_DIR") != product:
                raise ValueError(f"{target['name']}: wrong location for {paths[ref]}")
            inputs.append(paths[ref])
        if kind == "PBXCopyFilesBuildPhase":
            folder = text(phase["dstSubfolderSpec"])
            destination = text(phase["dstPath"])
            inputs = [f"{path} at {folder}/{destination}" for path in inputs]
        result[kind] = inputs
    return result


def check_edges(objects: Graph) -> list[str]:
    try:
        project, = [key for key, row in objects.items() if row["isa"] == "PBXProject"]
        targets = references(objects, objects[project]["targets"], "PBXNativeTarget")
        names = [text(target["name"]) for target in targets]
        errors = mismatch("Project", "target", names, set(PRODUCTS))
        errors.extend(mismatch("Project", "definition", [text(row["name"]) for row in objects.values()
                                                          if row["isa"] == "PBXNativeTarget"], set(PRODUCTS)))
        for target in targets:
            name = text(target["name"])
            if name in PRODUCTS:
                errors.extend(product_errors(objects, target))
                errors.extend(mismatch(name, "dependency", dependency_names(objects, project, target),
                                       DEPENDENCIES.get(name, set())))
        return errors
    except (KeyError, ValueError) as error:
        return [f"Invalid target reference: {error}"]


def check_inputs(objects: Graph, sources: dict[str, set[str]]) -> list[str]:
    try:
        project, = [row for row in objects.values() if row["isa"] == "PBXProject"]
        paths = file_paths(objects, text(project["mainGroup"]))
        errors = []
        for target in references(objects, project["targets"], "PBXNativeTarget"):
            name = text(target["name"])
            phases = phase_inputs(objects, paths, target)
            links = {PRODUCTS[lib][0] for lib in LIBRARIES} if name in {"DeskMote", "DeskMoteTests"} else set()
            copies: set[str] = set()
            if name in EMBEDS:
                product, folder, path = EMBEDS[name]
                copies.add(f"{product} at {folder}/{path}")
            errors.extend(mismatch(name, "source", phases.get("PBXSourcesBuildPhase", []), sources[name]))
            errors.extend(mismatch(name, "resource", phases.get("PBXResourcesBuildPhase", []), RESOURCES.get(name, set())))
            errors.extend(mismatch(name, "link", phases.get("PBXFrameworksBuildPhase", []), links))
            errors.extend(mismatch(name, "embed", phases.get("PBXCopyFilesBuildPhase", []), copies))
        return errors
    except (KeyError, ValueError) as error:
        return [f"Invalid build input: {error}"]


def isolated_sources(root: Path, inputs: set[Path]) -> set[Path]:
    excluded = {root / path for path in COMPOSITION}
    if not excluded <= inputs:
        raise ValueError(f"Missing composition files: {sorted(excluded - inputs)}")
    return inputs - excluded


def typecheck_host(files: set[Path], sdk: Path, flags: tuple[str, ...]) -> list[str]:
    if not files or not sdk.is_dir():
        raise ValueError("Host type checking requires Swift sources and a macOS SDK")
    env = {key: os.environ[key] for key in ("DEVELOPER_DIR", "HOME", "TMPDIR") if key in os.environ}
    env["PATH"] = "/usr/bin:/bin"
    with tempfile.TemporaryDirectory() as directory:
        command = ["/usr/bin/xcrun", "swiftc", "-typecheck", "-parse-as-library", "-module-name", "DeskMoteHost",
                   "-sdk", str(sdk), "-target", "arm64-apple-macos27.0", "-module-cache-path", directory,
                   *flags, *map(str, sorted(files))]
        result = subprocess.run(command, cwd=directory, env=env, capture_output=True, text=True)
    diagnostics = (result.stdout + result.stderr).splitlines()
    if result.returncode:
        diagnostics.append(f"Isolated desktop compilation failed ({result.returncode})")
    return diagnostics
