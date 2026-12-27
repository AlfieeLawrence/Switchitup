#!/bin/sh
# Every name in bin/ is a link to this file: it starts apple_tools.py as the tool of that name (docs/windows.md)
exec "${GAMESTOPAD_PYTHON:-python3}" "$(dirname "$(readlink -f "$0")")/apple_tools.py" "$(basename "$0")" "$@"
