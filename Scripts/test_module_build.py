from __future__ import annotations

import shlex
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import check_swift_policy as policy
from validated_data import mapping, sequence, text


ROOT = Path(__file__).resolve().parents[1]
MODULES = ("CommandShift", "NaturalSwitch", "FnCommand", "DeskMoteApps")


class TestModuleBuildTests(unittest.TestCase):
    def test_release_test_inputs_are_private(self) -> None:
        objects = policy.project_objects(ROOT)
        tests = next(row for row in objects.values() if row.get("name") == "DeskMoteTests"
                     and row["isa"] == "PBXNativeTarget")
        phases = [objects[text(key)] for key in sequence(tests["buildPhases"])]
        links = next(row for row in phases if row["isa"] == "PBXFrameworksBuildPhase")
        with self.subTest(check="production archives"):
            self.assertFalse(sequence(links["files"]))
        compile_steps = [p for p in phases if p.get("name") == "Compile test modules"]
        self.assertEqual(len(compile_steps), 1)
        build = compile_steps[0]
        self.assertLess(phases.index(build), next(i for i, p in enumerate(phases) if p["isa"] == "PBXSourcesBuildPhase"))
        inputs = {text(p) for p in sequence(build["inputPaths"]) if text(p).endswith(".swift")}
        expected = {"$(SRCROOT)/" + str(path.relative_to(ROOT)) for name in MODULES
                    for path in policy.expected_sources(name)}
        expected.add("$(SRCROOT)/Scripts/SwiftExceptions.swift")
        self.assertEqual(inputs, expected)
        outputs = sequence(build["outputPaths"])
        release = next(config for owner, config in policy.configurations(objects)
                       if owner == tests and config["name"] == "Release")
        settings = mapping(release["buildSettings"])
        flags = shlex.split(text(settings["OTHER_SWIFT_FLAGS"]))
        for name in MODULES:
            self.assertIn(f"{name}={name}UnderTest", flags)
            for ext in ("swiftmodule", "o"):
                self.assertIn(f"$(DERIVED_FILE_DIR)/PrivateModules/{name}UnderTest.{ext}", outputs)
        with patch.object(policy, "project_objects", return_value=objects):
            self.assertFalse(policy.check_project(ROOT))
            removed = outputs.pop()
            self.assertIn("output", str(policy.check_project(ROOT)))
            outputs.append(removed)
            settings_original = text(settings["OTHER_SWIFT_FLAGS"])
            release["buildSettings"] = {**settings, "OTHER_SWIFT_FLAGS": settings_original.replace("FnCommandUnderTest", "Other")}
            self.assertIn("alias", str(policy.check_project(ROOT)))

    def test_shipping_drivers_are_clean(self) -> None:
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory).resolve()
            source = root / "Modules/FnCommand/Policy.swift"
            source.parent.mkdir(parents=True)
            source.touch()
            response = root / "flags.resp"
            response.write_text("-enable-testing")
            command = ["builtin-SwiftDriver", "--", "swiftc", "-module-name", "FnCommand", *policy.DRIVER_FLAGS, str(source)]
            log = root / "build.log"
            with patch.object(policy, "ROOT", root), patch.object(policy, "check_inferred_types", return_value=list[str]()):
                log.write_text(shlex.join(command))
                self.assertFalse(policy.check_build_log(log, {"FnCommand"}))
                for flag in ("-enable-testing", "-D DEBUG", "-DDESKMOTE_TEST", "-D DESKMOTE_APPS_TEST_HOOKS",
                             "-profile-generate", "-profile-coverage-mapping", "-module-alias FnCommand=Other", f"@{response}"):
                    with self.subTest(flag=flag):
                        log.write_text(shlex.join(command) + " " + flag)
                        self.assertTrue(policy.check_build_log(log, {"FnCommand"}))
