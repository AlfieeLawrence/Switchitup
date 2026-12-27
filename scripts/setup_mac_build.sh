#!/bin/bash
# One-time setup for building gamestopad IPAs on this Mac.
# Run:  bash scripts/setup_mac_build.sh
# Needs: admin for the Homebrew install prompt only; everything else is user-space.
set -euo pipefail

ROOT="$HOME/gamestopad-build"
REPO_URL="https://github.com/AlfieeLawrence/gamestopad.git"

echo "== toolchain =="
if ! command -v brew >/dev/null 2>&1; then
  echo "installing Homebrew (will ask for your password once)"
  /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  eval "$(/opt/homebrew/bin/brew shellenv)"
fi
brew install xcodegen zstd glslang python@3.14

echo "== Xcode components =="
xcodebuild -license accept 2>/dev/null || true
xcodebuild -runFirstLaunch || true
xcodebuild -downloadComponent MetalToolchain || true

echo "== repo =="
mkdir -p "$ROOT"
if [ -d "$ROOT/repo/.git" ]; then
  git -C "$ROOT/repo" pull --ff-only || true
else
  git clone "$REPO_URL" "$ROOT/repo"
fi

echo "== python venv =="
PYBIN="$(find /opt/homebrew/bin /usr/local/bin -name 'python3.14' 2>/dev/null | head -1)"
PYBIN="${PYBIN:-python3}"
if [ ! -x "$ROOT/venv/bin/python" ]; then
  "$PYBIN" -m venv "$ROOT/venv"
fi
"$ROOT/venv/bin/pip" install --upgrade pip
"$ROOT/venv/bin/pip" install -r "$ROOT/repo/.github/requirements/tools.txt"

echo "== done =="
echo "Build a game with:"
echo "  cd $ROOT/repo"
echo "  $ROOT/venv/bin/python scripts/build_ipa_from_nsp.py <game folder or .nup> -o <out dir> --gpu applegpu_g16g"
echo "The 25 GB .nup can go anywhere with free disk space, e.g. an external drive or ~/$USER."
