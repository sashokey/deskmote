from __future__ import annotations

from pathlib import Path
import sys


FINDER = "DeskMoteFinder.appex"
FINDER_SERVICE = "DeskMoteFinderService.xpc"


def finder_products(app: Path) -> tuple[Path, Path]:
    plugins = app / "Contents/PlugIns"
    finder = plugins / FINDER
    if not finder.is_dir():
        raise SystemExit(f"Missing required extension: Contents/PlugIns/{FINDER}")
    extensions = {entry.name for entry in plugins.iterdir()}
    if extensions != {FINDER}:
        raise SystemExit(f"Unexpected extensions: {', '.join(sorted(extensions))}")
    misplaced = app / "Contents/XPCServices" / FINDER_SERVICE
    if misplaced.exists():
        raise SystemExit(f"Misplaced XPC service: {misplaced.relative_to(app)}")
    services = finder / "Contents/XPCServices"
    service = services / FINDER_SERVICE
    if not service.is_dir():
        raise SystemExit(f"Missing nested XPC service: {service.relative_to(app)}")
    if {entry.name for entry in services.iterdir()} != {FINDER_SERVICE}:
        raise SystemExit("Unexpected Finder XPC services")
    return finder, service


if __name__ == "__main__":
    finder_products(Path(sys.argv[1]))
