#!/bin/bash
set -euo pipefail

if [[ "$#" -ne 0 ]]; then
  printf 'Usage: bash Scripts/test.sh\n' >&2
  exit 2
fi

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${root}"
source Scripts/lib/xcode.sh
require_deskmote_platform
select_deskmote_xcode
python3 -Werror -B Scripts/check_static.py >&2
test_dir="$(mktemp -d "${TMPDIR:-/tmp}/deskmote-tests.XXXXXXXX")"
python3 -Werror -B Scripts/check_swift_policy.py --inventory "${test_dir}/inventory.json"
python3 -Werror -B Scripts/check_localization.py
python3 -Werror -B -m unittest discover -s Scripts -p 'test_*.py' 2>&1 | tee "${test_dir}/python.log" >&2
if ! grep -Eq '^Ran [1-9][0-9]* tests? in ' "${test_dir}/python.log" || ! grep -Fxq 'OK' "${test_dir}/python.log"; then
  printf 'Python discovery requires a nonempty suite without skipped tests.\n' >&2
  exit 1
fi
xcodebuild test \
  -project DeskMote.xcodeproj \
  -scheme DeskMote \
  -configuration Release \
  -derivedDataPath "${test_dir}" \
  -resultBundlePath "${test_dir}/Tests.xcresult" \
  -destination 'platform=macOS,arch=arm64' \
  -disableAutomaticPackageResolution -skipPackageUpdates \
  -parallel-testing-enabled NO \
  CODE_SIGNING_ALLOWED=NO \
  2>&1 | tee "${test_dir}/xcodebuild.log"
python3 -Werror -B Scripts/check_swift_policy.py --build-log "${test_dir}/xcodebuild.log" test >&2
python3 -Werror -B Scripts/check_availability_warnings.py "${test_dir}/xcodebuild.log"
xcrun xcresulttool get test-results tests --path "${test_dir}/Tests.xcresult" > "${test_dir}/executed.json"
python3 -Werror -B Scripts/compare_test_results.py --inventory "${test_dir}/inventory.json" "${test_dir}/executed.json"

swift=(xcrun swiftc -swift-version 6 -strict-concurrency=complete -require-explicit-sendable -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -strict-memory-safety -warnings-as-errors -target arm64-apple-macos27.0 -module-cache-path "${test_dir}/module-cache" -parse-as-library -O)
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
