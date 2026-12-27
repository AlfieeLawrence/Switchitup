// SwitchitupRuntime.m: Runtime .swpkg game package loader, memory telemetry, and amiibo bridge.
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <mach/mach.h>
#import <mach-o/dyld.h>
#import <mach-o/getsect.h>
#import <os/proc.h>
#include <dlfcn.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

#include "SwitchitupRuntime.h"
#include "front.h"
#include "game_profile.h"

extern int dm_main(int argc, char **argv);
extern int dm_amiibo_scan(const char *path);
extern void dm_amiibo_remove(void);
extern int dm_amiibo_name(char *out, size_t cap);
extern void front_ios_start_guest_thread(const char *mod_dir);

static pthread_mutex_t g_sw_mu = PTHREAD_MUTEX_INITIALIZER;
static void *g_game_dylib = NULL;
static char g_active_tid[32] = {0};
static _Atomic int g_sw_suspended = 0;

void sw_set_game_suspended(int on) { atomic_store(&g_sw_suspended, on ? 1 : 0); }
bool sw_game_is_suspended(void) { return atomic_load(&g_sw_suspended) != 0; }

bool sw_is_universal_app(void) {
    Dl_info info;
    if (!dladdr((const void *)&sw_is_universal_app, &info) || !info.dli_fbase) return true;
    unsigned long sz = 0;
    const void *p = getsectiondata((const struct mach_header_64 *)info.dli_fbase, "__TEXT", "__dmmainx0", &sz);
    return (p == NULL || sz == 0);
}

int sw_active_title_id(char *out, size_t cap) {
    pthread_mutex_lock(&g_sw_mu);
    int active = g_active_tid[0] != 0;
    if (active && out && cap > 0) strlcpy(out, g_active_tid, cap);
    pthread_mutex_unlock(&g_sw_mu);
    return active;
}

void sw_memory_stats(uint64_t *used_bytes, uint64_t *avail_bytes) {
    if (used_bytes) {
        task_vm_info_data_t vi;
        mach_msg_type_number_t cnt = TASK_VM_INFO_COUNT;
        if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &cnt) == KERN_SUCCESS)
            *used_bytes = (uint64_t)vi.phys_footprint;
        else
            *used_bytes = 0;
    }
    if (avail_bytes) {
        *avail_bytes = (uint64_t)os_proc_available_memory();
    }
}

int sw_amiibo_scan(const char *path) { return dm_amiibo_scan(path); }
void sw_amiibo_remove(void) { dm_amiibo_remove(); }
int sw_amiibo_active_name(char *out, size_t cap) { return dm_amiibo_name(out, cap); }

static void set_err(char *buf, size_t cap, NSString *msg) {
    if (buf && cap > 0) strlcpy(buf, msg.UTF8String ?: "unknown error", cap);
}

static NSString *resolve_romfs_for_package(NSString *pkgDir, NSString *docs) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *candidates = @[
        [pkgDir stringByAppendingPathComponent:@"romfs.img"],
        [pkgDir stringByAppendingPathComponent:@"RomFS.img"],
        [pkgDir stringByAppendingPathComponent:@"romfs"],
    ];
    for (NSString *c in candidates) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    // Preserve already-transferred separate romfs.img in Documents/
    NSArray<NSString *> *legacy = @[
        [docs stringByAppendingPathComponent:@"romfs.img"],
        [docs stringByAppendingPathComponent:@"RomFS.img"],
        [docs stringByAppendingPathComponent:@"romfs"],
    ];
    for (NSString *c in legacy) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    return nil;
}

static void *open_game_dylib(NSString *pkgDir, NSString *titleId, char *err_out, size_t err_cap) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    NSString *pkgDylib = [pkgDir stringByAppendingPathComponent:@"code/game.dylib"];
    if ([fm fileExistsAtPath:pkgDylib]) [paths addObject:pkgDylib];

    NSString *fwDir = NSBundle.mainBundle.privateFrameworksPath;
    if (fwDir.length && titleId.length) {
        NSString *fw1 = [fwDir stringByAppendingPathComponent:[NSString stringWithFormat:@"swgame_%@.dylib", titleId]];
        NSString *fw2 = [fwDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.framework/%@", titleId, titleId]];
        if ([fm fileExistsAtPath:fw1]) [paths addObject:fw1];
        if ([fm fileExistsAtPath:fw2]) [paths addObject:fw2];
    }

    if (paths.count == 0) {
        set_err(err_out, err_cap, [NSString stringWithFormat:@"No compiled game code (code/game.dylib) found for %@. Convert the game on Windows with scripts/pack_swpkg.py.", titleId]);
        return NULL;
    }

    NSString *lastErr = @"";
    for (NSString *p in paths) {
        dlerror();
        void *h = dlopen(p.fileSystemRepresentation, RTLD_NOW | RTLD_LOCAL);
        if (h) return h;
        const char *e = dlerror();
        lastErr = e ? @(e) : @"dlopen failed";
        fprintf(stderr, "switchitup: dlopen(%s) failed: %s\n", p.fileSystemRepresentation, lastErr.UTF8String);
    }

    set_err(err_out, err_cap, [NSString stringWithFormat:@"Could not load game code (%@). On stock iPadOS without FlekDeck/LiveContainer, sign the package dylib into Switchitup.app/Frameworks/.", lastErr]);
    return NULL;
}

int sw_launch_game_package(const char *pkg_dir, const char *title_id, char *err_out, size_t err_cap) {
    if (!pkg_dir || !*pkg_dir || !title_id || !*title_id) {
        set_err(err_out, err_cap, @"Invalid game package path or title ID.");
        return 0;
    }

    pthread_mutex_lock(&g_sw_mu);
    if (g_active_tid[0] && strcmp(g_active_tid, title_id) != 0) {
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, @"Another game is currently suspended in memory. Use Close Software first before launching a different title.");
        return 0;
    }
    if (g_active_tid[0] && !strcmp(g_active_tid, title_id)) {
        pthread_mutex_unlock(&g_sw_mu);
        return 1;   // Already loaded; caller resumes
    }

    NSString *pkg = @(pkg_dir);
    NSString *tid = @(title_id);
    NSString *dmDir = [pkg stringByAppendingPathComponent:@"dm"];
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSFileManager *fm = NSFileManager.defaultManager;

    // 1. Load runtime game profile
    NSString *profilePath = [dmDir stringByAppendingPathComponent:@"game_profile.tsv"];
    if (![fm fileExistsAtPath:profilePath]) {
        profilePath = [dmDir stringByAppendingPathComponent:@"game.tsv"];
    }
    if ([fm fileExistsAtPath:profilePath]) {
        if (!dm_game_load_file(profilePath.fileSystemRepresentation)) {
            pthread_mutex_unlock(&g_sw_mu);
            set_err(err_out, err_cap, @"Failed to parse game_profile.tsv in package.");
            return 0;
        }
        setenv("DM_GAME_PROFILE", profilePath.fileSystemRepresentation, 1);
    }

    // 2. Load game executable dylib and register its Mach-O header with loader.c
    void *handle = open_game_dylib(pkg, tid, err_out, err_cap);
    if (!handle) {
        pthread_mutex_unlock(&g_sw_mu);
        return 0;
    }
    const void *mh = NULL;
    const void *(*hdr_fn)(void) = (const void *(*)(void))dlsym(handle, "sw_game_mach_header");
    if (hdr_fn) {
        mh = hdr_fn();
    } else {
        void *anchor = dlsym(handle, "sw_game_code_anchor");
        Dl_info info;
        if (anchor && dladdr(anchor, &info)) mh = info.dli_fbase;
    }
    if (!mh) {
        dlclose(handle);
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, @"Loaded game.dylib does not export sw_game_mach_header.");
        return 0;
    }
    dm_set_game_image_header(mh);
    g_game_dylib = handle;

    // 3. Resolve RomFS, saves, shaders, and PSO paths (preserving existing saves & separate romfs.img!)
    NSString *romfs = resolve_romfs_for_package(pkg, docs);
    if (!romfs) {
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, @"RomFS not found. Place romfs.img inside the game package folder or Documents/romfs.img.");
        return 0;
    }
    setenv("DM_ROMFS", romfs.fileSystemRepresentation, 1);

    NSString *savesRoot = [docs stringByAppendingPathComponent:@"Saves"];
    NSString *gameSave = [savesRoot stringByAppendingPathComponent:tid];
    NSString *legacySave = [docs stringByAppendingPathComponent:@"save"];
    if (![fm fileExistsAtPath:gameSave] && [fm fileExistsAtPath:legacySave] && [tid caseInsensitiveCompare:@"0400486024DEC000"] == NSOrderedSame) {
        // Preserve Alfie's existing Ocarina of Time save automatically without moving or deleting it!
        gameSave = legacySave;
    } else {
        [fm createDirectoryAtPath:gameSave withIntermediateDirectories:YES attributes:nil error:nil];
    }
    setenv("DM_SAVE", gameSave.fileSystemRepresentation, 1);

    NSString *sysDir = [docs stringByAppendingPathComponent:@"system"];
    [fm createDirectoryAtPath:sysDir withIntermediateDirectories:YES attributes:nil error:nil];
    setenv("DM_SYSTEM_DIR", sysDir.fileSystemRepresentation, 1);

    NSString *mslDir = [pkg stringByAppendingPathComponent:@"msl"];
    if ([fm fileExistsAtPath:mslDir]) setenv("DM_MSL_DIR", mslDir.fileSystemRepresentation, 1);

    NSString *shmap = [dmDir stringByAppendingPathComponent:@"shader_map.tsv"];
    if ([fm fileExistsAtPath:shmap]) setenv("DM_NVN_SHMAP", shmap.fileSystemRepresentation, 1);

    NSString *nacp = [dmDir stringByAppendingPathComponent:@"control.nacp"];
    if ([fm fileExistsAtPath:nacp]) setenv("DM_CONTROL_NACP", nacp.fileSystemRepresentation, 1);

    NSString *pso = [pkg stringByAppendingPathComponent:@"pso"];
    if ([fm fileExistsAtPath:pso]) setenv("DM_PSO_BUNDLE", pso.fileSystemRepresentation, 1);

    setenv("DM_APP_DM", dmDir.fileSystemRepresentation, 1);
    strlcpy(g_active_tid, title_id, sizeof g_active_tid);
    pthread_mutex_unlock(&g_sw_mu);

    // 4. Launch host preload & guest thread
    front_ios_start_guest_thread(dmDir.fileSystemRepresentation);
    return 1;
}


void sw_set_saves_root(const char *path) {
    if (path && *path) {
        [NSUserDefaults.standardUserDefaults setObject:@(path) forKey:@"sw.saves.root"];
    } else {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"sw.saves.root"];
    }
}

void sw_prepare_save_env_for_title(const char *title_id) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tid = (title_id && *title_id) ? @(title_id) : @"";
    NSString *customRoot = [NSUserDefaults.standardUserDefaults stringForKey:@"sw.saves.root"];
    NSString *savesBase = (customRoot.length && [fm fileExistsAtPath:customRoot]) ? customRoot : [docs stringByAppendingPathComponent:@"Saves"];
    NSString *legacySave = [docs stringByAppendingPathComponent:@"save"];
    NSString *saveDir = tid.length ? [savesBase stringByAppendingPathComponent:tid] : savesBase;
    // Preserve existing legacy saves in Documents/save/ if no per-title save exists yet for that title
    if (!customRoot.length && [fm fileExistsAtPath:legacySave] && (!tid.length || [tid isEqualToString:@"0400486024DEC000"]) && ![fm fileExistsAtPath:saveDir]) {
        saveDir = legacySave;
    }
    [fm createDirectoryAtPath:saveDir withIntermediateDirectories:YES attributes:nil error:nil];
    setenv("DM_SAVE", saveDir.fileSystemRepresentation, 1);
}

void sw_set_selected_users(int primary_user_1based, int coop_user_1based) {
    int p1 = (primary_user_1based >= 1 && primary_user_1based <= 8) ? primary_user_1based : 1;
    char buf[16];
    snprintf(buf, sizeof buf, "%d", p1);
    setenv("DM_USER", buf, 1);
    if (coop_user_1based >= 1 && coop_user_1based <= 8 && coop_user_1based != p1) {
        char cbuf[32];
        snprintf(cbuf, sizeof cbuf, "%d,%d", p1, coop_user_1based);
        setenv("DM_COOP_USERS", cbuf, 1);
        // Enable 2-player HID slots when launching with a co-op partner
        setenv("DM_PLAYERS", "2", 1);
    } else {
        unsetenv("DM_COOP_USERS");
    }
}
