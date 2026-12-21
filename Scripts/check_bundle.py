from __future__ import annotations

import argparse
from validated_data import catalog_strings, mapping, plist
import re
import subprocess
from pathlib import Path

from check_release_inputs import check_executables, check_registrations

FINDER = "DeskMoteFinder.appex"
FINDER_SERVICE = "DeskMoteFinderService.xpc"
BUNDLE_ID = "io.github.sashokey.deskmote"
VARIANTS = {
    "full": {FINDER},
    "base": set(),
    "no-finder": set(),
}
EXTENSIONS = {
    FINDER: ("finder-sync", "com.apple.FinderSync", {
        "com.apple.security.app-sandbox": True,
    }),
}


def require(condition: object, message: str) -> None:
    if not condition:
        raise SystemExit(message)


def run(*arguments: str) -> bytes:
    return subprocess.run(arguments, check=True, capture_output=True).stdout


def verify_entitlements(actual: dict[str, object], expected: dict[str, bool]) -> None:
    require(actual.keys() == expected.keys() and all(actual[key] is flag for key, flag in expected.items()),
            "Unexpected entitlements or entitlement types")


def check_signature(bundle: Path, expected: dict[str, bool]) -> None:
    entitlements = run("/usr/bin/codesign", "-d", "--entitlements", "-", "--xml", str(bundle))
    actual = plist(entitlements) if entitlements else {}
    verify_entitlements(actual, expected)
    details = subprocess.run(
        ["/usr/bin/codesign", "-dv", str(bundle)], check=True, capture_output=True, text=True,
    ).stderr.splitlines()
    require("Signature=adhoc" in details, f"Expected an ad hoc signature on {bundle.name}")


def check_apps_table(app: Path, variant: str, catalog: Path | None = None) -> None:
    resources = app / "Contents/Resources"
    if variant == "base":
        require(not any(resources.glob("*.lproj/Apps.strings")) and
                not any(resources.glob("*.lproj/Apps.stringsdict")),
                "Unexpected Apps localization in Base")
        return

    if catalog is None:
        catalog = Path(__file__).resolve().parent.parent / "Modules/Apps/Resources/Apps.xcstrings"
    expected: dict[str, dict[str, str]] = {}
    for key, entry in catalog_strings(catalog).items():
        for language, translation in entry.items():
            expected.setdefault(language, {})[key] = translation
    require(bool(expected), "Empty Apps localization catalog")
    for language, entries in expected.items():
        table = resources / f"{language}.lproj/Apps.strings"
        require(table.is_file(), f"Missing Apps localization for {language}")
        actual = plist(run("/usr/bin/plutil", "-convert", "xml1", "-o", "-", str(table)))
        for key, value in entries.items():
            require(actual.get(key) == value, f"Unexpected Apps translation for {language}: {key}")


def check_bundle(app: Path, variant: str, version: str, source: str) -> None:
    require(app.name == "DeskMote.app", "Unexpected application name")
    require(re.fullmatch(r"1\.[1-9][0-9]*\.[1-9][0-9]*", version), "Expected a 1.R.B bundle version")
    executables: list[tuple[Path, str]] = []

    def check_info(bundle: Path, identifier: str, package_type: str, executable: str) -> dict[str, object]:
        info = plist((bundle / "Contents/Info.plist").read_bytes())
        require(info["CFBundleIdentifier"] == identifier, f"Unexpected identifier in {bundle.name}")
        require(info["CFBundlePackageType"] == package_type, f"Unexpected package type in {bundle.name}")
        require(
            info["CFBundleShortVersionString"] == info["CFBundleVersion"] == version,
            f"Unexpected version in {bundle.name}",
        )
        require(info["LSMinimumSystemVersion"] == "27.0", f"Unexpected deployment target in {bundle.name}")
        require(info["CFBundleExecutable"] == executable, f"Unexpected executable name in {bundle.name}")
        check_registrations(info, executable)
        binary = bundle / "Contents/MacOS" / executable
        require(run("/usr/bin/lipo", "-archs", str(binary)).strip() == b"arm64",
                f"Unexpected architecture in {bundle.name}")
        executables.append((binary, executable))
        return info

    plugins = app / "Contents/PlugIns"
    actual_extensions = {entry.name for entry in plugins.iterdir()} if plugins.exists() else set()
    if FINDER in VARIANTS[variant]:
        require(FINDER in actual_extensions, f"Missing required extension: Contents/PlugIns/{FINDER}")
    require(actual_extensions == VARIANTS[variant],
            f"Unexpected extensions in {variant}: {', '.join(sorted(actual_extensions))}")
    info = check_info(app, BUNDLE_ID, "APPL", "DeskMote")
    require(info["CFBundleName"] == info["CFBundleDisplayName"] == info["CFBundleExecutable"] == "DeskMote",
            "Unexpected application display name or executable")
    require(info["DeskMoteSourceRevision"] == source, "Unexpected source revision")
    require(info["LSUIElement"] is True and info["CFBundleIconName"] == "AppIcon", "Unexpected status app or icon setup")
    require(not any(key.startswith(("SU", "NSAppleEventsUsage")) for key in info),
            "Unexpected updater or Apple Events usage")
    for extension in sorted(actual_extensions):
        suffix, point, entitlements = EXTENSIONS[extension]
        bundle = plugins / extension
        extension_info = check_info(bundle, f"{BUNDLE_ID}.{suffix}", "XPC!", "DeskMoteFinder")
        require(mapping(extension_info["NSExtension"])["NSExtensionPointIdentifier"] == point,
                f"Unexpected extension point in {extension}")
        if extension == FINDER:
            misplaced = app / "Contents/XPCServices" / FINDER_SERVICE
            require(not misplaced.exists(), f"Misplaced XPC service: {misplaced.relative_to(app)}")
            services = bundle / "Contents/XPCServices"
            service = services / FINDER_SERVICE
            require(service.is_dir(), f"Missing nested XPC service: {service.relative_to(app)}")
            require({entry.name for entry in services.iterdir()} == {FINDER_SERVICE}, "Unexpected Finder XPC services")
            service_info = check_info(service, f"{BUNDLE_ID}.finder-sync.service", "XPC!", "DeskMoteFinderService")
            require(mapping(service_info["XPCService"])["ServiceType"] == "Application", "Unexpected Finder XPC service type")
            check_signature(service, {})
        check_signature(bundle, entitlements)
    check_apps_table(app, variant)
    check_executables(app, variant, executables, run)
    check_signature(app, {})
    run("/usr/bin/codesign", "--verify", "--deep", "--strict", str(app))
    print(f"Verified {variant} DeskMote {version} for {source}")


class Arguments(argparse.Namespace):
    app: Path
    variant: str
    version: str
    source: str


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("variant", choices=VARIANTS)
    parser.add_argument("version")
    parser.add_argument("source")
    args = parser.parse_args(namespace=Arguments())
    require(re.fullmatch(r"[0-9a-f]{40}", args.source), "Expected a full commit SHA")
    check_bundle(args.app, args.variant, args.version, args.source)


if __name__ == "__main__":
    main()
