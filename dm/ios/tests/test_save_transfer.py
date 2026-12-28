"""Exercise the actual save transfer implementation without game data."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SWIFTC = shutil.which("swiftc")


@unittest.skipUnless(SWIFTC, "requires swiftc")
class SaveTransferTests(unittest.TestCase):
    def test_verified_copy_and_failure_cases(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            exe = root / "save-transfer-check"
            compile_result = subprocess.run(
                [SWIFTC, "-swift-version", "5", "-parse-as-library", "-o", str(exe),
                 str(ROOT / "dm/ios/Sources/SwitchSaveTransfer.swift"),
                 str(ROOT / "dm/ios/tests/switch_save_transfer_check.swift")],
                capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            result = subprocess.run([str(exe), str(root)], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("save transfer checks passed", result.stdout)

    def test_user_colour_preferences(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "user-preferences-check"
            compile_result = subprocess.run(
                [SWIFTC, "-swift-version", "5", "-parse-as-library", "-o", str(exe),
                 str(ROOT / "dm/ios/Sources/SwitchUserPreferences.swift"),
                 str(ROOT / "dm/ios/tests/switch_user_preferences_check.swift")],
                capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            result = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("user preference checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
