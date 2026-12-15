#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "$root"
source Scripts/lib/version.sh
version="$(deskmote_version)"
archive_name="DeskMote-$version.zip"
archive="dist/$archive_name"
test ! -e "$archive" || { printf 'Archive already exists: %s\n' "$archive" >&2; exit 1; }
app="$(bash Scripts/build.sh full)"
mkdir -p dist
staging="$(mktemp -d dist/.deskmote-package.XXXXXXXX)"
trap 'rm -rf "$staging"' EXIT
pending="$staging/$archive_name"
extracted="$staging/extracted"
ditto -c -k --sequesterRsrc --keepParent "$app" "$pending"
ditto -x -k "$pending" "$extracted"
python3 -Werror -B Scripts/check_bundle.py "$extracted/DeskMote.app" full "$version" "$(git rev-parse --verify HEAD)"
checksum="$(shasum -a 256 "$pending" | awk '{ print $1 }')"
python3 -Werror -B -c 'import os, sys; os.link(sys.argv[1], sys.argv[2], follow_symlinks=False)' "$pending" "$archive"
printf '%s  %s\n' "$checksum" "$archive"
