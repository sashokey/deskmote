#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
cd "${root}"
tools="${DESKMOTE_TOOLS:-${root}/.build/checks}"
python=/opt/homebrew/bin/python3.15
lock=92ca4e6bb4a4c6a21ac2b51960c287c64e2f0cbca3ae1a8e9bbdcca276b8f7a6
installer=954be98193e1759c8f63bfc30394bbbefec94c8cc96b2671023f8074a512df52
printf '%s  Scripts/checks.lock\n' "${lock}" | shasum -a 256 -c - >&2
printf '%s  Scripts/installer.lock\n' "${installer}" | shasum -a 256 -c - >&2
test ! -e "${tools}" || { printf 'Tool directory already exists: %s\n' "${tools}" >&2; exit 1; }
install_locked() {
  local interpreter="$1" environment="$2" requirements="$3"
  "${python}" -I -B -Werror -m venv --without-pip "${environment}"
  "${interpreter}" -I -B -Werror -m pip --isolated --python "${environment}/bin/python" install \
    --disable-pip-version-check --no-cache-dir --no-compile --only-binary=:all: --require-hashes -r "${requirements}"
}
install_locked "${python}" "${tools}/installer" Scripts/installer.lock
install_locked "${tools}/installer/bin/python" "${tools}/venv" Scripts/checks.lock
archive="${tools}/shellcheck.tar.gz"
curl --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
  https://github.com/koalaman/shellcheck/releases/download/v0.12.0/shellcheck-v0.12.0.darwin.aarch64.tar.gz -o "${archive}"
printf '%s  %s\n' c014f7e5f766d68c9ce6f2cd322f8c2b7e531dc7ad7f008b30ec76b6d606a307 "${archive}" | shasum -a 256 -c -
tar -xzf "${archive}" -C "${tools}" --strip-components=1 shellcheck-v0.12.0/shellcheck
python3 -Werror -B Scripts/check_static.py
