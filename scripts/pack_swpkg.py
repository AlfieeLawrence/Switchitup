#!/usr/bin/env python3
"""Switchitup Game & Update/DLC Packager (Windows/WSL2 & macOS, NO Mac required).

Packages a converted Nintendo Switch / Switch 2 game into a runtime .swpkg folder
that Switchitup.ipa loads directly from Documents/Games/<TitleID>/ without reinstalling
the app:
  <TitleID>.swpkg/
    manifest.json          Title metadata (title_id, name, publisher, version, modules)
    icon.png               512x512 PNG extracted from the game's Control NCA / NUP
    code/game.dylib        ARM64 iOS Mach-O dylib containing the rewritten __TEXT/__DM*W
                           segments + sw_game_mach_header() anchor (ad-hoc signed with rcodesign)
    dm/                    game_profile.tsv, control.nacp, launcher.json, shader_map.tsv,
                           *.fixups.tsv, *.gates.tsv, *.cuts.tsv, *.obs.tsv, pso_manifest.tsv
    msl/                   Compiled Metal shader .img libraries
    pso/                   Optional prewarmed pipeline archive
    romfs.img              Separate RomFS image (optional if already transferred to iPad)

Update / DLC mode (--update or --dlc):
  Creates a compact <TitleID>_v<ver>.swupd/ folder with update_manifest.json + only the
  updated code/game.dylib, dm/, msl/, romfs/ or aoc/ files. Importing it inside Switchitup
  merges cleanly into Documents/Games/<TitleID>/ while preserving all saves and settings!
"""
from __future__ import annotations
import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
LINUX_HOST = REPO / "dm/tools/linux_host"
sys.path.insert(0, str(LINUX_HOST))
sys.path.insert(0, str(REPO / "dm/games"))

ANCHOR_C = r"""
#include <mach-o/loader.h>
extern const struct mach_header_64 _mh_dylib_header;
__attribute__((visibility("default"))) const int sw_game_code_anchor = 1;
__attribute__((visibility("default"))) const void *sw_game_mach_header(void) {
    return &_mh_dylib_header;
}
"""


def extract_icon_png(src_icon: Path | None, dst_png: Path, size: int = 512) -> bool:
    if not src_icon or not src_icon.is_file():
        return False
    from PIL import Image
    with Image.open(src_icon) as im:
        im = im.convert("RGB")
        w, h = im.size
        if w != h:
            side = min(w, h)
            left, top = (w - side) // 2, (h - side) // 2
            im = im.crop((left, top, left + side, top + side))
        im = im.resize((size, size), Image.Resampling.LANCZOS)
        dst_png.parent.mkdir(parents=True, exist_ok=True)
        im.save(dst_png, "PNG")
    return True


def build_game_dylib(patched_dir: Path, modules: list[str], out_dylib: Path, title_id: str,
                     tag: str = "", jit_img: Path | None = None) -> None:
    """Compile embed.S + sw_game_anchor.c into an ARM64 iOS Mach-O .dylib on Linux/WSL2 or macOS."""
    out_dylib.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="swpkg_dylib_") as td:
        td_path = Path(td)
        embed_s = td_path / "embed.S"
        anchor_c = td_path / "anchor.c"
        anchor_c.write_text(ANCHOR_C, encoding="utf-8")

        gen_cmd = [sys.executable, str(REPO / "dm/ios/tools/gen_embed.py")]
        if tag:
            gen_cmd += ["--tag", tag]
        if jit_img and jit_img.is_file():
            gen_cmd += ["--jit", str(jit_img)]
        gen_cmd += [str(patched_dir), str(embed_s), *modules]
        gen_res = subprocess.run(gen_cmd, capture_output=True, text=True, check=True)
        segprot_flags = gen_res.stdout.strip().split()

        if sys.platform == "darwin":
            sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
            clang = ["xcrun", "--sdk", "iphoneos", "clang"]
            link_extra = []
            sign_cmd = ["codesign", "-f", "-s", "-", str(out_dylib)]
        else:
            import hostcfg
            env = os.environ
            sdk = str(hostcfg.sdk(env))
            usr = hostcfg.toolchain(env)
            lld = hostcfg.lld(env)
            clang = [str(usr / "bin/clang")]
            link_extra = [f"--ld-path={lld}", "-fuse-ld=lld", "-resource-dir", str(hostcfg.device_runtime(env))]
            rcodesign = hostcfg.rcodesign(env)
            sign_cmd = [str(rcodesign), "sign", str(out_dylib)]

        target = "arm64-apple-ios26.0"
        embed_o = td_path / "embed.o"
        anchor_o = td_path / "anchor.o"
        subprocess.run([*clang, f"--target={target}", "-isysroot", sdk, "-c", str(embed_s), "-o", str(embed_o)], check=True)
        subprocess.run([*clang, f"--target={target}", "-isysroot", sdk, "-c", str(anchor_c), "-o", str(anchor_o)], check=True)
        subprocess.run([
            *clang, f"--target={target}", "-isysroot", sdk, *link_extra,
            "-dynamiclib", "-install_name", f"@rpath/swgame_{title_id}.dylib",
            "-Wl,-headerpad,0x1000", *segprot_flags,
            str(embed_o), str(anchor_o), "-o", str(out_dylib),
        ], check=True)
        subprocess.run(sign_cmd, check=True)


def copy_dm_tables(patched_dir: Path, extract_dir: Path | None, game_dir: Path, dst_dm: Path) -> None:
    dst_dm.mkdir(parents=True, exist_ok=True)
    for pat in ("*.fixups.tsv", "*.gates.tsv", "*.cuts.tsv", "*.obs.tsv", "nro.tsv"):
        for f in patched_dir.glob(pat):
            shutil.copy2(f, dst_dm / f.name)
    for src in (patched_dir / "shader_map.tsv", game_dir / "game.tsv", game_dir / "pso_manifest.tsv.gz"):
        if src.is_file():
            dst_name = "game_profile.tsv" if src.name == "game.tsv" else src.name
            shutil.copy2(src, dst_dm / dst_name)
    if extract_dir:
        nacp = extract_dir / "control.nacp"
        if nacp.is_file():
            shutil.copy2(nacp, dst_dm / "control.nacp")


def package_game(args: argparse.Namespace) -> Path:
    title_id = args.title_id.upper()
    game_dir = REPO / "dm/games" / title_id
    patched_dir = Path(args.patched).resolve()
    extract_dir = Path(args.extract).resolve() if args.extract else None
    msl_dir = Path(args.msl).resolve() if args.msl else None
    pso_dir = Path(args.pso).resolve() if args.pso else None
    romfs_src = Path(args.romfs).resolve() if args.romfs else None
    aoc_src = Path(args.dlc).resolve() if args.dlc else None

    is_update = bool(args.update or args.dlc)
    suffix = f"_v{args.version}.swupd" if is_update else ".swpkg"
    out_dir = Path(args.out).resolve()
    if out_dir.suffix not in (".swpkg", ".swupd"):
        out_dir = out_dir / f"{title_id}{suffix}"
    out_dir.mkdir(parents=True, exist_ok=True)

    # 1. Compile code/game.dylib (if patched modules provided)
    modules = args.modules.split() if args.modules else []
    if not modules and patched_dir.is_dir():
        modules = sorted(p.name.replace(".fixups.tsv", "") for p in patched_dir.glob("*.fixups.tsv"))
    has_dylib = False
    if modules and not args.skip_dylib:
        build_game_dylib(patched_dir, modules, out_dir / "code/game.dylib", title_id)
        has_dylib = True

    # 2. Copy dm tables
    if patched_dir.is_dir():
        copy_dm_tables(patched_dir, extract_dir, game_dir, out_dir / "dm")

    # 3. Extract 512x512 icon.png
    icon_src = Path(args.icon) if args.icon else (extract_dir / "icon.jpg" if extract_dir else None)
    has_icon = extract_icon_png(icon_src, out_dir / "icon.png")

    # 4. Copy shaders (msl/), pipeline archive (pso/), RomFS, and DLC (aoc/)
    if msl_dir and msl_dir.is_dir():
        shutil.copytree(msl_dir, out_dir / "msl", dirs_exist_ok=True)
    if pso_dir and pso_dir.is_dir():
        shutil.copytree(pso_dir, out_dir / "pso", dirs_exist_ok=True)
    if romfs_src and romfs_src.exists():
        if romfs_src.is_file():
            shutil.copy2(romfs_src, out_dir / "romfs.img")
        else:
            shutil.copytree(romfs_src, out_dir / "romfs", dirs_exist_ok=True)
    if aoc_src and aoc_src.is_dir():
        shutil.copytree(aoc_src, out_dir / "aoc", dirs_exist_ok=True)

    # 5. Write manifest.json or update_manifest.json
    if is_update:
        upd_manifest = {
            "title_id": title_id,
            "version": args.version,
            "kind": "dlc" if (args.dlc and not args.update) else "update",
            "notes": args.notes or "Generated by Switchitup pack_swpkg.py; preserves saves & settings.",
        }
        (out_dir / "update_manifest.json").write_text(json.dumps(upd_manifest, indent=2) + "\n", encoding="utf-8")
    else:
        manifest = {
            "title_id": title_id,
            "name": args.name,
            "publisher": args.publisher,
            "version": args.version,
            "icon": "icon.png" if has_icon else None,
            "modules": modules,
            "has_dylib": has_dylib,
        }
        (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    print(f"Switchitup package ready: {out_dir}")
    return out_dir


def main() -> None:
    ap = argparse.ArgumentParser(description="Build a Switchitup runtime .swpkg game or .swupd update/DLC package.")
    ap.add_argument("--title-id", required=True, help="16-hex-char Title ID (e.g. 0400486024DEC000)")
    ap.add_argument("--name", default="Switch Game", help="Display title")
    ap.add_argument("--publisher", default="Nintendo", help="Publisher name")
    ap.add_argument("--version", default="1.0.0", help="Game or update version (e.g. 1.1.1)")
    ap.add_argument("--patched", required=True, help="Path to rewritten/patched modules directory")
    ap.add_argument("--extract", help="Path to extracted game directory containing control.nacp and icon.jpg")
    ap.add_argument("--msl", help="Path to compiled Metal shader libraries directory")
    ap.add_argument("--pso", help="Optional path to prewarmed PSO archive directory")
    ap.add_argument("--romfs", help="Optional path to RomFS.img or romfs/ folder (omit if already on iPad)")
    ap.add_argument("--icon", help="Optional explicit icon JPEG/PNG path")
    ap.add_argument("--modules", help="Space-separated module names (default: auto-detect from *.fixups.tsv)")
    ap.add_argument("--update", action="store_true", help="Emit an incremental .swupd update package")
    ap.add_argument("--dlc", help="Optional path to extracted DLC (aoc/) folder to package as a .swupd")
    ap.add_argument("--notes", default="", help="Optional update notes")
    ap.add_argument("--skip-dylib", action="store_true", help="Skip compiling code/game.dylib (for dry-run/tests)")
    ap.add_argument("--out", required=True, help="Output directory or .swpkg/.swupd path")
    package_game(ap.parse_args())


if __name__ == "__main__":
    main()
