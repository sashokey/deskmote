#!/bin/bash
set -euo pipefail

if [[ "$#" -ne 0 ]]; then
  printf 'Usage: bash Scripts/package_release.sh\n' >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${root}"
source Scripts/lib/version.sh
version="$(set -e; deskmote_version)"
archive_name="DeskMote-${version}.zip"
archive="dist/${archive_name}"
test ! -e "${archive}" || { printf 'Archive already exists: %s\n' "${archive}" >&2; exit 1; }
app="$(bash Scripts/build.sh)"
mkdir -p dist
staging="$(mktemp -d dist/.deskmote-package.XXXXXXXX)"
trap 'rm -rf "${staging}"' EXIT
pending="${staging}/${archive_name}"
extracted="${staging}/extracted"
ditto -c -k --sequesterRsrc --keepParent "${app}" "${pending}"
ditto -x -k "${pending}" "${extracted}"
revision="$(set -e; git rev-parse --verify HEAD)"
python3 -Werror -B Scripts/check_bundle.py "${extracted}/DeskMote.app" "${version}" "${revision}"
checksum="$(shasum -a 256 "${pending}" | awk '{ print $1 }')"
python3 -Werror -B Scripts/publish_archive.py "${pending}" "${archive}" \
  "${extracted}/DeskMote.app" "${version}" "${revision}"
printf '%s  %s\n' "${checksum}" "${archive}"
