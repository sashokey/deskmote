if [[ -n "${FIXTURE_BUILD_CALLS:-}" ]]; then
    printf '%s\n' "$#" >> "${FIXTURE_BUILD_CALLS}"
fi
printf "%s/DeskMote.app\\n" "${PWD}"
