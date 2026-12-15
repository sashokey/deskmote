deskmote_version() {
  local version
  version="$(awk '$1 == "APP_VERSION" && $2 == "=" && NF == 3 { print $3 }' Version.xcconfig)" || return 2
  if [[ ! "${version}" =~ ^1\.[1-9][0-9]*\.[1-9][0-9]*$ ]]; then
    printf 'APP_VERSION in Version.xcconfig must use 1.R.B with positive R and B.\n' >&2
    return 2
  fi
  printf '%s\n' "${version}"
}
