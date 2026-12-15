from __future__ import annotations

import os
import sys


def main() -> None:
    source, destination = sys.argv[1:]
    os.link(source, destination, follow_symlinks=False)


if __name__ == "__main__":
    main()
