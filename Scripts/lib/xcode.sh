select_deskmote_xcode() {
  local required_version=27.3 required_build=27C47
  local developer version expected
  printf -v expected 'Xcode %s\nBuild version %s' "${required_version}" "${required_build}"
  local candidates=(
    "/Applications/Xcode_${required_version}.app/Contents/Developer"
    "/Applications/Xcode.app/Contents/Developer"
  )
  if [[ -n "${DEVELOPER_DIR:-}" ]]; then candidates=("${DEVELOPER_DIR}"); fi
  for developer in "${candidates[@]}"; do
    [[ -x "${developer}/usr/bin/xcodebuild" ]] || continue
    version="$(DEVELOPER_DIR="${developer}" /usr/bin/xcodebuild -version)" || continue
    if [[ "${version}" == "${expected}" ]]; then
      export DEVELOPER_DIR="${developer}"
      return 0
    fi
  done
  printf 'Xcode %s (%s) is required. Set DEVELOPER_DIR to its Contents/Developer.\n' \
    "${required_version}" "${required_build}" >&2
  return 1
}

require_deskmote_platform() {
  local version arch
  version="$(sw_vers -productVersion)"
  arch="$(uname -m)"
  if [[ "${arch}" != arm64 || "${version%%.*}" -lt 27 ]]; then
    printf 'DeskMote requires macOS 27 or later on Apple silicon.\n' >&2
    return 1
  fi
}
