#!/usr/bin/env python3
"""Repack an existing Switchitup.ipa with one or more converted games' small code/game.dylib
inside Payload/Switchitup.app/Frameworks/swgame_<TitleID>.dylib.

No 12-minute rebuild and no .p12 certificate required: when you import the repacked IPA
into FlekDeck / LiveContainer (or AltStore / SideStore / Sideloadly), the installer
automatically signs every dylib in Frameworks/ with its Apple Development certificate.
Large game data (romfs.img, msl/) remains in Documents/ or on your external USB/microSD drive.
"""
from __future__ import annotations
import argparse
import json
import sys
import zipfile
from pathlib import Path


def resolve_title_id(pkg_dir: Path) -> str:
    mfile = pkg_dir / "manifest.json"
    if mfile.is_file():
        try:
            tid = (json.loads(mfile.read_text(encoding="utf-8")).get("title_id") or "").strip()
            if tid:
                return tid.upper()
        except Exception:
            pass
    return pkg_dir.name.replace(".swpkg", "").upper()


def bundle_game_code(base_ipa: Path, packages: list[Path], out_ipa: Path) -> list[tuple[str, int]]:
    if not base_ipa.is_file():
        raise FileNotFoundError(f"Base IPA not found: {base_ipa}")
    dylibs: dict[str, Path] = {}
    for pkg in packages:
        dylib = pkg / "code/game.dylib"
        if not dylib.is_file():
            continue
        tid = resolve_title_id(pkg)
        arcname = f"Payload/Switchitup.app/Frameworks/swgame_{tid}.dylib"
        dylibs[arcname] = dylib
    if not dylibs:
        raise ValueError("No packages containing code/game.dylib were provided.")

    out_ipa.parent.mkdir(parents=True, exist_ok=True)
    tmp_out = out_ipa.with_suffix(out_ipa.suffix + ".tmp")
    added: list[tuple[str, int]] = []
    try:
        with zipfile.ZipFile(base_ipa, "r") as zin, zipfile.ZipFile(tmp_out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as zout:
            for item in zin.infolist():
                if item.filename in dylibs:
                    continue
                zout.writestr(item, zin.read(item.filename))
            for arcname, dylib in sorted(dylibs.items()):
                zi = zipfile.ZipInfo(arcname)
                zi.compress_type = zipfile.ZIP_DEFLATED
                zi.external_attr = 0o100755 << 16
                data = dylib.read_bytes()
                zout.writestr(zi, data)
                added.append((arcname, len(data)))
        tmp_out.replace(out_ipa)
    except Exception:
        if tmp_out.exists():
            tmp_out.unlink()
        raise
    return added


def main() -> None:
    ap = argparse.ArgumentParser(description="Embed .swpkg code/game.dylib into an existing Switchitup.ipa for FlekDeck auto-signing.")
    ap.add_argument("--ipa", required=True, help="Existing Switchitup.ipa path")
    ap.add_argument("--out", required=True, help="Output .ipa path (may be the same as --ipa)")
    ap.add_argument("packages", nargs="+", help="One or more .swpkg folders")
    args = ap.parse_args()
    added = bundle_game_code(Path(args.ipa).resolve(), [Path(p).resolve() for p in args.packages], Path(args.out).resolve())
    for arcname, sz in added:
        print(f"  + {arcname} ({sz:,} bytes)")
    print(f"Packed {len(added)} game code dylib(s) into {args.out}")


if __name__ == "__main__":
    main()
