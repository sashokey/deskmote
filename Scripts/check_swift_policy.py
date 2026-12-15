import json
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys


ROOT = Path(__file__).resolve().parents[1]
LANGUAGE = "SWIFT_VERSION"
WARNINGS = "SWIFT_TREAT_WARNINGS_AS_ERRORS"
REQUIRED = {
    LANGUAGE: {"6", "6.0"},
    WARNINGS: {"YES"},
    "SWIFT_STRICT_MEMORY_SAFETY": {"YES"},
    "SWIFT_STRICT_CONCURRENCY": {"complete"},
}
VARIANTS = ("full", "base", "no_finder")
DRIVER_FLAGS = ("-swift-version", "6", "-strict-concurrency=complete", "-strict-memory-safety", "-warnings-as-errors")
SETTINGS = {
    **REQUIRED,
    "SWIFT_SUPPRESS_WARNINGS": {"NO"},
    "SWIFT_WARNINGS_AS_WARNINGS_GROUPS": {""},
}
ASSIGNMENT = re.compile(
    r"\b(" + "|".join(SETTINGS) + r")(?:\[[^\]\n]+\])*[ \t]*[+?]?=[ \t]*"
    r"""("[^"\n]*"|'[^'\n]*'|[^\s;'"]*)"""
)
FORBIDDEN = re.compile(
    r"-(?:suppress-warnings|no-warnings-as-errors|Wwarning|Wignore|disable-availability-checking|disable-strict-memory-safety)\b"
    r"|-strict-concurrency\b(?![=]complete(?:\s|$|\)))|-strict-memory-safety[:=]\S+"
    r"|-swift-version(?:\s+|=)(?!6\b)\S+"
)


def project_files(root, suffix):
    for directory, children, files in os.walk(root):
        if Path(directory) == root:
            children[:] = sorted(set(children) - {".git", ".build", "build", "dist", "DerivedData"})
        for name in sorted(files):
            if name.endswith(suffix):
                yield Path(directory) / name


def check_flags(text, location):
    errors = [f"{location}: forbidden option {m.group()}" for m in FORBIDDEN.finditer(text)]
    for name, value in ASSIGNMENT.findall(text):
        value = value.strip("'\"").strip()
        if value not in SETTINGS[name]:
            errors.append(f"{location}: forbidden {name}={value}")
    return errors


def project_objects(root):
    path = root / "DeskMote.xcodeproj/project.pbxproj"
    graph = json.loads(subprocess.check_output(["/usr/bin/plutil", "-convert", "json", "-o", "-", path]))
    return graph["objects"]


def check_settings(settings, location, require_defaults):
    errors = []
    if require_defaults:
        for key in REQUIRED.keys() - settings.keys():
            errors.append(f"{location}: missing {key}")
    for key, value in settings.items():
        name = key.split("[")[0]
        if isinstance(value, list):
            value = " ".join(value)
        if name in SETTINGS and str(value).strip() not in SETTINGS[name]:
            errors.append(f"{location}: forbidden {key}={value}")
        if name == "OTHER_SWIFT_FLAGS":
            errors.extend(check_flags(value, location))
    return errors


def configurations(objects):
    for owner in objects.values():
        if owner["isa"] in ("PBXProject", "PBXNativeTarget"):
            for identifier in objects[owner["buildConfigurationList"]]["buildConfigurations"]:
                yield owner, objects[identifier]


def check_project(root):
    objects = project_objects(root)
    errors = []
    for owner, config in configurations(objects):
        location = f"{owner.get('name', 'Project')} {config['name']}"
        errors.extend(check_settings(config["buildSettings"], location, owner["isa"] == "PBXProject"))
    for obj in objects.values():
        if obj["isa"] == "PBXBuildFile":
            errors.extend(check_flags(str(obj.get("settings", {})), "per-file flags"))
    for config in project_files(root, ".xcconfig"):
        text = re.sub(r"//.*", "", config.read_text().replace("\\\n", " "))
        errors.extend(check_flags(text, config.relative_to(root)))
    return errors


def check_effective_settings(records, targets, configuration, variant):
    errors = []
    seen = set()
    for settings in records:
        target = settings["TARGET_NAME"]
        if settings["CONFIGURATION"] != configuration:
            errors.append(f"{target}: missing configuration {configuration}")
        if settings.get("DESKMOTE_VARIANT") != variant:
            errors.append(f"{target} {configuration}: expected DESKMOTE_VARIANT={variant}")
        seen.add(target)
        errors.extend(check_settings(settings, f"{target} {configuration}", True))
    for target in targets - seen:
        errors.append(f"{target} {configuration}: no resolved build settings")
    return errors


def check_xcode(root):
    objects = project_objects(root)
    targets = {obj["name"] for obj in objects.values() if obj["isa"] == "PBXNativeTarget"}
    names = {config["name"] for owner, config in configurations(objects)}
    errors = []
    for name in sorted(names):
        command = ["xcodebuild", "-project", "DeskMote.xcodeproj", "-alltargets", "-configuration", name,
                   "-disableAutomaticPackageResolution", "-skipPackageUpdates", "-showBuildSettings", "-json"]
        for variant in VARIANTS:
            output = subprocess.check_output([*command, f"DESKMOTE_VARIANT={variant}"], cwd=root)
            records = [result["buildSettings"] for result in json.loads(output)]
            errors.extend(check_effective_settings(records, targets, name, variant))
    return errors


def check_scripts(root):
    errors = []
    for script in project_files(root, ".sh"):
        text = script.read_text().replace("\\\n", " ")
        for line in text.splitlines():
            if line.lstrip().startswith("#"):
                continue
            command = line.replace('"', "").replace("'", "")
            location = script.relative_to(root)
            arguments = "\n".join(shlex.split(line, comments=True)) if "SWIFT_" in line else command
            errors.extend(check_flags(arguments, location))
            for call in re.finditer(r"(?:\bswiftc\b|(?:^|[\s;(=/])swift(?=\s+-))([^;|&)]*)", command):
                flags = call[1].split()
                if not re.search(r"-swift-version\s+6(?:\s|$)", call[1]) or not set(DRIVER_FLAGS) <= set(flags):
                    errors.append(f"{location}: Swift requires {' '.join(DRIVER_FLAGS)}")
    return errors


def check_sources(root):
    compiler = Path(subprocess.check_output(["xcrun", "--find", "swift"], text=True).strip())
    host = compiler.parents[1] / "lib/swift/host"
    files = [path.relative_to(root) for path in project_files(root, ".swift")]
    command = [compiler, *DRIVER_FLAGS, "-I", host, "-L", host,
               ROOT / "Scripts/SwiftExceptions.swift", *files]
    return subprocess.check_output(command, cwd=root, text=True).splitlines()


def main():
    try:
        if sys.argv[1:] == ["--xcode-phase"]:
            location = f"{os.environ['TARGET_NAME']} {os.environ['CONFIGURATION']}"
            errors = check_settings(os.environ, location, True)
        else:
            errors = check_xcode(ROOT)
        if not errors:
            errors = check_project(ROOT) + check_scripts(ROOT) + check_sources(ROOT)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        print(f"Swift policy check failed: {error}", file=sys.stderr)
        return 1
    for error in errors:
        print(error, file=sys.stderr)
    return int(bool(errors))


if __name__ == "__main__":
    sys.exit(main())
