"""Check the universal IPA's game-free archive policy with synthetic files."""
import importlib.util
from pathlib import Path
import plistlib
import stat
import tempfile
import unittest
import zipfile

SCRIPT = Path(__file__).resolve().parents[1] / "tools" / "verify_plain_ipa.py"
spec = importlib.util.spec_from_file_location("verify_plain_ipa", SCRIPT)
verify = importlib.util.module_from_spec(spec)
spec.loader.exec_module(verify)


class PlainIpaTests(unittest.TestCase):
    def make_ipa(self, path, extra=(), info=None):
        if info is None:
            info = {"CFBundleExecutable": "DmIOS"}
        with zipfile.ZipFile(path, "w") as archive:
            archive.writestr(verify.APP + "DmIOS", b"host")
            archive.writestr(verify.APP + "Info.plist", plistlib.dumps(info))
            for name in extra:
                archive.writestr(name, b"fixture")

    def test_plain_app_layout(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "plain.ipa"
            self.make_ipa(path, (verify.APP + "Assets.car", verify.APP + "AppIcon76x76@2x~ipad.png", verify.APP + "dm/game_icon.png",
                                 verify.APP + "_CodeSignature/CodeResources"))
            verify.verify_ipa(path)

    def test_rejects_game_payloads_and_other_apps(self):
        for name in ("Frameworks/swgame_0400.dylib", "romfs.img", "dm/game_profile.tsv",
                     "msl/shader.metallib", "../outside"):
            with self.subTest(name=name), tempfile.TemporaryDirectory() as tmp:
                path = Path(tmp) / "game.ipa"
                self.make_ipa(path, (verify.APP + name,))
                with self.assertRaises(ValueError):
                    verify.verify_ipa(path)

    def test_rejects_game_specific_identity(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "game.ipa"
            self.make_ipa(path, info={"CFBundleExecutable": "DmIOS", "DMTitleID": "fixture"})
            with self.assertRaises(ValueError):
                verify.verify_ipa(path)

    def test_rejects_symbolic_links(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "link.ipa"
            self.make_ipa(path)
            link = zipfile.ZipInfo(verify.APP + "Assets.car")
            link.create_system = 3
            link.external_attr = (stat.S_IFLNK | 0o777) << 16
            with zipfile.ZipFile(path, "a") as archive:
                archive.writestr(link, "fixture")
            with self.assertRaises(ValueError):
                verify.verify_ipa(path)


if __name__ == "__main__":
    unittest.main()
