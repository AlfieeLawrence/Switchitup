# Switchitup progress log

Short handoff notes for whoever picks this up next. Newest first.

## 2026-12-28 — test18 built: perf pass + menu nav fixes

- `Switchitup-test18.ipa` built clean in WSL2 (SHA-256 `0fe2fb4f2d55fa61cfb7c7eb59f49ab6b1bc187e42484bff8719310fbc47c1c5`), copied to `C:\Users\alfie\Downloads\`. Plain IPA.
- Changes (all in `dm/ios/Sources/`):
  - **Frame cap / RAM limit investigation**: the env plumbing is verified end-to-end — `applyToEnvironment` sets `DM_FPS_TARGET`/`DM_RAM_LIMIT_MB` before `sw_launch_game_package_ex`, `dm_fps_state_apply` (main.c) writes the frame-step page per launch, `guest_file_decide` reads the RAM limit inside `dm_main`, and the Metal working-set cap refreshes via `dm_setting_live`/lazy read. Closing software cold-relaunches the app, so per-process decisions are fresh per game. Most likely cause of "not working" was settings set under Global Defaults not propagating — fixed in test17 (`SwitchGamePrefs.load` global fallback). If it still fails, pull `log.txt` after launching with a cap: the host logs `frame step ... capped at N fps` and `[mem] RAM limiter active` when they apply.
  - **Home screen sluggishness**: `resolveExternalURL` resolved the security-scoped bookmark (synchronous IPC) for every external game on every `library.reload()`; it now tries `lastKnownPath` first when only listing (`keepOpen: false`), keeping bookmark-first for launch so the security scope is retained.
  - **Icon decode stall**: game tiles decoded icons via ImageIO synchronously in view layout, and `clearAll()` on disappear meant every return to Home re-decoded everything on the main thread. Added `SwitchIconCache.prewarm` (background queue) kicked off after `reload()`; tiles show fallback art then swap in via an `iconTick` state bump.
  - **PadNavigator Joy-Con consistency**: split left Joy-Con D-pad now navigates menus (matching a normal D-pad; in game it is the face buttons per `jc1_sideways_buttons`), live-input face buttons map by label identity (same as `pad_live_buttons`), and the Options (−/+) button also opens the menu chord.
- iPad test: verify frame cap/RAM limit now apply when set under Global Defaults; home screen should feel snappier; split Joy-Con menu nav with left D-pad.

## 2026-12-28 — test17 built: test16 feedback fixes

- `Switchitup-test17.ipa` built clean in WSL2 (SHA-256 `5faedabf3ff17e3416e4c6e3b235f374f4b8b1cad1cdcd19ad2cad2e48467311`), copied to `C:\Users\alfie\Downloads\`. Plain IPA.
- Changes (all in `dm/ios/Sources/`):
  - **Controller can't close a game**: `sw_check_menu_chord` now also fires on SL+SR for live-input Joy-Cons and on L+R for Switch 2 pads (previously only L+R+Menu/Options on extended gamepads). Home/Share still open the sidebar on extended pads.
  - **Default handheld/docked**: `SwitchGamePrefs.load(for:)` falls back to the `sw.game.global.` scope when a game has no saved settings of its own — set Console Mode under Global Defaults and every uncustomised game inherits it.
  - **Prompt controller nav**: the player prompt card is now navigable — up/down highlight Done/Cancel/Split/Reassign (orange border), A activates, left/right scroll the player tiles. X/Y shortcuts kept.
  - **Split Joy-Con buttons**: iOS reports Joy-Con face buttons by label, so the old positional rotation was wrong. Fixed in both paths: `pad_live_buttons` (separate Joy-Cons, live input) now maps A→A/B→B/X→X/Y→Y, and `sw_combined_split_input` right half likewise; left Joy-Con's D-pad maps to face buttons Down→A/Left→B/Right→X/Up→Y (`jc1_sideways_buttons` in `dm/host/pad_jc1.h`). Shoulder/trigger reads now also accept analog `value > 0.5` (should fix dead SL/SR if iOS exposes them as analog).
- Verified: IPA build succeeded; `test_staged_game_code` + `test_package_picker` pass.
- iPad test: same checklist as test16 plus — close a game with a controller (SL+SR on Joy-Con, Home/Share or L+R+Menu otherwise), set Global Defaults → Console Mode → Docked and check a game boots docked, navigate the player prompt with a controller only, and check split Joy-Con buttons incl. SL/SR.

## 2026-12-28 — test16 branch built, awaiting iPad test

- Branch `wip/copilot-test15-16`, commit `fa56189` (Copilot's test15+test16 WIP, committed as found). Picker-selection and menu-accent fixes were already in `5bda06e` — not redone.
- `Switchitup-test16.ipa` built clean in WSL2 (SHA-256 `c5b75624385fa5e8f52aa401c0a416b736981e7dfbfd217cf48d3306d8ba9940`), copied to `C:\Users\alfie\Downloads\`. Plain IPA, no games bundled.
- Verified: `t_game_profile` (44 checks) and `t_ctrl_prompt` (38 checks) pass; `test_staged_game_code` + `test_package_picker` pass (need `swiftc` on PATH).

### Building on this PC (WSL2 Ubuntu-24.04)

The Windows checkout cannot build directly: `dm/tools/linux_host/bin/*` are text-file "symlinks" (`../tool.sh`) that only work in a real Linux filesystem. Clone into ext4 first:

```sh
git clone --no-hardlinks --branch <branch> "/mnt/c/Users/alfie/Local Documents/Switchitup" ~/switchitup-wsl
cd ~/switchitup-wsl/dm/tools/linux_host && . ./env.sh
export PATH="/home/alfie/.local/share/gamestopad/swift/usr/bin:$PATH"
cd ~/switchitup-wsl && python3 scripts/build_switchitup_ipa.py --out /home/alfie/Switchitup-testNN.ipa
cp /home/alfie/Switchitup-testNN.ipa "/mnt/c/Users/alfie/Downloads/"
```

Host tests on Linux need a `mach-o/dyld.h` shim for `_NSGetExecutablePath` (readlink `/proc/self/exe`); compile `t_game_profile.c ../game_profile.c` and `t_ctrl_prompt.c` with `-I<shimdir>`.

### What test16 changes (for the iPad test)

- `game_profile.c` parses raw `build` rows from a package's `game_profile.tsv` — fixes Mario Kart World base game loading the update-only `subsdk1` module (test15 crash fix, needs on-device retest).
- Controller prompt (`ctrl_prompt.h`, `DmGamepad.m`): stays open until explicit A-confirm; player tiles, Y reassign, X Joy-Con split, disconnect-reassignment prompt; Switch 2 Bluetooth pads now reach `sw_ui_pad_state` (in-game menu reader).
- `SwitchitupModels.swift`: security-scoped access held while checking external folder (false "drive disconnected" fix); staged game code kept when a second copy of a title is added (`SwitchStagedGameCode.swift`), Force Sign prompts in README/docs.
- `front_ios.m`: controller prompt cancelled on quit / return-to-menu.

### iPad test checklist (test16)

1. Launch Mario Kart World (`0400C3F00006E000`) — should get past the previous `subsdk1.fixups.tsv` abort into gameplay.
2. External drive: plug in, Add Game → Play from External Drive; confirm no false "external drive disconnected" warning; launch a game from it.
3. Controllers: connect 2 controllers, enter a game that asks for players — prompt should show player tiles and wait for explicit confirm; try Y reassign and X Joy-Con split if Joy-Cons attached; try a Switch 2 controller over Bluetooth and open the in-game menu (Home/Share).
4. Settings: open in-game Settings/sidebar — should not crash (accent fix from `5bda06e`).
5. Shaders: note whether shader prep repeats per launch (Zelda reused its archive last time; MK log was incomplete — still undiagnosed).
6. After each test pull `log.txt`, `log.prev.txt`, `switchitup-diagnostic.log` from the app container over USB **before** relaunching.

App container: `/Documents/Data/Application/9A417FC8-329C-4F1E-A838-06F7D31D77F6/Documents/` via `C:\Users\alfie\gamestopad-win-work\ios-venv\Scripts\python.exe -m pymobiledevice3`.

### Still open / next phases

- Local co-op with brother's Switch (in-room LAN via hle_ldn/ldn_mitm).
- Real external microSD gameplay testing.
- Joy-Con split-stick and amiibo wheel testing.
- Optional .p12 signing and refresh; GitHub Releases + Actions CI.
- Undiagnosed: shader prep repeating (see checklist 5).

## 2026-12-29 — test18 diagnostics + MK World repack

- iPad diagnostic session (env.txt: DM_MEMSTAT/DM_THRCPU/DM_NVN_GPUPROF/DM_NVN_CMDSTAT) over a MK World session: logs in `C:\Users\alfie\sw-logs\test18-diag\` on the PC (log.txt ~300 MB, memstat.tsv, thrcpu.tsv, memstat.tsv.regions).
- Findings: RAM limiter WAS active (DM_RAM_LIMIT_MB=2048 → guest room 11.97→2.00 GB, 223k guest-file page-ins = thrash; user kept 2 GB to verify limiters). FPS cap could not apply: packed v0 had no frame step. In-race longframes are submit+present CPU-bound (20–30 ms typical, GPU only ~6–13 ms); spikes are pipeline/texture misses (118 pipelines + 181 MB uploads in one frame).
- Root cause of missing frame step: `MATCH_FRAME_STEP`'s `_locate_mkw_frame_interval` only accepted 1.8.0's `sub/cmp/b.lo` fixed-mode shape; v0 (SDK 19.3.3) compiles it as `cmp w8,#1`/`cmp w8,#2` + `b.eq` to the shared interval store. Pack log showed `[RED] frame step ... skipped: expected 1 frame-interval selector, found 0`. Fixed in `dm/games/0400C3F00006E000/patches.py` (both shapes accepted); verified match at main+0x3a9e28, at=0xa0, interval=0x13c.
- Repacked v0 → `D:\mkw-repack\0400C3F00006E000.swpkg` (24 GB, `FPS_STATE_OFF 0x3414000`, `STEP_MAX 2`). Old package kept at `D:\0400C3F00006E000.swpkg`. NOTE: pack_swpkg codesign fails on drvfs (/mnt/d) — pack to WSL home then copy.
- Next iPad test: install repacked swpkg, set FPS target 30 + RAM limit 2 GB, race; pull logs again — expect "frame step ... capped at 30 fps" and compare longframe submit times.

## 2026-12-29 (overnight) — MK World deep-dive, no test19 code change

Continued the autonomous perf pass after the repack. Findings from the pulled diagnostics and a read of the NVN replay path:

- **Frame-step path verified end-to-end**: repacked v0 `main.fixups.tsv` carries `FPS_STATE_OFF 0x3414000` + `STEP_MAX 2`; `loader.c install_fps_state` → `dm_fps_state_apply` → `nvn_fstep_target_put` writes target fps; the MKW stub (patches.py `frame_step`) reads `[x16]` target, `[x16+0x20]` step, caps at 2 vsyncs. With the state page present, `fps_present_cap` uses `fps_step_cap` regardless of display mode — the 30 fps setting will apply on the repacked package.
- **Where the frame time actually goes (MKW v0 race, ~frames 40k)**: canonical op stats show ~19k recorded ops/frame — ~5,000 `BIND_TEX1`, ~2,500 `OPC_UBO`, ~1,400 `OPC_STATE8`, ~900 `OPC_BUFS`, ~800 `BIND_PROGRAM`, ~500-700 instanced draws. Queue replay measured ~5–7 ms CPU/frame on the replay thread; `submit+present` on the game thread is 20–30 ms while GPU is only ~6–13 ms — i.e. the frame is paced by the submit/present wait chain (backpressure + vblank), not raw GPU or replay throughput. The 25–33 ms typical frames ≈ 30–40 fps effective.
- **Content-load spikes confirmed**: single frames with 118 new PSOs + 893 texture uploads (181.8 MB) — the "quality shift when using items" is pipeline/texture misses, partially mitigated already by PSO prebuild/prefetch (`shader_prefetch_rest`, `pso_predict_rest`) but cold content still stalls.
- **Replay path already heavily optimised**: every state op dedups (`state_ne`/`memcmp` guards in `state_bind_*`), compact records expand once, prescans (`fsm_plan`, ixc/wide/TRST) are bounded and conditional. No safe blind win found that justifies an untested change to `nvn_mtl.m` — a test19 identical to test18 was not built.
- **In-game image quality for MKW**: the frame-step state page has a render-scale slot (+0x10, written by `dm_fps_state_apply`) but the MKW stub does not read it — wiring dynamic resolution needs the same RE work as the frame-step locator (find where the game picks its dynamic-res factor). Open.
- **RAM limit**: verified working (2 GB clamp + page-in churn). Recommend retest at off/6 GB — 2 GB forces guest-file thrash which itself causes stutter.

### Next iPad session checklist

1. Install repacked `D:\0400C3F00006E000.swpkg` (v0, has frame step) — keep test18 IPA.
2. Before launching, update `env.txt` in the app container to add `DM_NVN_CPUPROF=1` (replay-thread CPU phase profile → `[cpuprof]` lines in log.txt) so we can see where the ~6 ms replay CPU goes; keep DM_MEMSTAT/DM_THRCPU, can drop DM_NVN_GPUPROF to `every:1200` to halve noise.
3. Settings: Frame rate 30, RAM limit off or 6144 MB (NOT 2048 — that thrashes).
4. Race 1–2 at 150cc, use items, plug in, pull logs. Expect `frame step ... capped at 30 fps` in log.txt.

## 2026-12-29 — test19: settings scan off-main, guest QoS drop on suspend

- MKW session logs (repacked swpkg + test18): **frame step works** — `frame step ... capped at 30 fps`, game time 1.000 of real time in menus. The jump to 60 the user saw is by design: `frame step cap 30 → 60 fps ... (a movie of 60 pictures a second)` — in-game movies lift the cap. User set 40 → clamped to 30 (`whole vsyncs only, no FRAME_STEP_120 stub`).
- RAM limiter confirmed at 6.5 GB (`11.95 → 6.50 GB`); still 775k guest-file page-ins over ~14 min.
- Pipeline cache: external `switchitup_cache` on the drive failed — LiveFiles mounts it **read-only** — falls back to iPad `Documents/PipelineCache/<tid>` (MKW archive 3.6 GB, opened in 1.1 s). iPad default is correct; the per-game "cache on drive" toggle can't work on this drive.
- Longframes still CPU-bound: submit+present 57–67 ms spikes vs GPU ~15 ms.
- **Settings lag fix**: `SwitchLibraryStore.savesForUser` ran `SwitchSaveInventory.scan` — a recursive walk of every save file — synchronously on the main thread every time Settings opened. Now async (background scan, main-queue delivery); `SwitchitupHomeUI.refreshSelectedUserSaves` uses the completion form.
- **Suspend lag fix**: every guest thread ran at `QOS_CLASS_USER_INTERACTIVE` (DM_QOS_MAP off by default) and kept running until it blocked after suspend — competing with the home UI. New `dm_guest_qos_suspend(on)` (hle_thread.c): on suspend all live guest threads get `qos_pending` and drop to `QOS_CLASS_UTILITY` at their next SVC (`prio_qos` honours `g_qos_suspend`); resume restores. Wired in `front_ios_return_to_menu` / `front_ios_resume_game`.
- test19 IPA built (SHA-256 `de152a9cd946cb899c814f465053cca73d801483d82fb907465410c2169d8e43`), in Downloads.
- Open: game delete exists as "Remove from Library" in the game detail action list (external = unlists only; the drive is read-only so file deletion is impossible anyway). MKW opening cost = shader archive open ~1.1 s + romfs mount + guest-file page-ins; upscaling can't help a CPU-bound submit path — keep Standard/Game's own.

## 2026-12-29 — test20: guest threads park at SVC entry while suspended

- User feedback on test19-era behaviour: settings open still lagged, suspended-game menu browsing lagged, asked for real suspend (free CPU/RAM like iOS background apps).
- `dm_guest_qos_suspend` extended: besides dropping guest threads to `QOS_CLASS_UTILITY`, `thr_svc_enter` now parks any guest thread that reaches an SVC while `g_qos_suspend` holds — it waits inside the gate before the call runs, broadcast on resume (`g_park_mu`/`g_park_cv`). Threads that never SVC keep running at utility QoS. No g_lock held at the park point; save flush is file-only so nothing host-side waits on a parked thread.
- Game Mode: `LSSupportsGameMode: true` already in `dm/ios/project.yml`; iOS Game Mode activates per-app in iPad Settings/Control Center — if the perf HUD still says off, check the iPad's Game Mode setting for Switchitup inside FlekDeck.
- Honest limits: guest RAM (~3.6 GB resident) stays mapped for fast resume — releasing it needs guest-file page reclamation, not done (risky blind). iOS compresses/jetsam-manages under pressure; `dm_gfx_suspend_memtrim` already runs.
- test20 IPA built (SHA-256 `e7dd96283c70c8a01a38a6169ebaa107f6f8030611e9cc28c60f558dd767d8b7`), in Downloads. Supersedes test19 (same + park).
- Full UI redesign / controller-usability audit: noted as follow-up, not done — too large to do safely in one pass; concrete perf fixes shipped instead.
