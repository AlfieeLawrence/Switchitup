# shellcheck shell=bash
# The build environment on a Linux host (Windows: WSL2): source it in bash before scripts/build_ipa_from_nsp.py, after setup.sh. scripts/windows.ps1 does so by itself. docs/windows.md
_gs_here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
_gs_root=${GAMESTOPAD_HOST_DIR:-${XDG_DATA_HOME:-$HOME/.local/share}/gamestopad}
export GAMESTOPAD_PYTHON="$_gs_root/venv/bin/python3"
export PATH="$_gs_here/bin:$_gs_root/venv/bin:$_gs_root/bin:$PATH"
export XLATE="$_gs_root/tools/dmsh_xlate" SPIRV_CROSS="$_gs_root/tools/spirv-cross" NX_EXTRACT="$_gs_root/tools/nx_extract"
# The shared fonts' stand-ins (make_shared_fonts.py): each type from the listed font that holds most of its characters. Windows' own fonts come first
if [ -z "${STD_FONT:-}" ]; then
  for _gs_f in /mnt/c/Windows/Fonts/{YuGothM.ttc,msgothic.ttc,msyh.ttc,msjh.ttc,malgun.ttf} /usr/share/fonts/truetype/wqy/wqy-zenhei.ttc /usr/share/fonts/truetype/dejavu/DejaVuSans.ttf; do
    [ ! -f "$_gs_f" ] || STD_FONT=${STD_FONT:+$STD_FONT:}$_gs_f
  done
fi
if [ -z "${DM_FONT_LETTERS:-}" ]; then
  for _gs_f in /mnt/c/Windows/Fonts/{ARLRDBD.TTF,arialbd.ttf} /usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf; do
    if [ -f "$_gs_f" ]; then DM_FONT_LETTERS=$_gs_f; break; fi
  done
fi
export STD_FONT DM_FONT_LETTERS
unset _gs_here _gs_root _gs_f
