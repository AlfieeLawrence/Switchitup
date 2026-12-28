// SwitchitupRuntime.h: Multi-game runtime package (.swpkg) loader, live memory telemetry,
// virtual amiibo bridge, and Joy-Con split/rejoin controller bridge for Switchitup.
#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

// ---- Multi-game .swpkg package loader ----
// Loads a converted game package from pkg_dir (Documents/Games/<TitleID>/) at runtime:
//   1) Loads dm/game_profile.tsv via dm_game_load_file()
//   2) Opens code/game.dylib via dlopen() (falling back to <App>/Frameworks/swgame_<title_id>.dylib)
//   3) Registers the dylib's mach_header_64 with dm_set_game_image_header()
//   4) Configures per-game DM_ROMFS, DM_SAVE, DM_MSL_DIR, DM_NVN_SHMAP, DM_CONTROL_NACP, DM_PSO_BUNDLE
//   5) Starts host preload & guest thread
// Returns 1 on success, 0 on failure (human-readable reason written to err_out).
int sw_launch_game_package(const char *pkg_dir, const char *title_id, char *err_out, size_t err_cap);

// Extended launcher supporting external storage (USB drives, SSDs, microSD cards):
//   local_pkg_dir: local container folder holding signed code/game.dylib and small dm/ metadata
//   data_pkg_dir:  folder holding large romfs.img, msl/, and optional pso/ (on external drive for external games)
//   is_external:   true when data_pkg_dir lives on external storage
//   cache_on_external: when is_external is true, store per-game pipeline cache on the external drive instead of iPad
int sw_launch_game_package_ex(const char *local_pkg_dir,
                              const char *data_pkg_dir,
                              const char *title_id,
                              bool is_external,
                              bool cache_on_external,
                              char *err_out,
                              size_t err_cap);

// Called by hle_fs.c if an active external game hits a disconnect I/O error during play.
void sw_notify_external_io_error(int err_no);

// Resolve the active per-game pipeline cache directory (on iPad by default, or on external drive if enabled).
void sw_pipeline_cache_dir_for_title(const char *title_id,
                                     const char *external_data_dir,
                                     bool cache_on_external,
                                     char *out,
                                     size_t out_cap);

// First-launch pipeline preparation: defer remaining preparation to low-priority background work and start gameplay now.
void dm_pso_prepare_defer_to_bg(void);

// Play Now background preparation progress, for the small in-game bar.
// Returns 1 while shaders or pipelines chosen with Play Now are still being installed.
// phase: 1 = shader / pipeline lines, 2 = pipeline pairs. done and total are that phase's counts.
// Returns 0 when nothing is being installed in the background (including when it has finished).
int dm_pso_playnow_progress(long *done, long *total, int *phase);

// Returns 1 if a game session is currently active (running or suspended), writing its title_id to out.
int sw_active_title_id(char *out, size_t cap);

// Returns 1 if the running game is currently suspended (in Home Menu) and can be resumed directly.
bool sw_game_is_suspended(void);

// Returns 1 if this binary is a universal Switchitup app (no single game embedded in __TEXT).
bool sw_is_universal_app(void);

// Cleanly suspend the running game, flush cloud saves, and return to the Switchitup Home Menu without crashing.
void front_ios_return_to_menu(void);

// Resume the currently suspended game, applying live settings and releasing the SwiftUI wrapper.
void front_ios_resume_game(void);

// ---- Memory telemetry (queried ONLY when UI is visible; zero polling during gameplay) ----
void sw_memory_stats(uint64_t *used_bytes, uint64_t *avail_bytes);

// ---- Live performance reloads (hle_nvn.c) ----
void dm_nvn_set_fps_hold(int on);

// ---- Virtual Amiibo bridge (hle_sdk16.c) ----
int sw_amiibo_scan(const char *path);
void sw_amiibo_remove(void);
int sw_amiibo_active_name(char *out, size_t cap);

// ---- Joy-Con split/rejoin & controller inventory (DmGamepad.m) ----
// 0 = Joined Pair (Dual Joy-Con as Player 1), 1 = Split (2 separate sideways controllers: P1 + P2)
int sw_joycon_split_mode_get(void);
void sw_joycon_split_mode_set(int split);
// Returns 1 if two separate Joy-Cons (L & R) are connected, 2 if iPadOS system-combined Joy-Con (L/R) is connected, 0 otherwise.
int sw_joycon_pair_state(void);

// Set active primary user (1..8) and optional co-op Player 2 user (0 = single-player, 1..8 = co-op).
void sw_set_selected_users(int primary_user_1based, int coop_user_1based);
// Ensure DM_SAVE is initialized for a game title so AccountUsers can list/create users before launch.
void sw_prepare_save_env_for_title(const char *title_id);
// Ensures DM_USERS_FILE points to the shared console-wide switchitup.users registry.
void sw_ensure_shared_users_env(void);

void front_screenshot_take(void);

void sw_set_saves_root(const char *path);

// Cleanly flush saves and terminate Switchitup (works both from Home Menu and with a suspended game, including inside FlekDeck).
void sw_shutdown_app(void);

// Returns true when running inside FlekDeck / LiveContainer single-app mode where Switchitup
// can cleanly flush saves, shut down the game runtime, and automatically relaunch back to the Home Screen.
bool sw_can_relaunch_app(void);

// Cleanly close the active (running or suspended) game: flush saves & shader cache, shut down the
// host runtime, and automatically relaunch Switchitup back to the Home Screen when supported
// (falling back to a clean app exit otherwise).
void sw_close_active_game(void);

// One-shot auto-launch intent across a clean self-restart (used when switching from a suspended game
// directly to another title). Passing NULL or "" clears any pending intent.
void sw_set_pending_autolaunch_title_id(const char *title_id);
int sw_consume_pending_autolaunch_title_id(char *out, size_t cap);

// Per-controller button remapping & stick inversion profile reload (DmGamepad.m).
void sw_pad_profile_reload(void);

// In-game on-screen keyboard hooks (suppresses gameplay input while keyboard is open, reattaches listeners after).
void sw_set_keyboard_active(int on);

// While an in-game overlay is open, controller input does not reach the game.
// Opening releases held buttons; closing ignores buttons that are still held until they are released.
void sw_overlay_input_push(void);
void sw_overlay_input_pop(void);
int sw_overlay_input_depth(void);

// Logical Switch buttons for menus, after positional mapping and the saved controller profile.
// Bits use the same positions as the gamepad: A 0, B 1, X 2, Y 3, L 6, R 7, left 12, up 13, right 14, down 15.
uint64_t sw_ui_pad_state(float *lx, float *ly);
void sw_gamepad_reattach_listeners(void);

// Prepare another installed game's shaders & Metal 4 pipeline archive in the background.
// Does not touch the running game's shader map, shader directory, or pipeline archive.
void sw_shader_queue_start_ex(const char *title_id,
                              const char *game_name,
                              const char *dm_dir,
                              const char *msl_dir,
                              const char *cache_dir);
void sw_shader_queue_start(const char *title_id, const char *msl_dir, const char *progress_dir);
void sw_shader_queue_cancel(void);
void sw_shader_queue_dismiss(void);
// state: 0 idle, 1 compiling, 2 paused for memory, 3 done, 4 failed, 5 scanning, 6 saving archive.
// Returns 1 while active (scanning, compiling, saving archive, or paused).
int sw_shader_queue_progress(char *title_id, size_t cap, long *done, long *total, int *state);
int sw_shader_queue_status(char *title_id, size_t tid_cap,
                           char *game_name, size_t name_cap,
                           char *err_out, size_t err_cap,
                           long *done, long *total, int *state);
long sw_shader_queue_compiled(void);
// Refresh the in-game bottom-centre shader progress bar immediately (front_ios.m).
void front_ios_bg_bar_refresh(void);

#ifdef __cplusplus
}
#endif
