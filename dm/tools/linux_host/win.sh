#!/bin/bash
# The Linux side of scripts/windows.ps1: runs one command in this checkout, with Windows paths in its arguments made Linux ones (C:/Games → /mnt/c/Games). docs/windows.md
# Usage: win.sh setup|doctor|smoke|build|shell [arguments]
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../../.." && pwd)
cmd=${1:-}; [ $# = 0 ] || shift
args=(); out=0 root=0
for a in "$@"; do
  case $a in
    [A-Za-z]:[\\/]*) a=$(wslpath -u "$a");;
    --*=[A-Za-z]:[\\/]*) a=${a%%=*}=$(wslpath -u "${a#*=}");;
  esac
  case $a in -o | --out | --out=*) out=1;; --build-root | --build-root=* | --work-dir | --work-dir=*) root=1;; esac
  args+=("$a")
done
set -- ${args[@]+"${args[@]}"}
[ "$cmd" != setup ] || exec "$HERE/setup.sh" "$@"
# shellcheck source=/dev/null
. "$HERE/env.sh"
cd "$REPO"
case $cmd in
  doctor) exec python3 "$HERE/doctor.py";;
  smoke)   # the whole app with made-up modules: no game, no keys. The folder must be new
    w=$(mktemp -d "${TMPDIR:-/tmp}/gamestopad-smoke.XXXXXX"); trap 'rm -rf "$w"' EXIT
    GAME=${GAME:-010015100B514000} python3 dm/ios/tools/build_smoke.py --output "$w/build";;
  build)
    [ $# -gt 0 ] || { echo 'usage: build <game folder> [options of scripts/build_ipa_from_nsp.py]' >&2; exit 2; }
    # The work folder stays in the Linux file system (a game has tens of thousands of files, and Windows drives are slow from WSL2); the IPA goes beside the game as on a Mac
    pre=()
    if [ $root = 0 ]; then
      mkdir -p "$HOME/gamestopad-builds"; pre+=(--build-root "$HOME/gamestopad-builds")
      if [ $out = 0 ] && [ -e "$1" ]; then if [ -d "$1" ]; then pre+=(--out "$1"); else pre+=(--out "$(dirname "$1")"); fi; fi
    fi
    exec python3 scripts/build_ipa_from_nsp.py "$@" ${pre[@]+"${pre[@]}"};;
  shell) exec bash --rcfile <(cat ~/.bashrc 2> /dev/null; echo ". '$HERE/env.sh'") -i;;
  *) echo 'usage: win.sh setup|doctor|smoke|build|shell [arguments]' >&2; exit 2;;
esac
