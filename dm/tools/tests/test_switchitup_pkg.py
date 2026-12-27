"""Unit tests for Switchitup's .swpkg game packager and .swupd update/DLC packager."""
import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from PIL import Image

REPO = Path(__file__).resolve().parents[3]
PACK = REPO / "scripts/pack_swpkg.py"


class SwitchitupPackageTests(unittest.TestCase):
    def test_pack_swpkg_and_swupd_preserve_structure(self):
        with tempfile.TemporaryDirectory() as td:
            td = Path(td)
            patched = td / "patched"
            extract = td / "extract"
            msl = td / "msl"
            out = td / "out"
            patched.mkdir(); extract.mkdir(); msl.mkdir(); out.mkdir()

            (patched / "main.fixups.tsv").write_text("# TEXT_END 0x4000\n")
            (patched / "shader_map.tsv").write_text("key\tval\n")
            (extract / "control.nacp").write_bytes(b"\x00" * 16)
            Image.new("RGB", (256, 256), (14, 165, 233)).save(extract / "icon.jpg", "JPEG")
            (msl / "shader.img").write_bytes(b"MSLIMG")

            # Build .swpkg (skip dylib compilation since no iOS SDK on generic Linux CI)
            r = subprocess.run([
                sys.executable, str(PACK),
                "--title-id", "0400486024DEC000",
                "--name", "The Legend of Zelda: Ocarina of Time",
                "--version", "1.1.1",
                "--patched", str(patched),
                "--extract", str(extract),
                "--msl", str(msl),
                "--skip-dylib",
                "--out", str(out),
            ], capture_output=True, text=True, check=True)

            pkg = out / "0400486024DEC000.swpkg"
            self.assertTrue((pkg / "manifest.json").is_file(), r.stdout + r.stderr)
            man = json.loads((pkg / "manifest.json").read_text())
            self.assertEqual(man["title_id"], "0400486024DEC000")
            self.assertEqual(man["version"], "1.1.1")
            self.assertEqual(man["icon"], "icon.png")
            self.assertEqual(man["modules"], ["main"])
            with Image.open(pkg / "icon.png") as im:
                self.assertEqual(im.size, (512, 512))
            self.assertTrue((pkg / "dm/game_profile.tsv").is_file())
            self.assertTrue((pkg / "dm/control.nacp").is_file())
            self.assertTrue((pkg / "msl/shader.img").is_file())

            # Build .swupd incremental update package
            dlc = td / "dlc_aoc"
            dlc.mkdir()
            (dlc / "pack1.bin").write_bytes(b"DLC")
            subprocess.run([
                sys.executable, str(PACK),
                "--title-id", "0400486024DEC000",
                "--version", "1.1.3",
                "--patched", str(patched),
                "--dlc", str(dlc),
                "--update",
                "--skip-dylib",
                "--out", str(out),
            ], capture_output=True, text=True, check=True)

            upd = out / "0400486024DEC000_v1.1.3.swupd"
            self.assertTrue((upd / "update_manifest.json").is_file())
            uman = json.loads((upd / "update_manifest.json").read_text())
            self.assertEqual(uman["title_id"], "0400486024DEC000")
            self.assertEqual(uman["version"], "1.1.3")
            self.assertEqual(uman["kind"], "update")
            self.assertTrue((upd / "aoc/pack1.bin").is_file())


if __name__ == "__main__":
    unittest.main()
