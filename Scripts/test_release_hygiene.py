from __future__ import annotations

import os
import subprocess
import plistlib
import shutil
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import check_bundle
from validated_data import catalog_strings
from check_release_inputs import check_registrations, FULL, NESTED, VARIANT_TARGETS, audit_symbols, check_source, validate_link_map


ROOT = Path(__file__).resolve().parents[1]
VERIFIER = ROOT / "Scripts/lib/release_binary.sh"


def compile_fixture(path: Path, source: str) -> None:
    compiler = subprocess.check_output(["/usr/bin/xcrun", "--find", "clang"], text=True).strip()
    subprocess.run([compiler, "-std=c23", "-Weverything", "-Werror", "-pedantic-errors",
                    "-fbounds-safety", "-nostdinc", "-x", "c", "-c", "-o", str(path), "-"],
                   input=source.encode(), check=True, capture_output=True,
                   env={key: value for key, value in os.environ.items() if key != "CPATH"})


class ReleaseHygieneTests(unittest.TestCase):
    @staticmethod
    def compile_object(path: Path, value: int) -> None:
        compile_fixture(path, f"int fixture(void);\nint fixture(void) {{ return {value}; }}\n")

    def test_link_map_rejects_a_same_named_archive_outside_build_products(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            products = root / "Release"
            sdk = root / "Developer/Platforms/macOS/Developer/SDKs/MacOS.sdk"
            source = root / "KeyboardMonitor.o"
            link = root / "DeskMote-LinkMap-normal-arm64.txt"
            known = {"CommandShift": {source.name: source}}
            products.mkdir()
            self.compile_object(source, 1)
            subprocess.run(["/usr/bin/ar", "-rc", str(products / "libCommandShift.a"), str(source)], check=True)
            for archive in (products / "libCommandShift.a", root / "Other/libCommandShift.a"):
                link.write_text(f"# Object files:\n[  1] {archive}({source.name})\n# Sections:\n")
                if archive.parent == products:
                    self.assertSetEqual(validate_link_map(link, known, {"CommandShift"}, sdk, products), set[str](["CommandShift"]))
                else:
                    with self.assertRaisesRegex(SystemExit, "Unexpected archive member"):
                        validate_link_map(link, known, {"CommandShift"}, sdk, products)

    def test_finder_objects_stay_with_their_owner(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            sdk = root / "Developer/Platforms/macOS/Developer/SDKs/MacOS.sdk"
            host = root / "DeskMote.o"
            finder = root / "FinderSync.o"
            known = {"DeskMote": {host.name: host}, "DeskMoteFinder": {finder.name: finder}}
            link = root / "DeskMote-LinkMap-normal-arm64.txt"
            link.write_text(f"# Object files:\n[  1] {host}\n# Sections:\n")
            self.assertSetEqual(validate_link_map(link, known, {"DeskMote"}, sdk, root), set[str](["DeskMote"]))
            link.write_text(f"# Object files:\n[  1] {host}\n[  2] {finder}\n# Sections:\n")
            with self.assertRaisesRegex(SystemExit, r"Unowned linked object: .*FinderSync\.o"):
                validate_link_map(link, known, {"DeskMote"}, sdk, root)

    def test_archive_contents_must_equal_the_audited_compiler_object(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            products, foreign = root / "Release", root / "Foreign"
            products.mkdir()
            foreign.mkdir()
            source = root / "KeyboardMonitor.o"
            impostor = foreign / source.name
            self.compile_object(source, 1)
            self.compile_object(impostor, 2)
            archive = products / "libCommandShift.a"
            link = root / "DeskMote-LinkMap-normal-arm64.txt"
            link.write_text(f"# Object files:\n[  1] {archive}({source.name})\n# Sections:\n")
            sdk = root / "Developer/Platforms/macOS/Developer/SDKs/MacOS.sdk"
            known = {"CommandShift": {source.name: source}}
            subprocess.run(["/usr/bin/ar", "-rc", str(archive), str(source)], check=True)
            self.assertSetEqual(validate_link_map(link, known, {"CommandShift"}, sdk, products), set[str](["CommandShift"]))
            archive.unlink()
            subprocess.run(["/usr/bin/ar", "-rc", str(archive), str(impostor)], check=True)
            with self.assertRaisesRegex(SystemExit, "differs from its compiled object"):
                validate_link_map(link, known, {"CommandShift"}, sdk, products)

    def test_imports_follow_the_compiled_target_policy(self) -> None:
        quartz = "                 U _CGEventSourceKeyState\n"
        apps = "addGlobalMonitorForEventsMatchingMask:handler:\n"
        audit_symbols("CommandShift", quartz, "")
        audit_symbols("DeskMoteApps", "", apps)
        audit_symbols("DeskMote", quartz, apps, linked_targets={"DeskMote", "CommandShift", "DeskMoteApps"})
        for target in ("DeskMote", "DeskMoteApps", "DeskMoteFinder"):
            with self.subTest(target=target), self.assertRaisesRegex(SystemExit, "Raw input"):
                audit_symbols(target, quartz, "")
        with self.assertRaisesRegex(SystemExit, "Event monitor"):
            audit_symbols("DeskMote", "", apps)
        with self.assertRaisesRegex(SystemExit, "Input injection"):
            audit_symbols("CommandShift", "                 U _CGEventPost\n", "")
        with self.assertRaisesRegex(SystemExit, "Unexpected subprocess"):
            audit_symbols("DeskMote", "                 U _posix_spawn\n", "", linked_targets=FULL - NESTED)

    def test_registry_registers_fn_command_after_the_existing_input_modules(self) -> None:
        registry = (ROOT / "App/DesktopRuntime/DeskMoteModules.swift").read_text()
        self.assertRegex(registry, r"#if DESKMOTE_BASE \|\| DESKMOTE_TEST\s*\[\]\s*#else\s*"
                         r"\[commandShift\(\), naturalSwitch\(\), fnCommand\(\)\]")

    def test_fn_command_raw_imports_are_limited_to_the_tap_and_linked_role(self) -> None:
        self.assertIn("FnCommand", VARIANT_TARGETS["full"])
        self.assertIn("FnCommand", VARIANT_TARGETS["no-finder"])
        self.assertNotIn("FnCommand", VARIANT_TARGETS["base"])
        source = str(ROOT / "Modules/FnCommand/FnCommandTap.swift")
        quartz = "_CGEventTapCreate\n_CGEventTapEnable\n_CGEventTapIsEnabled\n_CGGetEventTapList\n"
        mutations = "_CGEventSetFlags\n_CGEventSetIntegerValueField\n"
        audit_symbols("FnCommand", quartz + mutations, "", object_source=source)
        audit_symbols("DeskMote", quartz + mutations, "", linked_targets={"DeskMote", "FnCommand"})

        for target, imports, context in (
            ("FnCommand", quartz + mutations, {"object_source": str(ROOT / "Modules/FnCommand/Other.swift")}),
            ("FnCommand", "_CGEventSourceKeyState\n", {"object_source": source}),
            ("DeskMoteApps", quartz + mutations, {"object_source": source}),
            ("DeskMote", quartz + mutations, {"linked_targets": {"DeskMote"}}),
            ("DeskMote", mutations, {"linked_targets": {"DeskMote", "CommandShift"}}),
        ):
            with self.subTest(target=target, context=context), self.assertRaisesRegex(SystemExit, "Raw input"):
                audit_symbols(target, imports, "", **context)

        for imports, message in (("_CGEventPost\n", "Input injection"), ("_os_log_impl\n", "logging")):
            with self.subTest(imports=imports), self.assertRaisesRegex(SystemExit, message):
                audit_symbols("FnCommand", quartz + imports, "", object_source=source)

    def test_left_button_import_is_limited_to_height_fallback_and_the_linked_app(self) -> None:
        source = str(ROOT / "App/DesktopRuntime/WindowHeightFallback.swift")
        left_button = "_CGEventSourceButtonState\n"
        audit_symbols("DeskMote", left_button, "", linked_targets={"DeskMote"})
        audit_symbols("DeskMote", left_button, "", object_source=source)

        for target, imports, literals, context in (
            ("DeskMote", left_button, "", {"object_source": "Other/WindowHeightFallback.swift"}),
            ("DeskMoteApps", left_button, "", {"object_source": source}),
            ("DeskMoteFinder", left_button, "", {}),
            ("DeskMote", "", left_button, {"object_source": source}),
            ("DeskMote", "_CGEventSourceButtonStateExtra\n", "", {"object_source": source}),
            ("DeskMote", left_button + "_CGEventSourceKeyState\n", "", {"linked_targets": {"DeskMote"}}),
        ):
            with self.subTest(target=target, imports=imports, context=context), self.assertRaisesRegex(SystemExit, "Raw input"):
                audit_symbols(target, imports, literals, **context)

    def test_source_accepts_exact_input_masks_and_rejects_unapproved_operations(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            names = ("Modules/Apps/AppsPopup.swift", "Modules/CommandShift/KeyboardMonitor.swift",
                     "Modules/FnCommand/FnCommandTap.swift")
            for name in names:
                destination = root / name
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes((ROOT / name).read_bytes())

            fallback = "App/DesktopRuntime/WindowHeightFallback.swift"
            (root / fallback).parent.mkdir(parents=True)
            left_button = "CGEventSource.buttonState(.combinedSessionState, button: .left)"
            default_read = (
                "         isLeftMouseButtonDown: @escaping @Sendable () -> Bool = {\n"
                f"             {left_button}\n"
                "         },\n"
            )
            (root / fallback).write_text(default_read)
            check_source(root)
            for name, token, replacement, message in (
                (names[0], "= .leftMouseDown", "= .leftMouseUp", "leftMouseDown"),
                (names[0], "matching: Self.outsideClickMask", "matching: .leftMouseUp", "Local event mask"),
                (names[1], ".tailAppendEventTap, .listenOnly", ".tailAppendEventTap, .defaultTap", "passive"),
                (names[2], "options: .defaultTap", "options: .listenOnly", "FnCommand keyboard tap"),
                (names[2], "options: .listenOnly", "options: .defaultTap", "FnCommand pointer tap"),
                (names[2], "[.flagsChanged, .keyDown, .keyUp]", "[.flagsChanged, .keyDown]", "FnCommand keyboard mask"),
                (names[2], ".scrollWheel,", ".mouseMoved,", "FnCommand pointer mask"),
                (names[2], "kind: .keyboard, location: .cgSessionEventTap", "kind: .keyboard, location: .cghidEventTap",
                 "FnCommand keyboard tap"),
                (names[2], "eventsOfInterest: registration.mask", "eventsOfInterest: 0", "FnCommand tap creation"),
                (names[2], "let previousIDs", "CGEventPost()\n        let previousIDs", "Unapproved input"),
                (fallback, default_read, default_read + "let configure = CGEvent.tapCreate\n", "Raw input"),
                (fallback, default_read, default_read + "let read = CGGetEventTapList\n", "Raw input"),
                (fallback, "button: .left", "button: .right", "Raw input"),
                (fallback, ".combinedSessionState", ".hidSystemState", "Raw input"),
                (fallback, left_button, f"{left_button}\n             {left_button}", "Raw input"),
                (fallback, default_read, f"let relocatedRead = {left_button}\n", "Raw input"),
                (fallback, default_read, default_read + "let read = CGEventSource.keyState\n", "Raw input"),
                (fallback, default_read, default_read + "typealias Source = CGEventSource\n"
                 "let otherRead = Source.buttonState(.combinedSessionState, button: .right)\n", "Raw input"),
                (fallback, default_read, default_read + "let process = Process()\n", "Unexpected subprocess"),
            ):
                path = root / name
                original = path.read_text()
                self.assertIn(token, original)
                path.write_text(original.replace(token, replacement, 1))
                with self.subTest(token=token), self.assertRaisesRegex(SystemExit, message):
                    check_source(root)
                path.write_text(original)

            (root / "App/Other.swift").write_text(default_read)
            with self.assertRaisesRegex(SystemExit, "Raw input"):
                check_source(root)

    def test_plist_flags_require_booleans_and_extension_attributes_require_a_mapping(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = self.base_app(Path(directory), LSUIElement="yes")
            with patch.object(check_bundle, "run", side_effect=self.mock_binary_read), patch.object(check_bundle, "check_signature"):
                with self.assertRaises(SystemExit):
                    check_bundle.check_bundle(app, "base", "1.8.1", "a" * 40)
        metadata = {"NSExtension": {"NSExtensionPointIdentifier": "com.apple.FinderSync",
                                    "NSExtensionPrincipalClass": "DeskMoteFinder.FinderSync",
                                    "NSExtensionAttributes": False}}
        with self.assertRaises(SystemExit):
            check_registrations(metadata, "DeskMoteFinder")
        with self.assertRaises(SystemExit):
            check_bundle.verify_entitlements({"sandbox": 1}, {"sandbox": True})

    def test_full_product_damage(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            pristine = self.full_app(root / "reference")
            self.verify_full_product(pristine)
            for defect, reason in (
                ("extension", r"Missing required extension.*DeskMoteFinder\.appex"),
                ("service", r"Missing nested XPC service.*DeskMoteFinderService\.xpc"),
                ("location", r"Misplaced XPC service.*Contents/XPCServices/DeskMoteFinderService\.xpc"),
                ("executable", "Unexpected executable layout.*Resources/ExtraTool"),
            ):
                with self.subTest(defect=defect):
                    app = shutil.copytree(pristine, root / defect / pristine.name)
                    self.damage_product(app, defect)
                    with self.assertRaisesRegex(SystemExit, reason):
                        self.verify_full_product(app)

    def damage_product(self, app: Path, defect: str) -> None:
        extension = app / "Contents/PlugIns/DeskMoteFinder.appex"
        service = extension / "Contents/XPCServices/DeskMoteFinderService.xpc"
        if defect == "extension":
            shutil.rmtree(extension)
        elif defect == "service":
            shutil.rmtree(service)
        elif defect == "location":
            folder = app / "Contents/XPCServices"
            folder.mkdir()
            service.rename(folder / service.name)
        elif defect == "executable":
            (app / "Contents/Resources/ExtraTool").write_bytes(b"\xcf\xfa\xed\xfe")
        else:
            self.fail(defect)

    def verify_full_product(self, app: Path) -> None:
        signed = subprocess.CompletedProcess(["codesign"], 0, stdout="", stderr="Signature=adhoc\n")
        with patch.object(check_bundle, "run", side_effect=self.mock_binary_read), \
                patch.object(subprocess, "run", return_value=signed):
            check_bundle.check_bundle(app, "full", "1.8.1", "a" * 40)

    def full_app(self, root: Path) -> Path:
        app = self.base_app(root)
        extension = app / "Contents/PlugIns/DeskMoteFinder.appex"
        service = extension / "Contents/XPCServices/DeskMoteFinderService.xpc"
        self.add_nested_product(extension, "finder-sync", NSExtension={
            "NSExtensionAttributes": {}, "NSExtensionPointIdentifier": "com.apple.FinderSync",
            "NSExtensionPrincipalClass": "DeskMoteFinder.FinderSync",
        })
        self.add_nested_product(service, "finder-sync.service", XPCService={"ServiceType": "Application"})
        tables: dict[str, dict[str, str]] = {}
        for key, entries in catalog_strings(ROOT / "Modules/Apps/Resources/Apps.xcstrings").items():
            for language, value in entries.items():
                tables.setdefault(language, {})[key] = value
        for language, values in tables.items():
            path = app / "Contents/Resources" / f"{language}.lproj/Apps.strings"
            path.parent.mkdir()
            path.write_bytes(plistlib.dumps(values))
        return app

    @staticmethod
    def add_nested_product(bundle: Path, suffix: str, **registration: object) -> None:
        executable = bundle / "Contents/MacOS" / bundle.stem
        executable.parent.mkdir(parents=True)
        executable.write_bytes(b"\xcf\xfa\xed\xfe")
        info = {"CFBundleIdentifier": f"io.github.sashokey.deskmote.{suffix}", "CFBundlePackageType": "XPC!",
                "CFBundleExecutable": bundle.stem, "CFBundleShortVersionString": "1.8.1", "CFBundleVersion": "1.8.1",
                "LSMinimumSystemVersion": "27.0", **registration}
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))

    def test_bundle_refuses_an_external_url_command_registration(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = self.base_app(Path(directory), CFBundleURLTypes=[{"CFBundleURLSchemes": ["deskmote-dev"]}])
            with patch.object(check_bundle, "run", side_effect=self.mock_binary_read), \
                    patch.object(check_bundle, "check_signature"):
                with self.assertRaisesRegex(SystemExit, "registration"):
                    check_bundle.check_bundle(app, "base", "1.8.1", "a" * 40)

    def test_bundle_refuses_an_unrecognized_ancillary_executable(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = self.base_app(Path(directory))
            helper = app / "Contents/Resources/UnexpectedHelper"
            helper.write_bytes(b"\xcf\xfa\xed\xfe")
            with patch.object(check_bundle, "run", side_effect=self.mock_binary_read), \
                    patch.object(check_bundle, "check_signature"):
                with self.assertRaisesRegex(SystemExit, "Unexpected executable"):
                    check_bundle.check_bundle(app, "base", "1.8.1", "a" * 40)

    def test_verified_base_app_has_only_its_main_executable(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = self.base_app(Path(directory))
            with patch.object(check_bundle, "run", side_effect=self.mock_binary_read), \
                    patch.object(check_bundle, "check_signature"):
                check_bundle.check_bundle(app, "base", "1.8.1", "a" * 40)

    def test_bundle_refuses_an_external_library(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            app = self.base_app(Path(directory))

            def external_dependency(tool: str, *args: str) -> bytes:
                if Path(tool).name == "otool" and args[0] == "-L":
                    return b"app:\n\t@rpath/libUnexpected.dylib (compatibility version 1.0.0, current version 1.0.0)\n"
                return self.mock_binary_read(tool, *args)

            with patch.object(check_bundle, "run", side_effect=external_dependency), \
                    patch.object(check_bundle, "check_signature"):
                with self.assertRaisesRegex(SystemExit, "Unexpected linked library"):
                    check_bundle.check_bundle(app, "base", "1.8.1", "a" * 40)

    @staticmethod
    def base_app(root: Path, **additional: object) -> Path:
        app = root / "DeskMote.app"
        executable = app / "Contents/MacOS/DeskMote"
        executable.parent.mkdir(parents=True)
        executable.write_bytes(b"\xcf\xfa\xed\xfe")
        resources = app / "Contents/Resources"
        resources.mkdir()
        info = {
            "CFBundleIdentifier": "io.github.sashokey.deskmote", "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.8.1", "CFBundleVersion": "1.8.1", "LSMinimumSystemVersion": "27.0",
            "CFBundleName": "DeskMote", "CFBundleDisplayName": "DeskMote", "CFBundleExecutable": "DeskMote",
            "DeskMoteSourceRevision": "a" * 40, "LSUIElement": True,
            "CFBundleIconName": "AppIcon", **additional,
        }
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        return app

    @staticmethod
    def mock_binary_read(executable: str, *args: str) -> bytes:
        if Path(executable).name == "plutil":
            return Path(args[-1]).read_bytes()
        if Path(executable).name == "codesign" and "--entitlements" in args and args[-1].endswith(".appex"):
            entitlements = {"com.apple.security.app-sandbox": True}
            return plistlib.dumps(entitlements)
        if Path(executable).name == "lipo":
            return b"arm64"
        if Path(executable).name == "otool" and args[0] == "-L":
            return b"app:\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0, current version 1356.0.0)\n"
        return b""

    def scan(self, *, imports: str = "", strings: str = "", nested: bool = False,
             isolated: bool = False) -> subprocess.CompletedProcess[str]:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            binary = root / (
                "DeskMote.app/Contents/PlugIns/DeskMoteFinder.appex/Contents/"
                "XPCServices/DeskMoteFinderService.xpc/Contents/MacOS/DeskMoteFinderService"
                if nested else "DeskMote"
            )
            binary.parent.mkdir(parents=True, exist_ok=True)
            binary.touch()
            Path(f"{binary}.imports").write_text(imports)
            Path(f"{binary}.strings").write_text(strings)
            verifier = VERIFIER
            if isolated:
                verifier = root / "Scripts/lib/release_binary.sh"
                verifier.parent.mkdir(parents=True)
                verifier.write_bytes(VERIFIER.read_bytes())
            return subprocess.run(
                ["/bin/bash", ROOT / "Scripts/fixtures/diagnostics.sh", binary], cwd=verifier.parents[2],
                capture_output=True, text=True, check=False,
            )

    def test_clean_binary_without_development_sources(self) -> None:
        result = self.scan(imports="                 U _CFRelease\n", isolated=True)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_rejects_test_entries_and_owned_journals(self) -> None:
        for marker in (
            "--deskmote-dev-test", "--deskmote-dev-fill-check", "DevTestScenario",
            "window-inventory.jsonl", "click-latency.jsonl", "hover-trace.jsonl",
            "DOCK_RECONCILE_SKIP", "io.github.sashokey.deskmote.dev.finder-sync.service",
        ):
            with self.subTest(marker=marker):
                result = self.scan(strings=marker + "\n")
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("release binary", result.stderr)

    def test_rejects_logging_imports_in_nested_executable(self) -> None:
        for symbol in ("__os_log_impl", "__os_signpost_emit_with_name_impl", "_NSLog", "_$s2os6LoggerV"):
            with self.subTest(symbol=symbol):
                result = self.scan(imports=f"                 U {symbol}\n", nested=True)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("imports logging or signpost APIs", result.stderr)
