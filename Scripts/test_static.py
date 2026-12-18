from __future__ import annotations

import os
from functools import cached_property
import hashlib
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest


SCRIPTS = Path(__file__).resolve().parent


class StaticCheckTests(unittest.TestCase):
    def test_analysis_installation_matches_the_recorded_release(self) -> None:
        from check_static import PYTHON, package_hash
        from validated_data import json_value, mapping, text

        manifest = SCRIPTS.parent / "dependencies.lock"
        self.assertTrue(manifest.is_file())
        pins = mapping(json_value(manifest.read_bytes()))
        locks = mapping(pins["lockfiles"])
        for filename in ("Scripts/checks.lock", "Scripts/installer.lock"):
            self.assertEqual(hashlib.sha256((SCRIPTS.parent / filename).read_bytes()).hexdigest(), locks[filename])
        analyzer = mapping(pins["mypy"])
        version = text(analyzer["version"])
        wheel = mapping(analyzer["wheel"])
        packages = (SCRIPTS / "checks.lock").read_text().splitlines()
        self.assertIn(f"mypy=={version} --hash=sha256:{text(wheel['sha256'])}", packages)
        self.assertEqual(package_hash(), pins["installed_packages_sha256"])
        actual = subprocess.check_output([PYTHON, "-I", "-B", "-Werror", "-m", "mypy", "--version"], text=True)
        self.assertEqual(actual.strip(), f"mypy {version} (compiled: yes)")

    @cached_property
    def root(self) -> Path:
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        root = Path(directory.name)
        scripts = root / "Scripts"
        (scripts / "lib").mkdir(parents=True)
        for name in ("build.sh", "test.sh", "check_static.py", "checks.lock"):
            shutil.copyfile(SCRIPTS / name, scripts / name)
        (scripts / "check_swift_policy.py").write_text("raise SystemExit(47)\n")
        (scripts / "lib/release_binary.sh").touch()
        shutil.copyfile(SCRIPTS / "fixtures/version.sh", scripts / "lib/version.sh")
        shutil.copyfile(SCRIPTS / "fixtures/xcode.sh", scripts / "lib/xcode.sh")
        probe = root / "NewTools/check.py"
        probe.parent.mkdir()
        return root

    @property
    def scripts(self) -> Path:
        return self.root / "Scripts"

    @property
    def probe(self) -> Path:
        return self.root / "NewTools/check.py"

    def invoke(self, entry: str) -> subprocess.CompletedProcess[str]:
        env = {"PATH": os.environ["PATH"], "TMPDIR": str(self.root),
               "DESKMOTE_TOOLS": os.environ.get("DESKMOTE_TOOLS", str(SCRIPTS.parent / ".build/checks"))}
        return subprocess.run(["/bin/bash", f"Scripts/{entry}.sh", "base"], cwd=self.root, env=env,
                              capture_output=True, text=True)

    def test_build_and_test_stop_on_type_erasure(self) -> None:
        probes = (
            ("from typing import no_type_check\n@no_type_check\ndef bad() -> int:\n    return 'text'", "no_type_check"),
            ("import json, typing\nx = typing.cast(str, json.loads('42'))", "cast"),
            ("import json\nx: str = json.loads('42')", "object"),
            ("from plistlib import loads as parse\nx: str = parse(b'')", "object"),
            ("from typing import Any\nx: Any = 1", "explicit-any"),
            ("def bad(x): return x", "no-untyped-def"),
            ("def bad(x: list) -> int: return 0", "type-arg"),
            ("from typing import no_type_check as bypass\n@bypass\ndef bad() -> int: return 'x'", "no_type_check"),
            ("x: int = 'bad'  # type: ignore", "ignore"),
            ("import json\nx = json.loads('42')", "object"),
            ("import missing_dependency\nx: missing_dependency.Type", "import-not-found"),
        )
        for entry in ("build", "test"):
            for code, reason in probes:
                with self.subTest(entry=entry, reason=reason):
                    self.probe.write_text(code)
                    result = self.invoke(entry)
                    self.assertNotEqual(result.returncode, 0)
                    self.assertIn(reason, result.stderr + result.stdout)

    def test_decoder_alias_cannot_hide_unchecked_assignment(self) -> None:
        self.probe.write_text("import json\ndecode = json.loads\nresult: str = decode('1')")
        result = self.invoke("test")
        self.assertIn("bind untrusted data to object", result.stderr)
        self.assertNotEqual(result.returncode, 47)

    def test_executable_tools_and_stubs_are_checked(self) -> None:
        for name in ("tool", "model.pyi"):
            with self.subTest(name=name):
                tool = self.probe.with_name(name)
                tool.write_text("#!/usr/bin/env python3\nfrom typing import Any\nname: Any\n")
                tool.chmod(0o755)
                result = self.invoke("test")
                self.assertIn("explicit-any", result.stdout + result.stderr)
                tool.write_text("#!/usr/bin/env python3\nname: str\n")

    def test_inline_interpreters_cannot_escape_source_checks(self) -> None:
        for runner in ("python3", "/bin/bash"):
            self.probe.write_text(f"import subprocess\nsubprocess.run(['{runner}', '-c', 'exit'])\n")
            result = self.invoke("test")
            self.assertIn("inline interpreter", result.stderr)

    def test_shell_suppression_is_rejected(self) -> None:
        (self.root / "driver.sh").write_text("# shellcheck disable=SC2086,SC2250\necho $1\n")
        result = self.invoke("test")
        self.assertIn("suppression", result.stderr)

    def test_catalog_and_settings_reject_malformed_external_data(self) -> None:
        from validated_data import catalog_strings, dictionaries, json_value, plist
        import plistlib
        for data in (b'{"target":false}', b'{"target":[]}', b'null'):
            with self.assertRaises(ValueError):
                dictionaries(json_value(data))
        with self.assertRaises(ValueError):
            values = ["missing fields"]
            plist(plistlib.dumps(values))
        catalog = self.root / "Example.xcstrings"
        catalog.write_text('{"strings":{"key":{"localizations":{"en":{"stringUnit":{"value":3}}}}}}')
        with self.assertRaises(ValueError):
            catalog_strings(catalog)

    def test_instance_decoders_and_alias_shadowing_cannot_erase_types(self) -> None:
        for code in (
            "import json\nresult: str = json.JSONDecoder().decode('42')",
            "from json import JSONDecoder as Decode\nreader = Decode()\nresult: str = reader.decode('42')",
            "from json import loads as parse\nresult: str = parse('42')\n"
            "def unrelated() -> str:\n    from os import getcwd as parse\n    return parse()",
        ):
            with self.subTest(code=code):
                self.probe.write_text(code)
                result = self.invoke("test")
                self.assertIn("object", result.stderr)
                self.assertNotEqual(result.returncode, 47)
        self.probe.write_text("import json\nraw: object = json.JSONDecoder().decode('42')\n"
                              "if not isinstance(raw, int): raise ValueError\nnumber: int = raw")
        self.assertEqual(self.invoke("test").returncode, 47)

    def test_same_size_and_timestamp_cannot_reuse_a_success(self) -> None:
        self.probe.write_text("answer: int = 100\n")
        os.utime(self.probe, (1000000000, 1000000000))
        self.assertEqual(self.invoke("build").returncode, 47)
        self.probe.write_text("answer: int = 'x'\n")
        os.utime(self.probe, (1000000000, 1000000000))
        result = self.invoke("build")
        self.assertIn("assignment", result.stdout + result.stderr)
        self.assertNotEqual(result.returncode, 47)

    def test_untyped_installed_package_and_decorator_are_rejected(self) -> None:
        from check_static import MYPY, PYTHON
        env = self.root / "env"
        subprocess.run([PYTHON, "-I", "-B", "-Werror", "-m", "venv", "--without-pip", env], check=True)
        library = env / "lib/python3.15/site-packages/example_dependency"
        library.mkdir()
        (library / "__init__.py").write_text("class Entry: pass\n")
        self.probe.write_text("import example_dependency\nfrom typing import Callable\n"
                              "def check(entry: example_dependency.Entry) -> None: pass\n"
                              "def decorate(f: Callable[[int], int]) -> Callable[..., int]: return f\n"
                              "@decorate\ndef example(x: int) -> int: return x\n")
        result = subprocess.run([PYTHON, "-I", "-B", "-Werror", "-m", "mypy", "--config-file=",
                                 "--no-incremental", "--cache-dir=/dev/null", "--python-executable",
                                 env / "bin/python", *MYPY, self.probe], cwd=self.root, capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("import-untyped", result.stdout)
        self.assertIn("no-any-unimported", result.stdout)
        self.assertIn("decorated function", result.stdout)

    def test_checked_object_reaches_next_build_step(self) -> None:
        self.probe.write_text("import json\nraw: object = json.loads('42')\n"
                              "if not isinstance(raw, int): raise ValueError\nnumber: int = raw")
        for entry in ("build", "test"):
            result = self.invoke(entry)
            self.assertEqual(result.returncode, 47, result.stderr + result.stdout)

    def test_prepare_rejects_an_unverified_lock_before_installing(self) -> None:
        installer = SCRIPTS / "prepare_checks.sh"
        self.assertTrue(installer.is_file())
        shutil.copyfile(installer, self.scripts / installer.name)
        (self.scripts / "checks.lock").write_text("unexpected")
        dest = self.root / "tools"
        result = subprocess.run(["/bin/bash", str(self.scripts / installer.name)], cwd=self.root,
                                env={"PATH": os.environ["PATH"], "DESKMOTE_TOOLS": str(dest)},
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checks.lock", result.stderr)
        self.assertFalse(dest.exists())

    def test_prepare_rejects_a_modified_installer_before_using_pip(self) -> None:
        installer = self.scripts / "prepare_checks.sh"
        shutil.copyfile(SCRIPTS / installer.name, installer)
        (self.scripts / "installer.lock").write_text("pip==1.0\n")
        dest = self.root / "tools"
        dest.mkdir()
        result = subprocess.run(["/bin/bash", str(installer)], cwd=self.root,
                                env={"PATH": os.environ["PATH"], "DESKMOTE_TOOLS": str(dest)},
                                capture_output=True, text=True)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("installer.lock: FAILED", result.stderr)
        self.assertIsNone(next(dest.iterdir(), None))

    def test_shell_warning_stops_build(self) -> None:
        (self.root / "driver.sh").write_text("echo $1\n")
        result = self.invoke("build")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("SC2086", result.stderr + result.stdout)

    def test_tool_pin_changes_stop_tests(self) -> None:
        (self.scripts / "checks.lock").write_text("mypy==1.0\n")
        result = self.invoke("test")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("checks.lock", result.stderr + result.stdout)

    def test_malformed_input_shapes_are_rejected(self) -> None:
        from validated_data import mapping, sequence
        for invalid in (None, 42, [1], {2: "value"}):
            with self.assertRaises(ValueError):
                mapping(invalid)
        invalid_arrays: tuple[object, ...] = ("text", {}, 42)
        for not_an_array in invalid_arrays:
            with self.assertRaises(ValueError):
                sequence(not_an_array)

    def test_clang_diagnostics_are_fatal(self) -> None:
        from test_release_hygiene import compile_fixture
        with self.assertRaises(subprocess.CalledProcessError) as failure:
            compile_fixture(self.root / "probe.o", "static int unused;\n")
        diagnostic: object = failure.exception.stderr
        self.assertIsInstance(diagnostic, bytes)
        self.assertIn("unused", str(diagnostic))
