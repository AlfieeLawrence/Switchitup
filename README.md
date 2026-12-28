# Switchitup

One universal iPadOS Nintendo Switch & Switch 2 game runtime and launcher — install **Switchitup.ipa** once, then load converted game packages (`.swpkg`) and incremental updates (`.swupd`) from the Files app or via the Windows Desktop Panel (`panel.bat`).

> **Attribution & Licence:** Switchitup is derived from `gamestopad` / `nxnative` and preserves the MIT Licence (see [`LICENSE`](LICENSE)) and all third-party licences under `dm/third_party/`. Bring your own legally dumped games and keys; this repository and its releases contain **no** Nintendo keys, firmware, game files, or Apple SDK files.

---

## Download a Prebuilt Release

Prebuilt unsigned `Switchitup.ipa` releases (ad-hoc signed with `com.apple.developer.kernel.increased-memory-limit`) are published under **[GitHub Releases](https://github.com/AlfieeLawrence/Switchitup/releases)**.

The **Build & Release Switchitup IPA** Actions workflow builds and verifies a plain IPA. Manual runs only upload a workflow artifact unless **Publish or update the release** is selected; pushing a `v*` tag also publishes a release.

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

---

## Playing Games Directly from External Storage (USB Drives, SSDs & microSD Cards)

Switchitup supports playing converted `.swpkg` games directly from external USB-C drives, portable SSDs, and microSD cards in a USB-C card reader without copying gigabytes of data onto your iPad:

1. **Copy your `.swpkg` folder onto the external drive** (use **Copy to External Drive…** in the Windows Desktop Panel, or copy the `<TitleID>.swpkg` folder onto an exFAT/APFS USB drive or microSD card).
2. **Plug the drive or card reader into your iPad** over USB-C.
3. In Switchitup, choose **Add Game → Play from External Drive (In Place)** (or **Settings → Saves & Storage Location → Add Game from External Drive**). In Files, tap the `.swpkg` folder to enter it, then tap **Open** at the top right. To copy it instead, choose **Import to iPad Storage** and select the folder the same way.
4. **What stays on the drive vs iPad:** Large game data (`romfs.img`) and converted shaders (`msl/`) are read directly from the external drive. Only the small signed `code/game.dylib`, icon, manifest, and `dm/` metadata are cached locally in `Documents/ExternalCache/<TitleID>/`.
5. **Saves & per-game pipeline caches:** Saves (`Documents/Saves/User 1/<TitleID>/`, `User 2/<TitleID>/`, and so on) and each game's separate pipeline cache (`Documents/PipelineCache/<TitleID>/`) stay on the iPad by default. Internal and external copies share that cache when they have the same title ID, but shader preparation may still run again. Caches can be large. On an external game's page you can optionally toggle **Pipeline Cache Location** to store its cache on the external drive (`switchitup_cache/` inside the `.swpkg`) to save iPad space.
6. **Moving games safely:** Open any game's page and select **Move Game to External Drive…** or **Move Game to iPad Storage…** to copy with free-space checks, live progress, cancellation (**B**), and full file verification before removing the original — while preserving saves and pipeline caches.
7. **Removing or disconnecting:** Removing an external game from your library never deletes files on the external drive or your saves. Removing an internal copy preserves saves and the separate pipeline cache, but deletes the shader files inside that internal package. If the drive is unplugged, the game remains listed with a **Disconnected** badge until you plug it back in (or use **Reconnect External Folder…**).

### Changing the saves folder

Close any suspended game first. In **Settings → Saves & Storage Location**, **Choose Saves Folder…** switches to the selected folder without copying existing saves. **Safely Move Saves…** copies all users' saves and the shared user registry to an empty folder, verifies their contents, and keeps the original as a backup. Reconnect the selected drive if it is unavailable; games will not start with a different saves folder silently.

On the next launch of each game, Switchitup copies existing saves into the numbered user folders, verifies them and keeps the originals as backups. User folders keep their numbers when a profile is renamed. A console-wide device save remains shared, beside User 1's game folder.

**Settings → Users & Saves** lists each user's account saves and shared device saves. For an active game it also lists work copies, which may contain unsaved changes. A game can request another user during play; its selector shows eligible profiles and offers **Guest / Skip** only when the game permits skipping user selection. What happens after skipping is determined by the game.

---

## Local Network Play

1. Select the game in **Settings → Local Play**, enable **Local Network Play (LAN)** and allow FlekDeck local network access.
2. Connect both devices to the same local network. For a Switch running `ldn_mitm`, enter its local IPv4 address under **Manual Peer IP Addresses**.
3. Start the game and use its own local play menu to host or join. Close and reopen the game after changing the network settings; resuming a suspended game keeps its previous settings.

Local Wireless requires `ldn_mitm` on the Switch. A stock Switch needs a game with its own LAN Play mode. Compatibility varies by game; physical iPad-to-Switch testing is still needed.

---

## First-Launch Pipeline Preparation

On a game's first launch (when its pipeline cache is not yet ready), Switchitup shows a preparation progress screen offering two choices (usable by touch or controller):

- **Wait (Recommended):** Finishes building the game's Metal 4 pipeline cache before frame 0 for the smoothest frame times.
- **Play Now (X):** Starts gameplay immediately and continues building the remaining cache gently in the background on a single low-priority (`QOS_CLASS_BACKGROUND`) worker with pacing and memory-pressure checks. Completed cache files are saved periodically, so quitting early preserves progress and resumes on the next launch. Once the cache is ready, this screen is skipped automatically.

---

## Signing Game Code for FlekDeck / LiveContainer (JIT-less Mode)

FlekDeck / LiveContainer re-signs `Switchitup.app` and everything inside `Switchitup.app/Frameworks/` automatically on import, but does not re-sign separate `code/game.dylib` files stored in `Documents/`:

1. **Recommended — No Certificate Needed (FlekDeck Auto-Sign):**
   - In Switchitup, open **Settings → Saves & Storage Location → Stage All Game Code for FlekDeck Force Sign**.
   - Return to FlekDeck, long-press Switchitup and choose **Force Sign**. This signs the app and staged game code together; the original IPA stays game-free.
   - Adding another copy keeps existing staged code rather than replacing its signature. If the copy is a different game version, stage its code from its game page and Force Sign again.
2. **Optional — In-App Force Sign (if you have your own `.p12` certificate):**
   - Go to **Settings → Saves & Storage Location → Import Signing Certificate (.p12)…**, enter its password (stored securely in the **iOS Keychain**), and select **Force Sign Game Code** on any game's page (or **Force Sign & Retry** on a launch error).
   - To refresh game-code signatures, close any suspended game, import your renewed certificate, then choose **Refresh All Signed Games**. Refreshing game code does not renew the app itself: refresh or reinstall the app through your signing provider if its signature has expired.
