#!/bin/bash
set -euo pipefail

if [[ "$#" -ne 0 ]]; then
  printf 'Usage: bash Scripts/build.sh\n' >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${root}"
source Scripts/lib/xcode.sh
source Scripts/lib/release_binary.sh
source Scripts/lib/version.sh
version="$(set -e; deskmote_version)"
require_deskmote_platform
select_deskmote_xcode
python3 -Werror -B Scripts/check_static.py >&2
python3 -Werror -B Scripts/check_swift_policy.py
revision="$(set -e; git rev-parse --verify HEAD)"
committed_config="$(set -e; git show "${revision}:Version.xcconfig")"
if [[ "$(<Version.xcconfig)" != "${committed_config}" ]]; then
  printf 'Version.xcconfig must match the source commit.\n' >&2
  exit 2
fi
changes="$(set -e; git status --porcelain=v1 --untracked-files=all)"
if [[ -n "${changes}" ]]; then
  printf 'Release builds require a clean source tree.\n' >&2
  exit 2
fi

build_dir="${DESKMOTE_BUILD_DIR:-${root}/build}"
mkdir -p "${build_dir}"
build_dir="$(cd "${build_dir}" && pwd -P)"
output="$(mktemp -d "${build_dir}/release.XXXXXXXX")"
sources="${output}/Sources"
mkdir "${sources}"
git archive --format=tar "${revision}" | tar -xf - -C "${sources}"
current_revision="$(set -e; git rev-parse --verify HEAD)"
if [[ "${current_revision}" != "${revision}" ]]; then
  printf 'Source revision changed while preparing release inputs.\n' >&2
  exit 2
fi

tools="${DESKMOTE_TOOLS:-${root}/.build/checks}"
if [[ "${tools}" != /* ]]; then tools="${root}/${tools}"; fi
export DESKMOTE_TOOLS="${tools}"
cd "${sources}"
xcodebuild build \
  -project DeskMote.xcodeproj \
  -scheme DeskMote \
  -configuration Release \
  -derivedDataPath "${output}/DerivedData" \
  -destination 'generic/platform=macOS' \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  ARCHS=arm64 ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  LD_GENERATE_MAP_FILE=YES \
  CLANG_ENABLE_CODE_COVERAGE=NO CLANG_COVERAGE_MAPPING=NO \
  DESKMOTE_SOURCE_REVISION="${revision}" \
  2>&1 | tee "${output}/xcodebuild.log" >&2

python3 -Werror -B Scripts/check_swift_policy.py --build-log "${output}/xcodebuild.log" build >&2
python3 -Werror -B Scripts/check_release_inputs.py "${output}/DerivedData" >&2
app="${output}/DerivedData/Build/Products/Release/DeskMote.app"
python3 -Werror -B Scripts/check_finder_layout.py "${app}" >&2
binary="${app}/Contents/MacOS/DeskMote"
strip_release_binary "${binary}" >&2
verify_release_binary "${binary}" >&2

sign() {
  codesign --force --sign - --timestamp=none --options runtime "$@"
}
finder="${app}/Contents/PlugIns/DeskMoteFinder.appex"
sign "${finder}/Contents/XPCServices/DeskMoteFinderService.xpc"
sign --entitlements Extensions/FinderFileCreator/Finder.entitlements "${finder}"
sign "${app}"

python3 -Werror -B Scripts/check_availability_warnings.py "${output}/xcodebuild.log" >&2
python3 -Werror -B Scripts/check_bundle.py "${app}" "${version}" "${revision}" >&2
printf '%s\n' "${app}"
