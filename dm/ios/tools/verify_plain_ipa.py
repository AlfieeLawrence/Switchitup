#!/usr/bin/env python3
"""Verify the expected contents of the universal, game-free Switchitup IPA."""
import argparse
import plistlib
import re
import stat
import sys
import zipfile
from pathlib import Path

APP = "Payload/Switchitup.app/"
FILES = {"DmIOS", "Info.plist", "PkgInfo", "Assets.car", "_CodeSignature/CodeResources", "dm/game_icon.png"}
DIRECTORIES = {"Payload/", APP, APP + "_CodeSignature/", APP + "dm/"}


def verify_ipa(path: Path) -> None:
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        names = [entry.filename for entry in entries]
        if len(names) != len(set(names)):
            raise ValueError("IPA contains duplicate entries")
        for entry in entries:
            name = entry.filename
            if stat.S_ISLNK(entry.external_attr >> 16):
                raise ValueError("IPA contains a symbolic link")
            if name in DIRECTORIES:
                continue
            if not name.startswith(APP):
                raise ValueError("IPA contains an unexpected entry")
            relative = name[len(APP):]
            if relative not in FILES and not re.fullmatch(r"AppIcon[0-9A-Za-z@.~_-]+\.png", relative):
                raise ValueError("IPA contains an unexpected entry")
        if APP + "DmIOS" not in names or APP + "Info.plist" not in names:
            raise ValueError("IPA is missing the app executable or Info.plist")
        info = plistlib.loads(archive.read(APP + "Info.plist"))
        if not isinstance(info, dict) or info.get("CFBundleExecutable") != "DmIOS" or "DMTitleID" in info:
            raise ValueError("IPA has unexpected app identity metadata")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    args = parser.parse_args()
    try:
        verify_ipa(args.ipa)
    except (OSError, ValueError, zipfile.BadZipFile, plistlib.InvalidFileException) as exc:
        print(f"Plain IPA verification failed: {exc}", file=sys.stderr)
        return 1
    print("Plain IPA layout verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
