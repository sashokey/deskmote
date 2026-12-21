require_deskmote_platform() { :; }
select_deskmote_xcode() { :; }
codesign() {
  if [[ -n "${FIXTURE_SIGN_LOG:-}" ]]; then
    printf '%s\n' "${!#}" >> "${FIXTURE_SIGN_LOG}"
  fi
}
security() { printf 'Unexpected signing identity query\n' >&2; return 90; }

git() {
  case "$1" in
    status)
      [[ "${FIXTURE_GIT_FAILURE:-}" != status ]] || return 92
      printf '%s' "${FIXTURE_STATUS:-}"
      return
      ;;
    archive)
      [[ "${FIXTURE_GIT_FAILURE:-}" != archive ]] || return 93
      if [[ -n "${FIXTURE_REVISION:-}" && "${!#}" != "${FIXTURE_REVISION}" ]]; then return 94; fi
      if [[ "${FIXTURE_GIT_FAILURE:-}" == changed-head ]]; then touch .head-changed; fi
      printf '%s' "${!#}" > .source-revision
      tar -cf - Scripts Version.xcconfig .source-revision
      return
      ;;
    *) : ;;
  esac
  if [[ -n "${FIXTURE_REVISION:-}" ]]; then
    case "$*" in
      'rev-parse --verify HEAD')
        if [[ "${FIXTURE_GIT_FAILURE:-}" == changed-head && -e .head-changed ]]; then
          printf '%040d\n' 2
        else
          printf '%s\n' "${FIXTURE_REVISION}"
        fi
        ;;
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
  if [[ -n "${FIXTURE_XPC_LOCATION:-}" ]]; then
    while [[ "$1" != -derivedDataPath ]]; do shift; done
    local app="${2}/Build/Products/Release/DeskMote.app"
    local finder="${app}/Contents/PlugIns/DeskMoteFinder.appex"
    mkdir -p "${finder}/Contents/XPCServices"
    local owner="${finder}"
    if [[ "${FIXTURE_XPC_LOCATION}" == host ]]; then owner="${app}"; fi
    mkdir -p "${owner}/Contents/XPCServices/DeskMoteFinderService.xpc"
    return
  fi
  if [[ "${FIXTURE_PINNED_TREE:-}" == YES ]]; then
    [[ -f .source-revision && "${PWD}" != "${FIXTURE_ORIGINAL_ROOT:-${PWD}}" ]] || return 96
    printf 'archived %s\n' "$(<.source-revision)"
  fi
  if [[ -n "${FIXTURE_REVISION:-}" ]]; then
    printf '%s\n' "$@"
    return 42
  elif [[ "${FIXTURE_PRINT_ARGUMENTS:-}" == YES ]]; then
    printf '%s\n' "$@"
    return 48
  fi
}
