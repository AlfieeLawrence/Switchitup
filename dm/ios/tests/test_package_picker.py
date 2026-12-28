"""Exercise package-picker selection across dismissal and cancellation."""
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[3]
SWIFTC = shutil.which("swiftc")


@unittest.skipUnless(SWIFTC, "requires swiftc")
class PackagePickerTests(unittest.TestCase):
    def test_selection_survives_dismissal(self):
        with tempfile.TemporaryDirectory() as tmp:
            exe = Path(tmp) / "package-picker-check"
            compile_result = subprocess.run(
                [SWIFTC, "-O", "-whole-module-optimization", "-parse-as-library", "-o", str(exe),
                 str(ROOT / "dm/ios/Sources/SwitchPackagePickerState.swift"),
                 str(ROOT / "dm/ios/tests/switch_package_picker_check.swift")],
                capture_output=True, text=True, timeout=120,
            )
            self.assertEqual(compile_result.returncode, 0, compile_result.stdout + compile_result.stderr)
            result = subprocess.run([str(exe)], capture_output=True, text=True, timeout=60)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Package picker state checks passed", result.stdout)


if __name__ == "__main__":
    unittest.main()
