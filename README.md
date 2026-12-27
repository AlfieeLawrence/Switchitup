# Switchitup

One universal iPadOS Nintendo Switch & Switch 2 game runtime and launcher — install **Switchitup.ipa** once, then load converted game packages (`.swpkg`) and incremental updates (`.swupd`) from the Files app or via the Windows Desktop Panel (`panel.bat`).

> **Attribution & Licence:** Switchitup is derived from `gamestopad` / `nxnative` and preserves the MIT Licence (see [`LICENSE`](LICENSE)) and all third-party licences under `dm/third_party/`. Bring your own legally dumped games and keys; this repository and its releases contain **no** Nintendo keys, firmware, game files, or Apple SDK files.

---

## Download a Prebuilt Release

Prebuilt unsigned `Switchitup.ipa` releases (ad-hoc signed with `com.apple.developer.kernel.increased-memory-limit`) are published under **[GitHub Releases](https://github.com/AlfieeLawrence/Switchitup/releases)**.

---

## Download & Build Locally

### 1. Clone the repository
```bash
git clone https://github.com/AlfieeLawrence/Switchitup.git
cd Switchitup
```

### 2. Build `Switchitup.ipa` on macOS (Xcode 26+)
```bash
brew install xcodegen
python3 scripts/build_switchitup_ipa.py --out dist/Switchitup.ipa
```

### 3. Build `Switchitup.ipa` on Windows (WSL2, no Mac required)
1. Install WSL2 Ubuntu 24.04 if you haven't already:
   ```powershell
   wsl --install -d Ubuntu-24.04
   ```
2. One-time Linux host toolchain setup inside WSL2 Ubuntu (see [`docs/windows.md`](docs/windows.md)):
   ```bash
   bash dm/tools/linux_host/setup.sh
   ```
3. Build the universal `Switchitup.ipa`:
   ```bash
   python3 scripts/build_switchitup_ipa.py --out dist/Switchitup.ipa
   ```

---

## Windows Desktop Panel (`panel.bat`)

Double-click **`panel.bat`** in the repository root (requires Python 3 on Windows — no extra pip packages required to launch):

- **Device Detection:** Automatically detects whether an iPad/iPhone is connected over USB and displays its status.
- **Setup Checks:** Verifies Python, WSL2 Ubuntu, the iOS cross-compile toolchain, and `pymobiledevice3` (optional for 1-click USB transfer).
- **Convert Games & Updates:** Converts your rewritten game files into Switchitup `.swpkg` packages (or incremental `.swupd` updates/DLC) with live progress and error output.
- **Manage & Push to iPad:** View converted packages, delete old ones, open the output folder, or push directly to your connected iPad into `Documents/Games/<TitleID>/`.
- **Build Universal IPA:** Build `Switchitup.ipa` locally from the Setup tab.

---

## Converting a Game Package from the Command Line

```bash
python3 scripts/pack_swpkg.py \
  --title-id 0400486024DEC000 \
  --name "The Legend of Zelda: Ocarina of Time" \
  --version 1.1.1 \
  --patched <patched_dir> \
  --extract <extract_dir> \
  --msl <msl_dir> \
  --out ./packages
```

Copy the resulting `<TitleID>.swpkg` folder into:
```
Files > On My iPad > Switchitup > Games/<TitleID>/
```
