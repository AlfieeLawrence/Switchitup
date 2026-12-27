#!/bin/bash
# Sets up a Linux host (Ubuntu 24.04 on x86_64; on Windows, inside WSL2) to build the IPA without a Mac. Run it again at any time: what is in place and current stays.
# Everything goes into ~/.local/share/gamestopad (GAMESTOPAD_HOST_DIR); only the apt packages need sudo. docs/windows.md
#
# Usage: setup.sh [--xcode <Xcode .xip or Xcode.app>] [--metal <Metal Developer Tools folder>] [--wine] [--no-apt]
#   --xcode   the .xip you downloaded with your Apple Account: xtool unpacks the SDKs and the device's runtime libraries of it. An Xcode.app (from xtool, or copied from a Mac) is used in place
#   --metal   where Metal Developer Tools for Windows is installed (default: Program Files), or on plain Linux an unpacked copy
#   --wine    run the Metal tools with Wine (plain Linux). In WSL2 Windows runs them
#   --no-apt  the packages are installed already
# The project's own tools (dmsh_xlate, nx_extract, SPIRV-Cross) are built from the sources and the commit the repository names; the others are downloaded by version and checked by SHA-256.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd); REPO=$(cd "$HERE/../../.." && pwd)
ROOT=${GAMESTOPAD_HOST_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/gamestopad}
XCODE='' METAL='' RUNNER=interop APT=1
die() { echo "[RED] $*" >&2; exit 1; }
say() { echo "== $*"; }
while [ $# -gt 0 ]; do
  case $1 in
    --xcode) [ $# -gt 1 ] || die '--xcode needs a path'; XCODE=$2; shift 2;;
    --metal) [ $# -gt 1 ] || die '--metal needs a folder'; METAL=$2; shift 2;;
    --wine) RUNNER=wine; shift;;
    --no-apt) APT=0; shift;;
    -h | --help) sed -n '2,12s/^# \{0,1\}//p' "$0"; exit 0;;
    *) die "unknown option $1 (--help lists them)";;
  esac
done
[ "$(uname -sm)" = 'Linux x86_64' ] || die "this host is $(uname -sm): only Linux on x86_64 is supported"
case $ROOT in /mnt/*) die "$ROOT is on a Windows drive: keep GAMESTOPAD_HOST_DIR in the Linux file system";; esac
[ -z "$XCODE" ] || [ -e "$XCODE" ] || die "no such file: $XCODE"
[ -z "$METAL" ] || [ -d "$METAL" ] || die "no such folder: $METAL"

PACKAGES=(build-essential ca-certificates cmake curl fonts-dejavu-core fonts-wqy-zenhei git glslang-tools libcurl4-openssl-dev libedit2 libncurses6 libsqlite3-0 libxml2 make ninja-build python3 python3-venv
  unzip zlib1g-dev zstd)
[ $RUNNER = interop ] || PACKAGES+=(wine64 wine)
if [ $APT = 1 ] && [ "$(dpkg-query -W -f '${db:Status-Status}
' "${PACKAGES[@]}" 2> /dev/null | grep -cx installed)" != ${#PACKAGES[@]} ]; then   # sudo, and its password, only for a missing package
  say 'packages (apt)'
  sudo apt-get update -q
  sudo apt-get install -y -q "${PACKAGES[@]}"
fi
for t in cc cmake curl git glslangValidator make ninja python3 zstd; do command -v $t > /dev/null || die "$t is missing (run setup.sh without --no-apt)"; done

mkdir -p "$ROOT/bin" "$ROOT/tools" "$ROOT/dl"
TMP=$(mktemp -d "$ROOT/tmp.XXXXXX"); trap 'rm -rf "$TMP"' EXIT
get() {   # <url> <sha256> <file>: downloaded once, checked every time it is used
  local f=$ROOT/dl/$3
  if [ ! -f "$f" ]; then say "download $3"; curl -fL --retry 3 --no-progress-meter -o "$f.partial" "$1"; mv "$f.partial" "$f"; fi
  echo "$2  $f" | sha256sum --check --quiet || { rm -f "$f"; die "$3 is not the expected file (SHA-256); it was deleted: run setup again"; }
}
current() { [ -f "$ROOT/$1.version" ] && [ "$(cat "$ROOT/$1.version")" = "$2" ]; }   # <component> <version>
stamp() { printf '%s\n' "$2" > "$ROOT/$1.version"; rm -f "$ROOT"/dl/*; }
swap() { rm -rf "${ROOT:?}/$1"; mv "$2" "$ROOT/$1"; }   # <component folder> <finished folder>

XTOOL=2.0.0-beta.5
if ! current xtool $XTOOL; then
  get https://github.com/xtool-org/xtool/releases/download/$XTOOL/xtool-x86_64.AppImage 40f3e09574912254486c3f27456618409e7cb305b1997e59ddbe09b4f42f14b9 xtool.AppImage
  install -m 755 "$ROOT/dl/xtool.AppImage" "$ROOT/bin/xtool"; stamp xtool $XTOOL
fi
SWIFT=6.4.2
if ! current swift $SWIFT; then
  get https://download.swift.org/swift-$SWIFT-release/ubuntu2404/swift-$SWIFT-RELEASE/swift-$SWIFT-RELEASE-ubuntu24.04.tar.gz 2e9ebec040ad459dd89a6d093a02d8314939135104850fae4d5c0f174fb3ba8c swift.tar.gz
  say 'unpack Swift'; mkdir "$TMP/swift"; tar -xzf "$ROOT/dl/swift.tar.gz" -C "$TMP/swift" --strip-components=1; swap swift "$TMP/swift"; stamp swift $SWIFT
fi
ln -sfn ../swift/usr/bin/clang "$ROOT/bin/clang"
DARWIN=1.3.0
if ! current darwin $DARWIN; then
  get https://github.com/xtool-org/darwin-tools-linux-llvm/releases/download/v$DARWIN/toolset-x86_64.tar.gz e37978bd0a652a4656d3b9ddebafb1003fce4c978c01fe24e326b259e6ab4b0c darwin.tar.gz
  mkdir "$TMP/darwin"; tar -xzf "$ROOT/dl/darwin.tar.gz" -C "$TMP/darwin"; [ -x "$TMP/darwin/bin/ld64.lld" ] || die 'the linker is not in its archive'; swap darwin "$TMP/darwin"; stamp darwin $DARWIN
fi
MACROS=1.4.1
if ! current macros $MACROS; then
  get https://github.com/xtool-org/OpenAppleMacros/releases/download/v$MACROS/OpenAppleMacrosServer-x86_64.tar.gz 2d80c922d0873dd8b0a85e19d10bd7f42a1aea3db3a85f7b6edf56fe9b687a21 macros.tar.gz
  mkdir "$TMP/macros"; tar -xzf "$ROOT/dl/macros.tar.gz" -C "$TMP/macros"; [ -f "$TMP/macros/OpenAppleMacrosServer" ] || die 'the macro server is not in its archive'; swap macros "$TMP/macros"; stamp macros $MACROS
fi
RCODESIGN=0.29.0
if ! current rcodesign $RCODESIGN; then
  get https://github.com/indygreg/apple-platform-rs/releases/download/apple-codesign%2F$RCODESIGN/apple-codesign-$RCODESIGN-x86_64-unknown-linux-musl.tar.gz dbe85cedd8ee4217b64e9a0e4c2aef92ab8bcaaa41f20bde99781ff02e600002 rcodesign.tar.gz
  tar -xzf "$ROOT/dl/rcodesign.tar.gz" -C "$TMP" --strip-components=1; install -m 755 "$TMP/rcodesign" "$ROOT/bin/rcodesign"; stamp rcodesign $RCODESIGN
fi

PYREQ=$(cat "$REPO/.github/requirements/tools.txt" "$HERE/requirements.txt" | sha256sum | cut -c1-16)-$(python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')
if ! current venv "$PYREQ"; then
  say 'Python modules'; python3 -c 'import sys; sys.exit(sys.version_info < (3, 12))' || die 'Python 3.12 or newer is needed (Ubuntu 24.04 has it)'
  rm -rf "$ROOT/venv"; python3 -m venv "$ROOT/venv"; "$ROOT/venv/bin/pip" install --quiet --disable-pip-version-check -r "$REPO/.github/requirements/tools.txt" -r "$HERE/requirements.txt"; stamp venv "$PYREQ"
fi
PY=$ROOT/venv/bin/python3

# The two C# tools: rebuilt when their sources change, as the builder refuses a tool that was not built from the sources beside it
XLATE_SHA=$("$PY" "$REPO/dm/gfx/tools/dmsh_chain.py" --xlate-source-sha)
NX_SHA=$(cat "$REPO/dm/tools/nx_extract/Program.cs" "$REPO/dm/tools/nx_extract/nx_extract.csproj" | sha256sum | cut -c1-16)
dotnet_tool() {   # <name> <project> <expected source digest> [dotnet arguments]
  local name=$1 csproj=$2 want=$3; shift 3
  [ ! -x "$ROOT/tools/$name" ] || [ "$("$ROOT/tools/$name" --source-sha 2> /dev/null)" != "$want" ] || return 0
  if ! current dotnet "$DOTNET"; then
    get https://builds.dotnet.microsoft.com/dotnet/Sdk/$DOTNET/dotnet-sdk-$DOTNET-linux-x64.tar.gz 503f51433c556f1e9c7dacfd2f30d0c77fa4a4d0d9fb0d80859255a15f7fd56f dotnet.tar.gz
    mkdir "$TMP/dotnet"; tar -xzf "$ROOT/dl/dotnet.tar.gz" -C "$TMP/dotnet"; swap dotnet "$TMP/dotnet"; stamp dotnet "$DOTNET"
  fi
  say "build $name"
  DOTNET_ROOT=$ROOT/dotnet DOTNET_CLI_TELEMETRY_OPTOUT=1 DOTNET_NOLOGO=1 DOTNET_SYSTEM_GLOBALIZATION_INVARIANT=1 "$ROOT/dotnet/dotnet" publish "$csproj" -c Release -r linux-x64 -nologo -v quiet \
    -p:CppCompilerAndLinker=gcc --artifacts-path "$TMP/$name-artifacts" -o "$TMP/$name-out" "$@" > "$ROOT/$name.log" 2>&1 || { tail -20 "$ROOT/$name.log" >&2; die "$name did not build (log: $ROOT/$name.log)"; }
  [ "$("$TMP/$name-out/$name" --source-sha)" = "$want" ] || die "$name was built, but not from the sources in $REPO"
  install -m 755 "$TMP/$name-out/$name" "$ROOT/tools/$name"
}
DOTNET=10.0.405
dotnet_tool dmsh_xlate "$REPO/dm/gfx/tools/dmsh_xlate/dmsh_xlate.csproj" "$XLATE_SHA" "-p:XlateSourceSha=$XLATE_SHA"
dotnet_tool nx_extract "$REPO/dm/tools/nx_extract/nx_extract.csproj" "$NX_SHA"

SPIRV=$(sed -n 's/^COMMIT=\([0-9a-f]\{40\}\).*/\1/p' "$REPO/dm/gfx/tools/spirv_cross_bin/build.sh"); [ -n "$SPIRV" ] || die 'no pinned SPIRV-Cross commit in spirv_cross_bin/build.sh'
if ! current spirv-cross "$SPIRV"; then
  say 'build SPIRV-Cross'; S=$TMP/spirv
  git init --quiet "$S"; git -C "$S" fetch --quiet --depth 1 https://github.com/KhronosGroup/SPIRV-Cross.git "$SPIRV"; git -C "$S" checkout --quiet --detach FETCH_HEAD
  [ "$(git -C "$S" rev-parse HEAD)" = "$SPIRV" ] || die 'SPIRV-Cross is not at the pinned commit'
  SOURCE_DATE_EPOCH=$(git -C "$S" log -1 --format=%ct); export SOURCE_DATE_EPOCH
  cmake -G Ninja -S "$S" -B "$S/b" -DCMAKE_BUILD_TYPE=Release -DSPIRV_CROSS_ENABLE_TESTS=OFF -DSPIRV_CROSS_SKIP_INSTALL=ON > "$ROOT/spirv-cross.log" 2>&1 \
    && cmake --build "$S/b" --target spirv-cross >> "$ROOT/spirv-cross.log" 2>&1 || die "SPIRV-Cross did not build (log: $ROOT/spirv-cross.log)"
  unset SOURCE_DATE_EPOCH; install -m 755 "$S/b/spirv-cross" "$ROOT/tools/spirv-cross"; stamp spirv-cross "$SPIRV"
fi

config() { GAMESTOPAD_HOST_DIR=$ROOT "$PY" -c 'import sys; sys.path.insert(0, sys.argv[1]); import hostcfg; hostcfg.save(dict(a.split("=", 1) for a in sys.argv[2:]))' "$HERE" "$@"; }
config "swift=$ROOT/swift/usr" "runner=$RUNNER"
case $XCODE in
  '') ;;
  *.xip)
    say "unpack $(basename "$XCODE") (several minutes; about 15 GB free is needed meanwhile)"
    APPIMAGE_EXTRACT_AND_RUN=1 "$ROOT/bin/xtool" xcode install --slim "$XCODE"
    APP=$HOME/.config/xtool/components/xcode/Xcode.app   # xtool's own place, whatever XDG_CONFIG_HOME says
    [ -d "$APP/Contents/Developer" ] || die "xtool made no $APP"
    config "xcode=$APP";;
  *) [ -d "$XCODE/Contents/Developer/Platforms/iPhoneOS.platform" ] || die "$XCODE has no iOS SDK (give the Xcode .xip or an Xcode.app)"; config "xcode=$(cd "$XCODE" && pwd)";;
esac
if [ -z "$METAL" ] && [ $RUNNER = interop ]; then
  for d in '/mnt/c/Program Files/Metal Developer Tools' '/mnt/c/Program Files (x86)/Metal Developer Tools'; do [ ! -d "$d" ] || { METAL=$d; break; }; done
fi
if [ $RUNNER = interop ] && command -v cmd.exe > /dev/null; then   # from a Windows drive: cmd.exe warns about a folder of the Linux file system
  T=$(cd /mnt/c && cmd.exe /c 'echo %TEMP%' 2> /dev/null | tr -d '\r') && T=$(wslpath -u "$T") && [ -d "$T" ] || die 'the Windows temporary folder was not found'
  config "scratch=$T"
fi
[ -z "$METAL" ] || config "metal=$(cd "$METAL" && pwd)"
say 'check'
# shellcheck source=/dev/null
GAMESTOPAD_HOST_DIR=$ROOT; export GAMESTOPAD_HOST_DIR; . "$HERE/env.sh"; exec "$PY" "$HERE/doctor.py"
