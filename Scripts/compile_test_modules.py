from __future__ import annotations

import os
from pathlib import Path
import shlex
import subprocess

from check_swift_policy import (DRIVER_FLAGS, ROOT, check_flags, check_inferred_types, check_membership,
                                expected_sources, inspection_arguments, missing_flags)
from module_rules import LIBRARIES


def module_arguments(name: str, inputs: list[Path], output: Path, sdk: Path, target: str) -> list[str]:
    if name not in LIBRARIES:
        raise ValueError(f"Unknown test library {name}")
    module = name + "UnderTest"
    conditions = ["-D", "DESKMOTE_TEST"] if name == "DeskMoteApps" else []
    return ["-module-name", module, "-sdk", str(sdk), "-target", target, *DRIVER_FLAGS,
            "-parse-as-library", "-O", "-whole-module-optimization", "-enable-testing", *conditions,
            "-emit-module", "-emit-module-path", str(output / f"{module}.swiftmodule"),
            "-emit-object", "-o", str(output / f"{module}.o"), *map(str, inputs)]


def compile_module(name: str, output: Path, sdk: Path, target: str) -> None:
    sources = sorted(expected_sources(name))
    flags = module_arguments(name, sources, output, sdk, target)
    arguments = inspection_arguments(flags)
    errors = check_flags(" ".join(flags), name) + missing_flags(flags, DRIVER_FLAGS, name)
    errors.extend(check_membership(name, arguments))
    if not errors:
        errors.extend(check_inferred_types(arguments))
    if errors:
        raise SystemExit("\n".join(errors))
    command = ["/usr/bin/xcrun", "swiftc", *flags]
    print(shlex.join(command), flush=True)
    subprocess.run(command, cwd=ROOT, check=True)


def main() -> None:
    if os.environ.get("TARGET_NAME") != "DeskMoteTests":
        raise SystemExit("Private modules require the test bundle")
    sdk = Path(os.environ["SDKROOT"]).resolve(strict=True)
    output = Path(os.environ["DERIVED_FILE_DIR"]) / "PrivateModules"
    output.mkdir(parents=True, exist_ok=True)
    target = "arm64-apple-macos" + os.environ["MACOSX_DEPLOYMENT_TARGET"]
    for name in sorted(LIBRARIES):
        compile_module(name, output, sdk, target)


if __name__ == "__main__":
    main()
