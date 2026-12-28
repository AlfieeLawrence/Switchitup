"""Exercise automatic game-code staging and shared-copy removal."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SWIFTC = shutil.which("swiftc")


@unittest.skipUnless(SWIFTC, "requires swiftc")
class StagedGameCodeTests(unittest.TestCase):
    def test_signed_code_is_preserved(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "staged-game-code-check"
            compile_result = subprocess.run(
                [SWIFTC, "-O", "-whole-module-optimization", "-parse-as-library", "-o", str(exe),
                 str(ROOT / "dm/ios/Sources/SwitchStagedGameCode.swift"),
                 str(ROOT / "dm/ios/tests/switch_staged_game_code_check.swift")],
                capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            result = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Staged game code checks passed", result.stdout)
