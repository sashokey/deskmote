require_deskmote_platform() { :; }
select_deskmote_xcode() { :; }
codesign() { :; }
security() { printf 'Unexpected signing identity query\n' >&2; return 90; }

git() {
  if [[ -n "${FIXTURE_REVISION:-}" ]]; then
    case "$*" in
      'rev-parse --verify HEAD') printf '%s\n' "${FIXTURE_REVISION}" ;;
      "show ${FIXTURE_REVISION}:Version.xcconfig") printf '%s\n' 'APP_VERSION = 1.42.2' ;;
      *) return 90 ;;
    esac
  else
    case "${1}" in
      rev-parse) printf '%040d\n' 1 ;;
      show) cat Version.xcconfig ;;
      *) return 90 ;;
    esac
  fi
}

xcodebuild() {
  if [[ -n "${FIXTURE_TARGET:-}" ]]; then
    while [[ "${1}" != -derivedDataPath ]]; do shift; done
    mkdir -p "${2}/Build/Products/Release/DeskMote.app/Contents/Resources"
    printf "    Target '%s' in project 'DeskMote'\n" "${FIXTURE_TARGET}"
  elif [[ -n "${FIXTURE_REVISION:-}" ]]; then
    printf '%s\n' "$@"
    return 42
  elif [[ "${FIXTURE_PRINT_ARGUMENTS:-}" == YES ]]; then
    printf '%s\n' "$@"
    return 48
  fi
}
