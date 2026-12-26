from __future__ import annotations

from validated_data import dictionaries, json_value, mapping, sequence, text as string_value
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
from collections.abc import Iterator, Mapping, Sequence

from check_release_inputs import PRODUCT_TARGETS
from check_static import language
from module_rules import TEST_ALIASES, check_edges, check_inputs, isolated_sources, mismatch, module_aliases, typecheck_host


ROOT = Path(__file__).resolve().parents[1]
LANGUAGE = "SWIFT_VERSION"
WARNINGS = "SWIFT_TREAT_WARNINGS_AS_ERRORS"
REQUIRED = {
    LANGUAGE: {"6", "6.0"},
    WARNINGS: {"YES"},
    "SWIFT_STRICT_MEMORY_SAFETY": {"YES"},
    "SWIFT_STRICT_CONCURRENCY": {"complete"},
}
TARGETS = PRODUCT_TARGETS | {"DeskMoteTests"}
EXPLICIT_FLAGS = ("-strict-concurrency=complete", "-require-explicit-sendable", "-enforce-exclusivity=checked",
                  "-enable-upcoming-feature", "ExistentialAny")
DRIVER_FLAGS = ("-swift-version", "6", "-strict-memory-safety", "-warnings-as-errors", *EXPLICIT_FLAGS)
FINDER_TESTS = {
    "FinderFileCreatorTests": ("FinderSync", "FileCreatorTests"),
    "FinderFileCreationIPCTests": ("FinderFileCreationServer", "FinderFileCreationIPCTests"),
}
SETTINGS = {
    **REQUIRED,
    "SWIFT_SUPPRESS_WARNINGS": {"NO"},
    "SWIFT_WARNINGS_AS_WARNINGS_GROUPS": {""},
    "SWIFT_ENFORCE_EXCLUSIVE_ACCESS": {"on"},
    "SWIFT_OPTIMIZATION_LEVEL": {"-Onone", "-O", "-Osize"},
}
ASSIGNMENT = re.compile(
    r"\b(" + "|".join(SETTINGS) + r")(?:\[[^\]\n]+\])*[ \t]*[+?]?=[ \t]*"
    r"""("[^"\n]*"|'[^'\n]*'|[^\s;'"]*)"""
)
FORBIDDEN = re.compile(
    r"-(?:suppress-warnings|no-warnings-as-errors|Wwarning|Wignore|disable-availability-checking|disable-strict-memory-safety)\b"
    r"|-strict-concurrency\b(?![=]complete(?:\s|$|\)))|-strict-memory-safety[:=]\S+"
    r"|-swift-version(?:\s+|=)(?!6\b)\S+"
    r"|-(?:Ounchecked|remove-runtime-asserts|disable-actor-data-race-checks|disable-dynamic-actor-isolation)\b"
    r"|-assert-config(?:=|\s+)(?:-Xfrontend\s+)?Unchecked\b|-enforce-exclusivity\b(?![=]checked\b)"
    r"|-enable-upcoming-feature\s+ExistentialAny:\S+"
)


def project_files(root: Path, suffix: str) -> Iterator[Path]:
    for directory, children, files in os.walk(root):
        if Path(directory) == root:
            children[:] = sorted(set(children) - {".git", ".build", "build", "dist", "DerivedData"})
        for name in sorted(files):
            if name.endswith(suffix):
                yield Path(directory) / name


def check_flags(text: str, location: str | Path) -> list[str]:
    errors = [f"{location}: forbidden option {m.group()}" for m in FORBIDDEN.finditer(text)]
    for assignment in ASSIGNMENT.finditer(text):
        name, value = string_value(assignment.group(1)), string_value(assignment.group(2))
        value = value.strip("'\"").strip()
        if value not in SETTINGS[name]:
            errors.append(f"{location}: forbidden {name}={value}")
    return errors


def missing_flags(flags: Sequence[str], required: tuple[str, ...], location: str | Path) -> list[str]:
    if set(required) <= set(flags):
        pairs = set(zip(flags, flags[1:]))
        if ("-enable-upcoming-feature", "ExistentialAny") in pairs and (
            "-swift-version" not in required or ("-swift-version", "6") in pairs
        ):
            return []
    return [f"{location}: Swift requires {' '.join(required)}"]


def project_objects(root: Path) -> dict[str, dict[str, object]]:
    path = root / "DeskMote.xcodeproj/project.pbxproj"
    graph = mapping(json_value(subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", path])))
    return dictionaries(graph["objects"])


def check_settings(settings: Mapping[str, object], location: str, require_defaults: bool) -> list[str]:
    errors = []
    if require_defaults:
        for key in REQUIRED.keys() - settings.keys():
            errors.append(f"{location}: missing {key}")
        if "OTHER_SWIFT_FLAGS" not in settings:
            errors.append(f"{location}: missing OTHER_SWIFT_FLAGS")
    for key, value in settings.items():
        name = key.split("[")[0]
        if name not in SETTINGS and name != "OTHER_SWIFT_FLAGS":
            continue
        option = " ".join(string_value(item) for item in sequence(value)) if isinstance(value, list) else string_value(value)
        if name in SETTINGS and option.strip() not in SETTINGS[name]:
            errors.append(f"{location}: forbidden {key}={option}")
        if name == "OTHER_SWIFT_FLAGS":
            errors.extend(check_flags(option, location))
            if require_defaults and key == name:
                errors.extend(missing_flags(shlex.split(option), EXPLICIT_FLAGS, location))
    return errors


def configurations(objects: dict[str, dict[str, object]]) -> Iterator[tuple[dict[str, object], dict[str, object]]]:
    unused = {key for key, entry in objects.items() if entry["isa"] in {"XCConfigurationList", "XCBuildConfiguration"}}
    for owner in objects.values():
        if owner["isa"] not in ("PBXProject", "PBXNativeTarget"):
            continue
        name = owner.get("name", "Project")
        key = string_value(owner.get("buildConfigurationList"))
        group = objects.get(key)
        if key not in unused or group is None or group["isa"] != "XCConfigurationList":
            raise ValueError(f"{name}: invalid configuration list {key}")
        unused.remove(key)
        ids = sequence(group.get("buildConfigurations"))
        if group.get("defaultConfigurationName") != "Release" or len(ids) != 1:
            raise ValueError(f"{name}: expected one Release configuration")
        identity = string_value(ids[0])
        entry = objects.get(identity)
        if identity not in unused or entry is None or entry["isa"] != "XCBuildConfiguration":
            raise ValueError(f"{name}: invalid configuration reference {identity}")
        unused.remove(identity)
        if entry.get("name") != "Release":
            raise ValueError(f"{name}: expected Release configuration")
        yield owner, entry
    if unused:
        raise ValueError(f"Unreferenced configuration objects: {sorted(unused)}")


def check_project(root: Path) -> list[str]:
    objects = project_objects(root)
    errors = check_edges(objects)
    if not errors:
        sources = {name: {str(path.relative_to(ROOT)) for path in expected_sources(name)} for name in TARGETS}
        errors.extend(check_inputs(objects, sources))
    try:
        for owner, config in configurations(objects):
            location = f"{owner.get('name', 'Project')} Release"
            errors.extend(check_settings(mapping(config["buildSettings"]), location, owner["isa"] == "PBXProject"))
    except ValueError as error:
        errors.append(f"Invalid configuration: {error}")
    for obj in objects.values():
        if obj["isa"] == "PBXBuildFile":
            errors.extend(check_flags(str(obj.get("settings", {})), "per-file flags"))
    for path in project_files(root, ".xcconfig"):
        text = re.sub(r"//.*", "", path.read_text().replace("\\\n", " "))
        errors.extend(check_flags(text, path.relative_to(root)))
    return errors


def check_effective_settings(records: Sequence[Mapping[str, object]], targets: set[str]) -> list[str]:
    errors = []
    seen = set()
    for settings in records:
        target = string_value(settings["TARGET_NAME"])
        if settings.get("CONFIGURATION") != "Release":
            errors.append(f"{target}: missing configuration Release")
        if target in seen:
            errors.append(f"{target}: duplicate resolved settings")
        if target not in targets:
            errors.append(f"{target}: unexpected target")
        seen.add(target)
        errors.extend(check_settings(settings, f"{target} Release", True))
    for target in targets - seen:
        errors.append(f"{target} Release: no resolved build settings")
    return errors


def check_xcode(root: Path) -> list[str]:
    targets = [part for name in sorted(TARGETS) for part in ("-target", name)]
    command = ["xcodebuild", "-project", "DeskMote.xcodeproj", *targets, "-configuration", "Release",
               "-disableAutomaticPackageResolution", "-skipPackageUpdates", "-showBuildSettings", "-json"]
    output = subprocess.check_output(command, cwd=root)
    records = [mapping(mapping(row)["buildSettings"]) for row in sequence(json_value(output))]
    return check_effective_settings(records, TARGETS)


def check_scripts(root: Path) -> list[str]:
    errors = []
    for script in project_files(root, ""):
        if language(script) != "bash":
            continue
        text = script.read_text().replace("\\\n", " ")
        for line in text.splitlines():
            if line.lstrip().startswith("#"):
                continue
            command = line.strip().replace('"', "").replace("'", "")
            location = script.relative_to(root)
            arguments = "\n".join(shlex.split(line, comments=True)) if "SWIFT_" in line else command
            errors.extend(check_flags(arguments, location))
            for call in re.finditer(r"(?:\bswiftc\b|(?:^|[;(&|]\s*|/|\bxcrun\s+|\bexec\s+)swift(?=\s))([^;|&)]*)", command):
                flags = string_value(call.group(1)).split()
                errors.extend(missing_flags(flags, DRIVER_FLAGS, location))
    return errors


NATIVE_BINDINGS = {
    ("Modules/Apps/AppsPopup.swift", "localMonitor", "Any?"):
        "let localMonitor = NSEvent.addLocalMonitorForEvents(matching: Self.outsideClickMask) { event in",
    ("Modules/Apps/AppsPopup.swift", "globalMonitor", "Any?"):
        "let globalMonitor = NSEvent.addGlobalMonitorForEvents(matching: Self.outsideClickMask) { event in",
    ("Modules/Apps/AppsPopup.swift", "localMonitor", "Any"):
        "if let localMonitor { NSEvent.removeMonitor(localMonitor) }",
    ("Modules/Apps/AppsPopup.swift", "globalMonitor", "Any"):
        "if let globalMonitor { NSEvent.removeMonitor(globalMonitor) }",
    ("Tests/Unit/PresenterCrossDisplayRegressionTests.swift", "objectValue", "Any?"):
        "override var objectValue: Any? {",
    ("Tests/Unit/TaskbarRendererTests.swift", "draggingSource", "Any?"):
        "var draggingSource: Any? { nil }",
}
DECLARATION = re.compile(rb'\((?:pattern_binding_decl|if_stmt) .*?range=\[.+?\.swift:(\d+):\d+ ')
CLOSURE = re.compile(r'\(closure_expr type="([^"]*\bAny\b[^"]*)"')
BINDING = re.compile(r'\(pattern_named type="([^"]*\bAny\b[^"]*)" "([^"]+)"')
SOURCE = re.compile(r'^\(source_file "([^"]+)"')
SYSTEM_REFERENCES = {
    "AppKit.(file).NSSound.beep()": "NSSound.beep",
    "AppKit.(file).NSWorkspace.shared": "NSWorkspace.shared",
    "Foundation.(file).UserDefaults.standard": "UserDefaults.standard",
}
TEST_DEFAULTS = {
    ("FinderSync", "init"): "signalFailure",
    ("StripOrderStore", "init"): "defaults",
    ("SettingsCoordinator", "init"): "defaults",
    ("PanelCoordinator", "setupDockPanel"): "makeDockPanel",
    ("TaskbarScreenOrchestrator", "init"): "startCoordinator",
}
REFERENCE = re.compile(r' decl="([^"@]+)')
DEFAULT_OWNER = re.compile(r' default_args_owner="[^"]+?\.\(file\)\.(\w+)(?: extension)?\.(\w+)\(([^)]*)\)[^"]*" param=(\d+)')
USE_LOCATION = re.compile(r' location=.+?\.swift:(\d+):(\d+) ')
SCREEN_INIT = re.compile(rb' decl="[^"]+\.\(file\)\.TaskbarScreenOrchestrator\.init\(')


def use_location(path: str, raw: bytes) -> str:
    use = USE_LOCATION.search(raw.decode())
    return f"{path}:{use[1]}:{use[2]}" if use else path


class ScreenConstruction:
    def __init__(self, path: str, declaration: bytes) -> None:
        self.location = use_location(path, declaration)
        self.argument_prefix: bytes | None = None
        self.label = b""
        self.value_nodes: list[bytes] = []
        self.disabled = False
        self.missing: list[str] = []

    def inspect(self, raw: bytes) -> bool:
        if self.argument_prefix is None:
            if b"(argument_list labels=" in raw and b"windowAdjustmentEnabled:" in raw:
                depth = len(raw) - len(raw.lstrip()) + 2
                self.argument_prefix = b" " * depth + b'(argument label="'
            return False
        if raw.startswith(self.argument_prefix):
            self.label = raw[len(self.argument_prefix):].partition(b'"')[0]
            self.value_nodes.clear()
            return False
        label = self.label
        if label == b"windowAdjustmentEnabled":
            self.disabled = b"(boolean_literal_expr " in raw and b" value=false " in raw
        elif label in (b"windowPoller", b"makeHeightFallback"):
            self.value_nodes.append(raw.lstrip())
            if self.value_nodes[0].startswith(b"(call_expr ") and len(self.value_nodes) < 3:
                return False
            if not self.has_value():
                self.missing.append(label.decode())
        self.label = b""
        return label == b"makeHeightFallback"

    def has_value(self) -> bool:
        nodes = self.value_nodes
        return nodes[0].startswith(b"(inject_into_optional ") or (
            len(nodes) == 3 and nodes[1].startswith(b"(dot_syntax_call_expr ")
            and b' decl="Swift.(file).Optional.some ' in nodes[2]
        )


def resolved_test_effect(raw: bytes) -> str | None:
    if b"default_argument_expr " in raw:
        owner = DEFAULT_OWNER.search(raw.decode())
        if owner is None:
            return None
        name, method = string_value(owner[1]), string_value(owner[2])
        dependency = TEST_DEFAULTS.get((name, method))
        if dependency is None:
            return None
        labels = string_value(owner[3]).split(":")
        index = int(string_value(owner[4]))
        if index >= len(labels) or not labels[index]:
            raise ValueError(f"Unknown default argument for {name}.{method}")
        return f"{name}.{dependency}" if labels[index] == dependency else None
    if b"declref_expr " not in raw and b"member_ref_expr " not in raw:
        return None
    if b"NSSound" not in raw and b"NSWorkspace" not in raw and b"UserDefaults" not in raw and b"FinderSync" not in raw:
        return None
    reference = REFERENCE.search(raw.decode())
    if reference is None:
        return None
    symbol = string_value(reference[1]).replace(" extension.", ".")
    if symbol.endswith(".(file).FinderSync.init()"):
        return "FinderSync.init()"
    return SYSTEM_REFERENCES.get(symbol)


def check_inferred_types(arguments: Sequence[str]) -> list[str]:
    errors: list[str] = []
    effects: set[str] = set()
    screens: list[ScreenConstruction] = []
    remaining = dict(NATIVE_BINDINGS)
    line_number = 0
    lines: list[str] = []
    path = ""
    seen: set[Path] = set()
    command = ["xcrun", "swiftc", *DRIVER_FLAGS, "-dump-ast", "-j4", *arguments]
    with subprocess.Popen(command, stdout=subprocess.PIPE, stderr=subprocess.STDOUT) as process:
        assert process.stdout is not None
        for raw in process.stdout:
            if path.startswith("Tests/"):
                if screens and screens[-1].inspect(raw):
                    screen = screens.pop()
                    if not screen.disabled:
                        effects.update(f"{screen.location}: isolate TaskbarScreenOrchestrator.{name}" for name in screen.missing)
                if b"TaskbarScreenOrchestrator.init(" in raw and b"function_ref=single apply" in raw and SCREEN_INIT.search(raw):
                    screens.append(ScreenConstruction(path, raw))
                if effect := resolved_test_effect(raw):
                    effects.add(f"{use_location(path, raw)}: isolate {effect}")
            if raw.startswith(b"(source_file "):
                match = SOURCE.match(raw.decode())
                if match is None:
                    raise ValueError("Unrecognized Swift source record")
                source = Path(string_value(match.group(1))).resolve()
                seen.add(source)
                path = str(source.relative_to(ROOT)) if source.is_relative_to(ROOT) else str(source)
                line_number = 0
                lines = source.read_text().splitlines() if any(key[0] == path for key in remaining) else []
            elif lines and (b"(pattern_binding_decl " in raw or b"(if_stmt " in raw):
                declaration = DECLARATION.search(raw)
                line_number = int(declaration.group(1)) if declaration else 0
            elif b"(closure_expr type=" in raw and b"Any" in raw:
                closure = CLOSURE.search(raw.decode())
                if closure:
                    errors.append(f"{path}: closure has erased type {closure.group(1)}")
            elif b"(pattern_named type=" in raw and b"Any" in raw:
                binding = BINDING.search(raw.decode())
                if binding:
                    kind = string_value(binding.group(1))
                    name = string_value(binding.group(2))
                    key = (path, name, kind)
                    if 0 < line_number <= len(lines) and remaining.get(key) == lines[line_number - 1].strip():
                        del remaining[key]
                    else:
                        errors.append(f"{path}: {name} has erased type {kind}")
            elif b": error:" in raw or raw.startswith((b"error:", b"warning:")):
                errors.append(raw.decode().strip())
        if process.wait():
            errors.append(f"Swift type inspection failed for {path or 'module'}")
    inputs = {Path(arg).resolve() for arg in arguments if arg.endswith(".swift")}
    if not inputs or inputs != seen:
        errors.append(f"Swift did not inspect the expected source files: {sorted(inputs ^ seen)}")
    errors.extend(f"{screen.location}: incomplete screen arguments" for screen in screens)
    return errors + sorted(effects)


def inspection_arguments(flags: list[str]) -> list[str]:
    arguments: list[str] = []
    for flag in flags:
        if flag.startswith("@") and not flag.endswith(".SwiftFileList"):
            raise ValueError(f"uninspected Swift response file {flag}")
        if flag == "-filelist" or flag.startswith("-filelist="):
            raise ValueError(f"uninspected Swift input option {flag}")
    tokens = iter(flags)
    for token in tokens:
        if token in {"-module-name", "-module-alias", "-sdk", "-target", "-I", "-F", "-Isystem", "-plugin-path",
                     "-enable-experimental-feature", "-D"}:
            arguments.extend((token, next(tokens)))
        elif token in {"-Xcc", "-Xfrontend"}:
            next(tokens)
        elif token in {"-enable-testing", "-parse-as-library"} or token.startswith("-D"):
            arguments.append(token)
        elif token.startswith("@") and token.endswith(".SwiftFileList"):
            sources = Path(token[1:]).read_text().splitlines()
            if not all(path.endswith(".swift") and Path(path).is_absolute() for path in sources):
                raise ValueError(f"uninspected entry in {token}")
            arguments.extend(sources)
        elif token.endswith(".swift"):
            arguments.append(token)
    return arguments


def expected_sources(name: str) -> set[Path]:
    if name in {"DeskMote", "DeskMoteTests"}:
        directories = ["App", "Core", "Platform", "UI"]
        if name == "DeskMoteTests":
            directories.extend(["Tests/Unit", "Tests/ReplaySupport"])
        excluded = ({"DeskMoteApp.swift"} if name == "DeskMoteTests" else
                    {"WindowIdentityResolver.swift", "ApplicationWindowIdentityRules.swift",
                     "ObservationMergeRules.swift", "WindowDecisions.swift"})
        return {path for directory in directories for path in (ROOT / directory).rglob("*.swift")
                if path.name not in excluded}
    if name in {"DeskMoteFinderService", "DeskMoteFinder"}:
        files = ({"FileCreator", "FinderFileCreationIPC", "FinderFileCreationServer", "FinderFileCreationServiceMain"}
                 if name == "DeskMoteFinderService" else {"FinderSync", "FinderFileCreationIPC"})
        return {ROOT / "Extensions/FinderFileCreator" / f"{file}.swift" for file in files}
    if name == "DeskMoteApps":
        return set((ROOT / "Modules/Apps").rglob("*.swift")) | {ROOT / "UI/ViewHierarchy.swift", ROOT / "UI/ButtonPress.swift"}
    return set((ROOT / "Modules" / name).rglob("*.swift"))


def generated_asset_source(log: Path, flags: list[str]) -> Path | None:
    lists = [Path(flag[1:]).resolve() for flag in flags if flag.startswith("@") and flag.endswith(".SwiftFileList")]
    if len(lists) != 1:
        return None
    directory = log.parent.resolve()
    for root in (directory, directory / "DerivedData"):
        target = root / "Build/Intermediates.noindex/DeskMote.build/Release/DeskMote.build"
        if lists[0] == target / "Objects-normal/arm64/DeskMote.SwiftFileList":
            return target / "DerivedSources/GeneratedAssetSymbols.swift"
    return None


def check_membership(name: str, arguments: list[str], generated: Path | None = None) -> list[str]:
    files = [Path(arg).resolve() for arg in arguments if arg.endswith(".swift")]
    inputs = set(files)
    expected = expected_sources(name)
    extra = inputs - expected
    if name == "DeskMote" and generated is not None:
        extra.discard(generated)
    errors = [f"{name}: missing source {path.relative_to(ROOT)}" for path in sorted(expected - inputs)]
    errors.extend(f"{name}: unexpected source {path}" for path in sorted(extra))
    if len(files) != len(inputs):
        errors.append(f"{name}: duplicate Swift input")
    return errors


def check_target_flags(name: str, flags: list[str]) -> list[str]:
    tests = name == "DeskMoteTests"
    errors = mismatch(name, "module alias", module_aliases(flags), TEST_ALIASES if tests else set())
    if any(flag.startswith("-module-alias=") for flag in flags):
        errors.append(f"{name}: uninspected module alias")
    defines = {token[2:] for token in flags if token.startswith("-D") and token != "-D"}
    defines.update(value for flag, value in zip(flags, flags[1:]) if flag == "-D")
    if tests:
        if "DESKMOTE_TEST" not in defines:
            errors.append(f"{name}: test bundle has no test conditions")
        return errors
    forbidden = {"-enable-testing", "-profile-generate", "-profile-coverage-mapping"} & set(flags)
    forbidden.update(defines & {"DEBUG", "DESKMOTE_TEST", "DESKMOTE_APPS_TEST_HOOKS"})
    if forbidden:
        errors.append(f"{name}: unexpected production flags {sorted(forbidden)}")
    return errors


def check_build_log(log: Path, expected: set[str]) -> list[str]:
    errors: list[str] = []
    seen: set[str] = set()
    for line in log.read_text().splitlines():
        if re.search(r"(?:^|: )warning: ", line.lstrip()):
            errors.append(line.strip())
        if not line.lstrip().startswith("builtin-SwiftDriver -- "):
            continue
        flags = shlex.split(line)[3:]
        name = flags[flags.index("-module-name") + 1]
        seen.add(name)
        errors.extend(check_flags(" ".join(flags), name))
        errors.extend(missing_flags(flags, DRIVER_FLAGS, name))
        errors.extend(check_target_flags(name, flags))
        if not errors:
            try:
                arguments = inspection_arguments(flags)
            except ValueError as error:
                errors.append(f"{name}: {error}")
                continue
            errors.extend(check_membership(name, arguments, generated_asset_source(log, flags)))
            if not errors:
                errors.extend(check_inferred_types(arguments))
    if seen != expected:
        errors.append(f"Unexpected Swift target coverage: {sorted(seen ^ expected)}")
    return errors


def check_build(arguments: list[str]) -> list[str]:
    log, action = arguments
    if action not in {"build", "test"}:
        raise ValueError(f"Unexpected build action: {action}")
    return check_build_log(Path(log), TARGETS if action == "test" else PRODUCT_TARGETS)


def check_sources(root: Path, inventory: Path | None = None) -> list[str]:
    compiler = Path(subprocess.check_output(["xcrun", "--find", "swift"], text=True).strip())
    host = compiler.parents[1] / "lib/swift/host"
    files = [path.relative_to(root) for path in project_files(root, ".swift")]
    options = ["--complete"] if root == ROOT else []
    if inventory is not None:
        options.extend(["--inventory", str(inventory)])
    flags = list(DRIVER_FLAGS)
    flags.insert(flags.index("-require-explicit-sendable"), "-Xfrontend")
    command = [str(compiler), *flags, "-I", str(host), "-L", str(host),
               str(ROOT / "Scripts/SwiftExceptions.swift"), *options, *map(str, files)]
    return subprocess.check_output(command, cwd=root, text=True).splitlines()


def check_direct(name: str, flags: list[str]) -> list[str]:
    errors = check_flags(" ".join(flags), name) + missing_flags(flags, DRIVER_FLAGS, name)
    extra, suite = FINDER_TESTS[name]
    sources = {ROOT / "Extensions/FinderFileCreator" / f"{file}.swift"
               for file in ("FileCreator", "FinderFileCreationIPC", extra)}
    sources.add(ROOT / "Tests/FinderFileCreator" / f"{suite}.swift")
    arguments = inspection_arguments(flags)
    actual = {Path(arg).resolve() for arg in arguments if arg.endswith(".swift")}
    if actual != sources:
        errors.append(f"{name}: unexpected Finder test inputs: {sorted(actual ^ sources)}")
    return errors or check_inferred_types(arguments)


def check_test_isolation() -> list[str]:
    if os.environ["TARGET_NAME"] != "DeskMoteTests" or os.environ["CONFIGURATION"] != "Release":
        return ["Test isolation requires the Release test bundle"]
    platform = Path(os.environ["PLATFORM_DIR"]) / "Developer"
    modules = Path(os.environ["DERIVED_FILE_DIR"]) / "PrivateModules"
    conditions = shlex.split(os.environ["SWIFT_ACTIVE_COMPILATION_CONDITIONS"])
    flags = shlex.split(os.environ["OTHER_SWIFT_FLAGS"])
    arguments = ["-module-name", "DeskMoteTests", "-sdk", os.environ["SDKROOT"],
                 "-target", "arm64-apple-macos" + os.environ["MACOSX_DEPLOYMENT_TARGET"],
                 "-I", str(modules), "-Isystem", str(platform / "usr/lib"),
                 "-F", str(platform / "Library/Frameworks"), *inspection_arguments(flags),
                 *("-D" + condition for condition in conditions)]
    errors = check_target_flags("DeskMoteTests", arguments)
    if errors:
        return errors
    return check_inferred_types([*arguments, *map(str, sorted(expected_sources("DeskMoteTests")))])


def inspect_sources() -> list[str]:
    try:
        if sys.argv[1:] == ["--test-isolation"]:
            return check_test_isolation()
        if sys.argv[1:2] == ["--build-log"]:
            return check_build(sys.argv[2:])
        if sys.argv[1:2] == ["--direct"]:
            return check_direct(sys.argv[2], sys.argv[3:])
        if sys.argv[1:] in (["--xcode-phase"], ["--target-settings"]):
            location = f"{os.environ['TARGET_NAME']} {os.environ['CONFIGURATION']}"
            errors = check_settings(os.environ, location, True)
            if os.environ["CONFIGURATION"] != "Release":
                errors.append(f"{location}: expected Release")
            if sys.argv[1] == "--target-settings":
                return errors
            if not errors:
                subprocess.run([sys.executable, "-Werror", "-B", ROOT / "Scripts/check_static.py"], check=True)
        else:
            errors = check_xcode(ROOT)
            swift = Path(subprocess.check_output(["xcrun", "--find", "swift"], text=True).strip())
            host = str(swift.parents[1] / "lib/swift/host")
            errors.extend(check_inferred_types(["-I", host, "-L", host, str(ROOT / "Scripts/SwiftExceptions.swift")]))
            if not errors:
                sdk = Path(subprocess.check_output(["xcrun", "--sdk", "macosx", "--show-sdk-path"], text=True).strip())
                files = isolated_sources(ROOT, expected_sources("DeskMote"))
                errors.extend(typecheck_host(files, sdk, DRIVER_FLAGS))
        if not errors:
            inventory = Path(sys.argv[2]) if sys.argv[1:2] == ["--inventory"] else None
            errors = check_project(ROOT) + check_scripts(ROOT) + check_sources(ROOT, inventory)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Swift policy check failed: {error}", file=sys.stderr)
        return ["Swift policy inspection failed"]
    return errors


def main() -> int:
    errors = inspect_sources()
    for error in errors:
        print(error, file=sys.stderr)
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
