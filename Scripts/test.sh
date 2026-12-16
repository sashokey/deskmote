#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${root}"
source Scripts/lib/xcode.sh
require_deskmote_platform
select_deskmote_xcode
python3 -Werror -B Scripts/check_static.py >&2
python3 -Werror -B Scripts/check_swift_policy.py

variant="${1:-}"
build_mode="${2:-Debug}"
case "${build_mode}" in
  Debug|Release) ;;
  *) printf 'Expected Debug or Release.\n' >&2; exit 2 ;;
esac
case "${variant}" in
  full|base) configuration="${variant}" ;;
  no-finder) configuration=no_finder ;;
  *) printf 'Usage: bash Scripts/test.sh {full|base|no-finder}\n' >&2; exit 2 ;;
esac
python3 -Werror -B Scripts/check_localization.py
python3 -Werror -B -m unittest discover -s Scripts -p 'test_*.py'
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/deskmote-${variant}-tests.XXXXXXXX")"
xcodebuild test \
  -project DeskMote.xcodeproj \
  -scheme DeskMote \
  -configuration "${build_mode}" \
  -derivedDataPath "${test_dir}" \
  -resultBundlePath "${test_dir}/Tests.xcresult" \
  -destination 'platform=macOS,arch=arm64' \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  -parallel-testing-enabled NO \
  DESKMOTE_VARIANT="${configuration}" DESKMOTE_APPS_TEST_HOOKS=YES ENABLE_TESTABILITY=YES CODE_SIGNING_ALLOWED=NO \
  2>&1 | tee "${test_dir}/xcodebuild.log"
python3 -Werror -B Scripts/check_swift_policy.py --build-log "${test_dir}/xcodebuild.log" "${variant}" test >&2
python3 -Werror -B Scripts/check_availability_warnings.py "${test_dir}/xcodebuild.log"

if [[ "${variant}" == full ]]; then
  swift=(xcrun swiftc -swift-version 6 -strict-concurrency=complete -require-explicit-sendable -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -strict-memory-safety -warnings-as-errors -target arm64-apple-macos27.0 -module-cache-path "${test_dir}/module-cache" -parse-as-library)
  if [[ "${build_mode}" == Release ]]; then swift+=(-O); fi
  run_finder_test() {
    local name="${1}"
    shift
    python3 -Werror -B Scripts/check_swift_policy.py --direct "${name}" "${swift[@]:2}" "$@"
    "${swift[@]}" "$@" -o "${test_dir}/${name}"
    "${test_dir}/${name}"
  }
  run_finder_test FinderFileCreatorTests Extensions/FinderFileCreator/{FileCreator,FinderSync,FinderFileCreationIPC}.swift \
    Tests/FinderFileCreator/FileCreatorTests.swift
  run_finder_test FinderFileCreationIPCTests Extensions/FinderFileCreator/{FileCreator,FinderFileCreationIPC,FinderFileCreationServer}.swift \
    Tests/FinderFileCreator/FinderFileCreationIPCTests.swift
fi
