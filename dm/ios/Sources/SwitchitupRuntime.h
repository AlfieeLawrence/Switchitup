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

void front_screenshot_take(void);

void sw_set_saves_root(const char *path);

// Cleanly flush saves and terminate Switchitup (works both from Home Menu and with a suspended game, including inside FlekDeck).
void sw_shutdown_app(void);

// Per-controller button remapping & stick inversion profile reload (DmGamepad.m).
void sw_pad_profile_reload(void);

// In-game on-screen keyboard hooks (suppresses gameplay input while keyboard is open, reattaches listeners after).
void sw_set_keyboard_active(int on);
void sw_gamepad_reattach_listeners(void);

#ifdef __cplusplus
}
#endif
