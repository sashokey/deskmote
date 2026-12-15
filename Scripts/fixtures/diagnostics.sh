#!/bin/bash
set -euo pipefail

source Scripts/lib/release_binary.sh
if [[ -f "${1}.imports" ]]; then
  nm() { cat "${2}.imports"; }
  strings() { cat "${2}.strings"; }
else
  nm() { printf 'U _malloc\n'; }
fi
verify_release_diagnostics "${1}"
