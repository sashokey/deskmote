from __future__ import annotations

import os
from pathlib import Path
import subprocess
import sys


def verify_installation(app: Path, version: str, revision: str) -> None:
    executable = app / "Contents/MacOS/DeskMote"
    option = "--verify-installation"
    if option.encode() not in executable.read_bytes():
        raise SystemExit("Missing installation check")
    try:
        result = subprocess.run([executable, option], stdin=subprocess.DEVNULL, capture_output=True,
                                text=True, timeout=15, check=True)
    except (OSError, subprocess.SubprocessError) as error:
        raise SystemExit(f"DeskMote installation check failed ({error})") from error
    if result.stderr.strip():
        raise SystemExit("DeskMote installation check wrote to standard error")
    if result.stdout.strip() != f"{version} {version} {revision} 3":
        raise SystemExit("Unexpected installation version, revision or module count")


def main() -> None:
    source, destination, app, version, revision = sys.argv[1:]
    verify_installation(Path(app), version, revision)
    os.link(source, destination, follow_symlinks=False)


if __name__ == "__main__":
    main()
