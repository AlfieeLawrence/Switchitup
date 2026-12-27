#!/usr/bin/env python3
"""Build the universal Switchitup.ipa on macOS or Windows/WSL2.

Builds Switchitup once as a standalone universal iPadOS runtime app without baking in
any single game's code or RomFS. Games are loaded dynamically at runtime from:
  Files > On My iPad > Switchitup > Games/<TitleID>/  (.swpkg packages)

Includes:
  - Universal ARM64 iOS 26 binary (Metal 4 host renderer + Switchitup SwiftUI launcher)
  - Switchitup AppIcon asset catalog (1024x1024 + iPad/iPhone sizes)
  - Ad-hoc code signature carrying com.apple.developer.kernel.increased-memory-limit

For direct stock iPadOS sideloading (outside FlekDeck/LiveContainer), pass one or more
--bundle-game <path/to/TitleID.swpkg> flags to embed their code/game.dylib into
Switchitup.app/Frameworks/swgame_<TitleID>.dylib so iPadOS signs them with the app.
"""
from __future__ import annotations
import argparse
import json
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

REPO = Path(__file__).resolve().parents[1]
IOS_DIR = REPO / "dm/ios"
HOST_DIR = REPO / "dm/host"
LINUX_HOST = REPO / "dm/tools/linux_host"
DEFAULT_ICON = IOS_DIR / "Resources/SwitchitupIcon.png"


def stage_app_icon(gen: Path, icon_png: Path) -> bool:
    if not icon_png.is_file():
        return False
    appicon = gen / "Assets.xcassets/AppIcon.appiconset"
    appicon.mkdir(parents=True, exist_ok=True)
    shutil.copy2(icon_png, appicon / "icon.png")
    contents = {
        "images": [
            {"filename": "icon.png", "idiom": "universal", "platform": "ios", "size": "1024x1024"}
        ],
        "info": {"author": "xcode", "version": 1},
    }
    (appicon / "Contents.json").write_text(json.dumps(contents, indent=2) + "\n", encoding="utf-8")
    return True


def sign_with_entitlements(app_dir: Path, td_path: Path, env: dict[str, str]) -> None:
    ent_plist = td_path / "Switchitup.entitlements"
    ent_plist.write_bytes(plistlib.dumps({"com.apple.developer.kernel.increased-memory-limit": True}))
    exe = app_dir / "DmIOS"
    subprocess.run(
        ["codesign", "--force", "-s", "-", "--entitlements", str(ent_plist), str(exe)],
        env=env, check=True,
    )


def build_universal_ipa(args: argparse.Namespace) -> Path:
    out_ipa = Path(args.out).resolve()
    out_ipa.parent.mkdir(parents=True, exist_ok=True)

    with tempfile.TemporaryDirectory(prefix="switchitup_ipa_") as td:
        td_path = Path(td)
        gen = IOS_DIR / "Gen"
        if gen.exists():
            shutil.rmtree(gen)
        gen.mkdir(parents=True, exist_ok=True)

        # Universal mode: minimal stub embed.S so no single game is baked into the app binary.
        (gen / "embed.S").write_text(".text\n.globl _sw_universal_host_marker\n_sw_universal_host_marker:\n  ret\n", encoding="utf-8")
        (gen / "dm").mkdir(parents=True, exist_ok=True)
        has_icon = stage_app_icon(gen, Path(args.icon) if args.icon else DEFAULT_ICON)

        env = os.environ.copy()
        if sys.platform != "darwin":
            env["PATH"] = f"{LINUX_HOST / 'bin'}:{env.get('PATH', '')}"
        env.setdefault("DM_DISPLAY_NAME", "Switchitup")
        env.setdefault("DM_BUNDLE_ID", args.bundle_id)
        env.setdefault("DM_APP_VERSION", args.version)
        env.setdefault("DM_SCHEME_NAME", "Switchitup")
        env.setdefault("DM_APP_CATEGORY", "public.app-category.games")
        env.setdefault("DM_SHOW_FPS", "NO")
        env.setdefault("DM_LANG", "en")
        env["DM_XCODE_OUTPUT_ROOT"] = str(td_path / "xcode_out")
        env["DM_COPY_GAME_RESOURCES"] = "NO"

        # Generate Gen/src, Gen/main, and Gen/dm.xcconfig via existing gen_build.py
        gen_res = subprocess.run(
            [sys.executable, str(IOS_DIR / "tools/gen_build.py"), str(HOST_DIR), str(gen)],
            cwd=IOS_DIR, env=env, capture_output=True, text=True, check=True,
        )
        icon_line = "DM_APPICON = AppIcon\n" if has_icon else "DM_APPICON =\n"
        (gen / "dm.xcconfig").write_text(gen_res.stdout + "\n" + icon_line, encoding="utf-8")

        app_dir = td_path / "xcode_out/Build/Products/Release-iphoneos/DmIOS.app"
        if sys.platform == "darwin":
            subprocess.run(["xcodegen", "generate"], cwd=IOS_DIR, env=env, check=True)
            subprocess.run([
                "xcodebuild", "-project", "DmIOS.xcodeproj", "-scheme", env["DM_SCHEME_NAME"],
                "-configuration", "Release", "-sdk", "iphoneos",
                "CODE_SIGNING_ALLOWED=NO", "CODE_SIGNING_REQUIRED=NO", "DM_COPY_GAME_RESOURCES=NO",
                f"DM_XCODE_OUTPUT_ROOT={td_path / 'xcode_out'}",
            ], cwd=IOS_DIR, env=env, check=True)
        else:
            subprocess.run(["xcodegen", "generate"], cwd=IOS_DIR, env=env, check=True)
            subprocess.run([
                "xcodebuild", "-project", "DmIOS.xcodeproj", "-scheme", env["DM_SCHEME_NAME"],
                "-configuration", "Release", "-destination", "generic/platform=iOS",
                "CODE_SIGNING_ALLOWED=NO", "DM_COPY_GAME_RESOURCES=NO",
                f"DM_XCODE_OUTPUT_ROOT={td_path / 'xcode_out'}", "build",
            ], cwd=IOS_DIR, env=env, check=True)

        # Ad-hoc sign with Increased Memory Limit entitlement so iPadOS grants full RAM budget
        sign_with_entitlements(app_dir, td_path, env)

        # Optionally bundle game dylibs into Frameworks/ for stock non-FlekDeck sideloading
        frameworks_dir = app_dir / "Frameworks"
        for pkg_arg in (args.bundle_game or []):
            pkg = Path(pkg_arg).resolve()
            dylib = pkg / "code/game.dylib"
            if not dylib.is_file():
                raise SystemExit(f"Missing code/game.dylib in {pkg}")
            tid = pkg.name.replace(".swpkg", "").upper()
            frameworks_dir.mkdir(parents=True, exist_ok=True)
            shutil.copy2(dylib, frameworks_dir / f"swgame_{tid}.dylib")

        # Pack unsigned Payload/Switchitup.app into .ipa
        payload_root = td_path / "ipa_stage"
        dst_app = payload_root / "Payload/Switchitup.app"
        shutil.copytree(app_dir, dst_app, symlinks=True)

        with zipfile.ZipFile(out_ipa, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=1) as zf:
            for p in sorted(payload_root.rglob("*")):
                if p.is_file() or p.is_symlink():
                    zf.write(p, p.relative_to(payload_root))

    print(f"Built universal Switchitup IPA: {out_ipa}")
    return out_ipa


def main() -> None:
    ap = argparse.ArgumentParser(description="Build universal Switchitup.ipa (macOS & Windows/WSL2).")
    ap.add_argument("--out", default="Switchitup.ipa", help="Output .ipa path")
    ap.add_argument("--bundle-id", default="com.switchitup.app", help="iOS bundle identifier")
    ap.add_argument("--version", default="1.0.0", help="App marketing version")
    ap.add_argument("--icon", help="Optional 1024x1024 PNG app icon path")
    ap.add_argument("--bundle-game", action="append", default=[],
                    help="Optional .swpkg folder whose code/game.dylib should be embedded in Frameworks/ for stock sideloading")
    build_universal_ipa(ap.parse_args())


if __name__ == "__main__":
    main()
