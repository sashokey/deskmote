#!/bin/bash
set -euo pipefail

[[ "$#" == 1 && "$1" == --verify-installation ]] || exit 32
[[ "$0" == */extracted/DeskMote.app/Contents/MacOS/DeskMote ]] || exit 33
if [[ -n "${FIXTURE_WARNING:-}" ]]; then printf '%s\n' 'warning: failed to load a resource' >&2; fi
printf '%s %s %040d %s\n' 1.29.1 1.29.1 "${FIXTURE_COMMIT:-1}" "${FIXTURE_MODULES:-3}"
exit "${FIXTURE_EXIT:-0}"
