# Switchitup

One universal iPadOS Nintendo Switch & Switch 2 game runtime and launcher — built and installed **once** from Windows (via WSL2, no Mac required), loading converted game packages (`.swpkg`) and incremental update/DLC packages (`.swupd`) at runtime.

> **Attribution & Licence:** Switchitup is derived from `gamestopad` / `nxnative` and preserves the MIT Licence (see [`LICENSE`](LICENSE)) and all third-party licences under `dm/third_party/`. Bring your own legally dumped games, updates, and amiibo `.bin` files; no Nintendo keys, firmware, game files, or amiibo dumps are bundled.

## Key Features

- **Install Once, Load Multiple Games (`.swpkg`):**
  Each game is converted on Windows into a self-contained `.swpkg` folder (`manifest.json`, 512×512 `icon.png`, `code/game.dylib`, `dm/` tables, `msl/` Metal shaders, `pso/` pipeline archive, and `romfs.img`). Drop it into `Files > On My iPad > Switchitup > Games/<TitleID>/` — Switchitup loads `code/game.dylib` via `dlopen()` and hands its Mach-O header directly to `dm_set_game_image_header()`.
  - Works dynamically in **FlekDeck / LiveContainer** (and developer-signed setups), with an automatic `Switchitup.app/Frameworks/swgame_<TitleID>.dylib` fallback for direct stock iPadOS sideloading.
  - Automatically detects and preserves existing `Documents/romfs.img` and `Documents/save/` without re-transferring!
- **Incremental Game Updates & DLC (`.swupd`):**
  Run `scripts/pack_swpkg.py --update` (and optional `--dlc`) on Windows to produce a compact `.swupd` package. Importing it in Switchitup merges updated code/shaders/RomFS/DLC into the installed game while **preserving all saves and per-game settings**.
- **Full-Power Gameplay Mode (Zero UI Overhead):**
  The moment you tap **Play** or **Resume**, Switchitup tears down and deallocates its SwiftUI `UIHostingController`, detaches all controller/memory observers, and clears its bounded 16 MB downsampled icon cache — handing 100% of CPU, GPU, and RAM to the Metal game renderer.
- **60 fps / 40 fps ProMotion & Docked Mode Fixes:**
  - Caps automatic iOS/iPadOS built-in display Switch 2 docked resolution to **1080p** (eliminating 1440p/4K Retina docked stuttering; explicit 1440p/4K still selectable in Settings).
  - Calls `screen_refresh()` before launching the UI so **40 fps** (120 Hz ProMotion) is immediately available on iPad Pro.
  - Live-toggleable **Hold Frames When Late** and **Thermal Frame Cap** to stop iPadOS GPU downclocking from locking 60 fps games to 30 fps.
- **Configurable RAM Limiter & Low-RAM Menus (<1 GB):**
  Downsampled 384 px thumbnails + 16 MB LRU cache keep menu RAM far under 1 GB; the configurable **RAM Limiter** (`DM_RAM_LIMIT_MB`) bounds shader prewarm and engages sparse file-backed guest memory (`DM_GUEST_FILE`) before iPadOS jetsam.
- **Virtual Amiibo Emulator + In-Game Radial Wheel:**
  Import your own NTAG215 `.bin` dumps in **Settings > Amiibo Emulator**, and tap them before launch or mid-game from the **In-Game Amiibo Radial Wheel** (touch + controller stick/D-pad).
- **Controllers & Joy-Con Split / Rejoin:**
  Visualises Joy-Con (L/R), Xbox Wireless, and PlayStation DualSense controllers. Detects Joy-Con pairs and lets you **Split into 2 Sideways** controllers for 2-player local co-op (e.g. Mario Kart) and **Rejoin** at any time — with both native separate-Joy-Con support and a software split fallback if iPadOS combines them at the OS level.
- **Clean Return to Home Menu (No Crash):**
  In-game **Return to Home Menu** flushes cloud saves, suspends audio/graphics/clock cleanly, and returns to the Switchitup Home Screen without calling `_exit(0)` (safe inside FlekDeck/LiveContainer).
- **Full Controller Navigation + External TV Display Support:**
  Navigate every screen (Home, Game Page, Settings, Controllers, In-Game Amiibo Wheel) with a controller when connected to a TV over HDMI/AirPlay.
- **Local Play (Same-Room Multiplayer):**
  Supports local Wi-Fi multiplayer (`DM_NETWORK=lan`) between Switchitup devices, official Nintendo Switch built-in LAN Play modes, and modded Switches running `spacemeowx2/ldn_mitm` on UDP/TCP port 11452.

## Building on Windows (No Mac Needed)

1. Set up the WSL2 toolchain once (see [`docs/windows.md`](docs/windows.md)).
2. Package a converted game into a `.swpkg` (or incremental `.swupd` update):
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
3. Copy `0400486024DEC000.swpkg` into `Files > On My iPad > Switchitup > Games/0400486024DEC000/`.
