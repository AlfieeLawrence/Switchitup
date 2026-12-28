#!/usr/bin/env python3
"""Switchitup Game & Update/DLC Packager (Windows/WSL2 & macOS, NO Mac required).

Packages a converted Nintendo Switch / Switch 2 game into a runtime .swpkg folder
that Switchitup.ipa loads directly from Documents/Games/<TitleID>/ without reinstalling
the app:
  <TitleID>.swpkg/
    manifest.json          Title metadata (title_id, name, publisher, version, modules)
    icon.png               512x512 PNG extracted from the game's Control NCA / NUP
    code/game.dylib        ARM64 iOS Mach-O dylib containing the rewritten __TEXT/__DM*W
                           segments + sw_game_mach_header() anchor (ad-hoc signed)
    dm/                    game_profile.tsv, control.nacp, shader_map.tsv,
                           *.fixups.tsv, *.gates.tsv, *.cuts.tsv, *.obs.tsv, pso_manifest.tsv
    msl/                   Compiled Metal shader .img libraries
    pso/                   Optional prewarmed pipeline archive
    romfs.img              Separate RomFS image (optional / skippable with --no-romfs)

Supports two modes:
  1. Simple mode:  --build-dir /path/to/<TitleID>_build   (or --input <file-or-dir>)
     Automatically detects Title ID, version, patched_v*/ modules, extract/v*/,
     shader/ios/ Metal shader images, profile/<TitleID>/, and game name/publisher.
  2. Advanced mode: --title-id ... --patched ... [--extract ...] [--msl ...] [--romfs ...]
"""
from __future__ import annotations
import argparse
import json
import os
import re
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

TID_RE = re.compile(r"([0-9A-Fa-f]{16})")


def parse_nacp_metadata(nacp_path: Path) -> tuple[str | None, str | None, str | None]:
    """Read (title, publisher, display_version) from a Nintendo control.nacp binary."""
    if not nacp_path or not nacp_path.is_file():
        return None, None, None
    try:
        data = nacp_path.read_bytes()
        if len(data) < 0x3070:
            return None, None, None
        title = None
        pub = None
        for lang_idx in range(16):
            off = lang_idx * 0x300
            t = data[off:off + 0x200].split(b"\x00", 1)[0].decode("utf-8", errors="ignore").strip()
            p = data[off + 0x200:off + 0x300].split(b"\x00", 1)[0].decode("utf-8", errors="ignore").strip()
            if t and not title:
                title = t
            if p and not pub:
                pub = p
            if title and pub:
                break
        ver = data[0x3060:0x3070].split(b"\x00", 1)[0].decode("utf-8", errors="ignore").strip() or None
        return title, pub, ver
    except Exception:
        return None, None, None


def inspect_build_dir(build_dir: Path) -> dict:
    """Auto-discover Title ID, patched modules, extract dir, Metal shaders, profile & RomFS."""
    info: dict = {
        "build_dir": str(build_dir),
        "title_id": "",
        "name": "",
        "publisher": "Nintendo",
        "version": "1.0.0",
        "patched": None,
        "extract": None,
        "msl": None,
        "romfs": None,
        "profile_dir": None,
        "icon": None,
        "modules": [],
    }
    if not build_dir.is_dir():
        return info

    m = TID_RE.search(build_dir.name)
    if m:
        info["title_id"] = m.group(1).upper()

    # Profile dir: profile/<TitleID>
    prof_root = build_dir / "profile"
    if prof_root.is_dir():
        for child in sorted(prof_root.iterdir()):
            if child.is_dir() and TID_RE.fullmatch(child.name):
                info["profile_dir"] = str(child)
                if not info["title_id"]:
                    info["title_id"] = child.name.upper()
                break

    # Patched modules dir: patched_v* or patched
    patched_candidates = sorted(
        [p for p in build_dir.iterdir() if p.is_dir() and (p.name == "patched" or p.name.startswith("patched_"))],
        key=lambda p: p.stat().st_mtime,
        reverse=True,
    )
    if patched_candidates:
        pdir = patched_candidates[0]
        info["patched"] = str(pdir)
        info["modules"] = sorted(f.name.replace(".fixups.tsv", "") for f in pdir.glob("*.fixups.tsv"))
        info["package_version"] = pdir.name.removeprefix("patched_") if pdir.name.startswith("patched_") else ""

    # Extract dir: extract/v* or extract
    ext_root = build_dir / "extract"
    if ext_root.is_dir():
        ext_subs = sorted([p for p in ext_root.iterdir() if p.is_dir()], key=lambda p: p.stat().st_mtime, reverse=True)
        edir = ext_subs[0] if ext_subs else ext_root
        info["extract"] = str(edir)
        for rname in ("RomFS.img", "romfs.img", "romfs"):
            if (edir / rname).exists():
                info["romfs"] = str(edir / rname)
                break
        for iname in ("icon.jpg", "icon.png", "icon_AmericanEnglish.dat"):
            if (edir / iname).is_file():
                info["icon"] = str(edir / iname)
                break
        nacp_t, nacp_p, nacp_v = parse_nacp_metadata(edir / "control.nacp")
        if nacp_t:
            info["name"] = nacp_t
        if nacp_p:
            info["publisher"] = nacp_p
        if nacp_v:
            info["version"] = nacp_v
            info["display_version_known"] = True

    # Metal shaders: shader/ios or ios_msl or msl
    for srel in ("shader/ios", "ios_msl", "msl"):
        sdir = build_dir / srel
        if sdir.is_dir() and any(sdir.glob("*.img")):
            info["msl"] = str(sdir)
            break

    # Display version from the profile's build rows (build<TAB>v<N><TAB><display version>)
    if not info.get("display_version_known"):
        pv = info.get("package_version") or ""
        prof = Path(info["profile_dir"]) if info.get("profile_dir") else None
        cands = [prof / "game.tsv"] if prof else []
        if info["title_id"]:
            cands.append(REPO / "dm/games" / info["title_id"] / "game.tsv")
        for gtsv in cands:
            if not pv or not gtsv.is_file():
                continue
            for line in gtsv.read_text(encoding="utf-8", errors="ignore").splitlines():
                parts = line.split("	")
                if len(parts) >= 3 and parts[0] == "build" and parts[1] == pv and parts[2].strip():
                    info["version"] = parts[2].strip()
                    break
            if info["version"] != "1.0.0":
                break

    # Fallback name from dm/games/<TitleID>/game.tsv or known Title IDs
    if not info["name"] and info["title_id"]:
        gtsv = REPO / "dm/games" / info["title_id"] / "game.tsv"
        if gtsv.is_file():
            for line in gtsv.read_text(encoding="utf-8", errors="ignore").splitlines():
                if line.startswith("name\t") or line.startswith("title\t"):
                    info["name"] = line.split("\t", 1)[1].strip()
                    break
        if not info["name"]:
            info["name"] = f"Switch Title {info['title_id']}"

    return info


def extract_icon_png(src_icon: Path | None, dst_png: Path, size: int = 512) -> bool:
    if not src_icon or not src_icon.is_file():
        return False
    try:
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
    except Exception:
        shutil.copy2(src_icon, dst_png)
        return True


def has_code_signature(path: Path) -> bool:
    """True when a thin arm64 Mach-O file carries an LC_CODE_SIGNATURE load command."""
    import struct
    try:
        data = path.read_bytes()
    except OSError:
        return False
    if len(data) < 32:
        return False
    magic, _cpu, _sub, _ft, ncmds, _sz, _fl, _res = struct.unpack_from("<8I", data, 0)
    if magic != 0xFEEDFACF:
        return False
    off = 32
    for _ in range(ncmds):
        if off + 8 > len(data):
            return False
        cmd, size = struct.unpack_from("<2I", data, off)
        if size < 8:
            return False
        if cmd == 0x1D:
            _doff, dsize = struct.unpack_from("<2I", data, off + 8)
            return dsize > 0
        off += size
    return False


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
            sdk = str(hostcfg.sdk_path("iphoneos", env))
            usr = hostcfg.swift_usr(env)
            lld = hostcfg.root(env) / "darwin/bin/ld64.lld"
            clang = [str(usr / "bin/clang")]
            link_extra = [f"--ld-path={lld}", "-fuse-ld=lld", "-resource-dir", str(hostcfg.device_runtime(env))]
            # The Linux host's codesign stand-in (dm/tools/linux_host/bin/codesign -> apple_tools.py),
            # the same ad-hoc signing Switchitup.ipa gets. Called through apple_tools.py because a
            # Windows checkout stores the bin/ links as plain files holding the link target.
            signer = LINUX_HOST / "apple_tools.py"
            if not signer.is_file():
                raise SystemExit(f"Error: signing tool not found: {signer}")
            sign_cmd = [sys.executable, str(signer), "codesign", "--force", "-s", "-", str(out_dylib)]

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
        signed = subprocess.run(sign_cmd, capture_output=True, text=True)
        if signed.returncode != 0:
            raise SystemExit(f"Error: signing {out_dylib.name} failed (exit {signed.returncode}): "
                             f"{(signed.stderr or signed.stdout).strip()}")
        if not has_code_signature(out_dylib):
            raise SystemExit(f"Error: {out_dylib} has no code signature after signing; refusing to package it.")
        print(f"Signed {out_dylib.name} (ad-hoc code signature present).")


PROFILE_TABLES = ("shader_map.tsv", "c1_full.tsv", "cb_extent.tsv", "shader_pairs.tsv", "pso_pairs.tsv")


def find_profile_dir(title_id: str, patched_dir: Path | None, build_dir: Path | None = None) -> Path | None:
    """Locate <build>/profile/<TitleID>/ when the caller passed only --patched (advanced panel mode,
    scripts/convert_swpkg.py). The patched modules live in <build>/patched_v*/ or <build>/patched/,
    so the build folder is the patched folder's parent; also accept the profile folder itself or a
    profile/ folder given directly."""
    tid = (title_id or "").upper()
    roots: list[Path] = []
    if build_dir:
        roots.append(build_dir)
    if patched_dir:
        roots += [patched_dir, patched_dir.parent, patched_dir.parent.parent]
    for root in roots:
        cands = [root / "profile" / tid, root / tid, root]
        if (root / "profile").is_dir():
            cands += [c for c in sorted((root / "profile").iterdir()) if c.is_dir() and c.name.upper() == tid]
        for c in cands:
            if not c.is_dir():
                continue
            if c.name.upper() == tid and ((c / "game.tsv").is_file() or any((c / t).is_file() for t in PROFILE_TABLES)):
                return c.resolve()
            if c == root and (c / "shader_map.tsv").is_file() and (c / "game.tsv").is_file():
                return c.resolve()
    return None


def copy_dm_tables(patched_dir: Path, extract_dir: Path | None, profile_dir: Path | None,
                   game_dir: Path, dst_dm: Path) -> None:
    dst_dm.mkdir(parents=True, exist_ok=True)
    for pat in ("*.fixups.tsv", "*.gates.tsv", "*.cuts.tsv", "*.obs.tsv", "nro.tsv"):
        for f in patched_dir.glob(pat):
            shutil.copy2(f, dst_dm / f.name)
    for src in (patched_dir / "shader_map.tsv", game_dir / "game.tsv", game_dir / "pso_manifest.tsv.gz"):
        if src.is_file():
            dst_name = "game_profile.tsv" if src.name == "game.tsv" else src.name
            shutil.copy2(src, dst_dm / dst_name)
    if profile_dir and profile_dir.is_dir():
        for f in profile_dir.iterdir():
            if f.is_file():
                dst_name = "game_profile.tsv" if f.name == "game.tsv" else f.name
                shutil.copy2(f, dst_dm / dst_name)
    if extract_dir:
        nacp = extract_dir / "control.nacp"
        if nacp.is_file():
            shutil.copy2(nacp, dst_dm / "control.nacp")


def copy_or_link(src: Path, dst: Path, link_large: bool = False) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists() or dst.is_symlink():
        dst.unlink()
    if link_large:
        try:
            os.link(src, dst)
            return
        except OSError:
            os.symlink(src, dst)
            return
    shutil.copy2(src, dst)


def package_game(args: argparse.Namespace) -> Path:
    auto = {}
    if args.build_dir:
        auto = inspect_build_dir(Path(args.build_dir).resolve())
    elif args.input:
        inp = Path(args.input).resolve()
        if inp.is_dir():
            auto = inspect_build_dir(inp)
        else:
            # Original .nup/.xci/.nsp: look for an existing cached build in ~/gamestopad-builds
            m = TID_RE.search(inp.name)
            if m:
                tid_guess = m.group(1).upper()
                cached = Path.home() / "gamestopad-builds" / f"{tid_guess}_build"
                if cached.is_dir():
                    print(f"Reusing cached WSL2 build: {cached}")
                    auto = inspect_build_dir(cached)

    title_id = (args.title_id or auto.get("title_id") or "").upper()
    if not title_id:
        raise SystemExit("Error: could not auto-detect --title-id. Pass --title-id <16-hex>.")

    name = args.name or auto.get("name") or f"Switch Title {title_id}"
    publisher = args.publisher or auto.get("publisher") or "Nintendo"
    version = args.version or auto.get("version") or "1.0.0"

    game_dir = REPO / "dm/games" / title_id
    patched_path = args.patched or auto.get("patched")
    if not patched_path:
        raise SystemExit("Error: no patched modules directory found. Pass --patched or --build-dir.")
    patched_dir = Path(patched_path).resolve()

    extract_dir = Path(args.extract or auto["extract"]).resolve() if (args.extract or auto.get("extract")) else None
    profile_dir = Path(auto["profile_dir"]).resolve() if auto.get("profile_dir") else None
    if profile_dir is None:
        # Called with --patched only (no --build-dir): still pick up <build>/profile/<TitleID>/,
        # which holds shader_map.tsv, c1_full.tsv, cb_extent.tsv, shader_pairs.tsv and pso_pairs.tsv.
        profile_dir = find_profile_dir(title_id, patched_dir)
        if profile_dir:
            print(f"Using profile tables from {profile_dir}")
    msl_dir = None if args.no_msl else (Path(args.msl or auto["msl"]).resolve() if (args.msl or auto.get("msl")) else None)
    pso_dir = Path(args.pso).resolve() if args.pso else None
    romfs_src = None if args.no_romfs else (Path(args.romfs or auto["romfs"]).resolve() if (args.romfs or auto.get("romfs")) else None)
    aoc_src = Path(args.dlc).resolve() if args.dlc else None

    is_update = bool(args.update or args.dlc)
    suffix = f"_v{version}.swupd" if is_update else ".swpkg"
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
        print(f"Compiling ARM64 iOS code/game.dylib for {title_id} ({', '.join(modules)})...")
        build_game_dylib(patched_dir, modules, out_dir / "code/game.dylib", title_id)
        has_dylib = True

    # 2. Copy dm tables
    if patched_dir.is_dir():
        copy_dm_tables(patched_dir, extract_dir, profile_dir, game_dir, out_dir / "dm")

    # 3. Extract 512x512 icon.png
    icon_src = Path(args.icon) if args.icon else (Path(auto["icon"]) if auto.get("icon") else (extract_dir / "icon.jpg" if extract_dir else None))
    has_icon = extract_icon_png(icon_src, out_dir / "icon.png")

    # 4. Copy or link shaders (msl/), pipeline archive (pso/), RomFS, and DLC (aoc/)
    if msl_dir and msl_dir.is_dir():
        dst_msl = out_dir / "msl"
        dst_msl.mkdir(parents=True, exist_ok=True)
        for f in msl_dir.iterdir():
            if f.is_file() and f.suffix == ".img":
                copy_or_link(f, dst_msl / f.name, link_large=args.link_large)
    if pso_dir and pso_dir.is_dir():
        shutil.copytree(pso_dir, out_dir / "pso", dirs_exist_ok=True)
    if romfs_src and romfs_src.exists():
        if romfs_src.is_file():
            copy_or_link(romfs_src, out_dir / "romfs.img", link_large=args.link_large)
        else:
            shutil.copytree(romfs_src, out_dir / "romfs", dirs_exist_ok=True)
    if aoc_src and aoc_src.is_dir():
        shutil.copytree(aoc_src, out_dir / "aoc", dirs_exist_ok=True)

    # 5. Write manifest.json or update_manifest.json
    if is_update:
        upd_manifest = {
            "title_id": title_id,
            "version": version,
            "kind": "dlc" if (args.dlc and not args.update) else "update",
            "notes": args.notes or "Generated by Switchitup pack_swpkg.py; preserves saves & settings.",
        }
        (out_dir / "update_manifest.json").write_text(json.dumps(upd_manifest, indent=2) + "\n", encoding="utf-8")
    else:
        manifest = {
            "title_id": title_id,
            "name": name,
            "publisher": publisher,
            "version": version,
            "icon": "icon.png" if has_icon else None,
            "modules": modules,
            "has_dylib": has_dylib,
            "has_msl": bool(msl_dir and msl_dir.is_dir()),
            "has_romfs": bool(romfs_src and romfs_src.exists()),
        }
        (out_dir / "manifest.json").write_text(json.dumps(manifest, indent=2) + "\n", encoding="utf-8")

    # A full game package without dm/shader_map.tsv crashes at launch ("cannot read the shader map"),
    # so refuse to produce one. An update (.swupd) is merged into an installed game and may
    # legitimately carry only changed files, so there it is only a warning.
    dm_out = out_dir / "dm"
    if not (dm_out / "shader_map.tsv").is_file():
        where = f"profile folder {profile_dir}" if profile_dir else "no profile/<TitleID>/ folder was found next to the patched modules"
        if is_update:
            print(f"Warning: update package {out_dir.name} has no dm/shader_map.tsv ({where}); "
                  "the installed game keeps its existing shader map.")
        else:
            raise SystemExit(f"Error: full game package {out_dir} is missing dm/shader_map.tsv ({where}). "
                             f"Expected it in <build>/profile/{title_id}/. Refusing to write a package that would crash at launch.")
    missing = [t for t in PROFILE_TABLES if not (dm_out / t).is_file()]
    if missing:
        print(f"Note: optional profile tables not present in {out_dir.name}/dm: {', '.join(missing)}")

    print(f"Switchitup package ready: {out_dir}")
    return out_dir


def main() -> None:
    ap = argparse.ArgumentParser(description="Build a Switchitup runtime .swpkg game or .swupd update/DLC package.")
    ap.add_argument("--build-dir", help="Auto-detect everything from a cached *_build directory (e.g. ~/gamestopad-builds/<TID>_build)")
    ap.add_argument("--input", help="Original game file (.nup/.xci/.nsp) or cached build directory")
    ap.add_argument("--inspect", action="store_true", help="Print auto-detected JSON metadata for --build-dir and exit")
    ap.add_argument("--title-id", help="16-hex-char Title ID (auto-detected with --build-dir)")
    ap.add_argument("--name", help="Display title (auto-detected from control.nacp or game.tsv)")
    ap.add_argument("--publisher", help="Publisher name")
    ap.add_argument("--version", help="Game or update version (e.g. 1.1.1)")
    ap.add_argument("--patched", help="Path to rewritten/patched modules directory")
    ap.add_argument("--extract", help="Path to extracted game directory containing control.nacp and icon.jpg")
    ap.add_argument("--msl", help="Path to compiled Metal shader libraries directory")
    ap.add_argument("--pso", help="Optional path to prewarmed PSO archive directory")
    ap.add_argument("--romfs", help="Optional path to RomFS.img or romfs/ folder")
    ap.add_argument("--no-romfs", action="store_true", help="Omit RomFS.img (e.g. when already on iPad or testing)")
    ap.add_argument("--no-msl", action="store_true", help="Omit Metal shader .img files (e.g. metadata/dylib only)")
    ap.add_argument("--link-large", action="store_true", help="Hardlink/symlink large .img files instead of copying")
    ap.add_argument("--icon", help="Optional explicit icon JPEG/PNG path")
    ap.add_argument("--modules", help="Space-separated module names (default: auto-detect from *.fixups.tsv)")
    ap.add_argument("--update", action="store_true", help="Emit an incremental .swupd update package")
    ap.add_argument("--dlc", help="Optional path to extracted DLC (aoc/) folder to package as a .swupd")
    ap.add_argument("--notes", default="", help="Optional update notes")
    ap.add_argument("--skip-dylib", action="store_true", help="Skip compiling code/game.dylib (for dry-run/tests)")
    ap.add_argument("--out", help="Output directory or .swpkg/.swupd path")
    args = ap.parse_args()
    if args.inspect:
        target = Path(args.build_dir or args.input or ".").resolve()
        print(json.dumps(inspect_build_dir(target), indent=2))
        return
    if not args.out:
        ap.error("--out is required unless --inspect is set")
    package_game(args)


if __name__ == "__main__":
    main()
