// SwitchitupRuntime.m: Runtime .swpkg game package loader (internal & external storage),
// per-game pipeline cache isolation, memory telemetry, and amiibo bridge.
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
#include "SwitchitupCodeSigner.h"
#include "front.h"
#include "game_profile.h"
#include "save_sync.h"

extern int dm_main(int argc, char **argv);
extern int dm_amiibo_scan(const char *path);
extern void dm_amiibo_remove(void);
extern int dm_amiibo_name(char *out, size_t cap);
extern void front_ios_start_guest_thread(const char *mod_dir);

static pthread_mutex_t g_sw_mu = PTHREAD_MUTEX_INITIALIZER;
static void *g_game_dylib = NULL;
static char g_active_tid[32] = {0};
static _Atomic int g_sw_suspended = 0;
static _Atomic int g_active_is_external = 0;
static _Atomic int g_external_disconnect_notified = 0;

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

static NSString *resolve_romfs_for_package(NSString *dataDir, NSString *localDir, NSString *docs, bool isExternal) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSArray<NSString *> *candidates = @[
        [dataDir stringByAppendingPathComponent:@"romfs.img"],
        [dataDir stringByAppendingPathComponent:@"RomFS.img"],
        [dataDir stringByAppendingPathComponent:@"romfs"],
    ];
    for (NSString *c in candidates) {
        if ([fm fileExistsAtPath:c]) return c;
    }
    if (isExternal) {
        // For external games, do not silently fall back to an unrelated Documents/romfs.img.
        return nil;
    }
    if (localDir.length && ![localDir isEqualToString:dataDir]) {
        for (NSString *name in @[@"romfs.img", @"RomFS.img", @"romfs"]) {
            NSString *c = [localDir stringByAppendingPathComponent:name];
            if ([fm fileExistsAtPath:c]) return c;
        }
    }
    // Preserve already-transferred separate romfs.img in Documents/ for internal packages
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

static NSString *resolve_saves_dir(NSString *docs, NSString *tid) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *customRoot = [NSUserDefaults.standardUserDefaults stringForKey:@"sw.saves.root"];
    NSString *savesBase = customRoot.length ? customRoot : [docs stringByAppendingPathComponent:@"Saves"];
    NSString *legacySave = [docs stringByAppendingPathComponent:@"save"];
    NSString *saveDir = tid.length ? [savesBase stringByAppendingPathComponent:tid] : savesBase;
    // Preserve existing legacy Ocarina of Time save in Documents/save/ without moving or deleting it
    if (!customRoot.length && [fm fileExistsAtPath:legacySave]
        && (!tid.length || [tid caseInsensitiveCompare:@"0400486024DEC000"] == NSOrderedSame)
        && ![fm fileExistsAtPath:saveDir]) {
        saveDir = legacySave;
    }
    return saveDir;
}

static NSString *resolve_and_migrate_pipeline_cache_dir(NSString *docs,
                                                        NSString *tid,
                                                        NSString *externalDataDir,
                                                        bool cacheOnExternal) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *localRoot = [[docs stringByAppendingPathComponent:@"PipelineCache"] stringByAppendingPathComponent:(tid.length ? tid : @"default")];

    if (cacheOnExternal && externalDataDir.length) {
        NSString *extCache = [externalDataDir stringByAppendingPathComponent:@"switchitup_cache"];
        NSError *err = nil;
        if ([fm createDirectoryAtPath:extCache withIntermediateDirectories:YES attributes:nil error:&err]) {
            return extCache;
        }
        fprintf(stderr, "switchitup: could not create external pipeline cache at %s (%s); falling back to iPad storage\n",
                extCache.UTF8String, err.localizedDescription.UTF8String ?: "error");
    }

    [fm createDirectoryAtPath:localRoot withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *targetArchive = [localRoot stringByAppendingPathComponent:@"pso_archive"];
    NSString *targetUser = [localRoot stringByAppendingPathComponent:@"pso_user.tsv"];

    // Non-destructive one-time preservation of an existing shared legacy cache so Alfie does not have to rebuild it.
    if (![fm fileExistsAtPath:targetArchive]) {
        NSMutableArray<NSString *> *legacyParents = [NSMutableArray array];
        NSString *customRoot = [NSUserDefaults.standardUserDefaults stringForKey:@"sw.saves.root"];
        if (customRoot.length) [legacyParents addObject:customRoot];
        [legacyParents addObject:[docs stringByAppendingPathComponent:@"Saves"]];
        if ([tid caseInsensitiveCompare:@"0400486024DEC000"] == NSOrderedSame) {
            [legacyParents addObject:docs];
        }
        for (NSString *parent in legacyParents) {
            NSString *legacyArch = [parent stringByAppendingPathComponent:@"pso_archive"];
            if ([fm fileExistsAtPath:legacyArch]) {
                NSError *mvErr = nil;
                if ([fm moveItemAtPath:legacyArch toPath:targetArchive error:&mvErr]) {
                    fprintf(stderr, "switchitup: migrated legacy pipeline cache %s -> %s\n",
                            legacyArch.UTF8String, targetArchive.UTF8String);
                    NSString *legacyUser = [parent stringByAppendingPathComponent:@"pso_user.tsv"];
                    if ([fm fileExistsAtPath:legacyUser] && ![fm fileExistsAtPath:targetUser]) {
                        [fm moveItemAtPath:legacyUser toPath:targetUser error:nil];
                    }
                    break;
                }
            }
        }
    }
    return localRoot;
}

void sw_pipeline_cache_dir_for_title(const char *title_id,
                                     const char *external_data_dir,
                                     bool cache_on_external,
                                     char *out,
                                     size_t out_cap) {
    if (!out || out_cap == 0) return;
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: @"";
    NSString *tid = (title_id && *title_id) ? @(title_id) : @"default";
    NSString *ext = (external_data_dir && *external_data_dir) ? @(external_data_dir) : nil;
    NSString *dir = (cache_on_external && ext.length)
        ? [ext stringByAppendingPathComponent:@"switchitup_cache"]
        : [[docs stringByAppendingPathComponent:@"PipelineCache"] stringByAppendingPathComponent:tid];
    strlcpy(out, dir.fileSystemRepresentation, out_cap);
}

static void *open_game_dylib(NSString *localPkgDir, NSString *dataPkgDir, NSString *titleId, char *err_out, size_t err_cap) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *paths = [NSMutableArray array];

    NSString *localDylib = localPkgDir.length ? [localPkgDir stringByAppendingPathComponent:@"code/game.dylib"] : nil;
    BOOL localForceSigned = (localDylib && [fm fileExistsAtPath:localDylib]
                             && sw_signer_is_signed_for_current_cert(localDylib.fileSystemRepresentation, titleId.UTF8String));

    // If the user explicitly force-signed local code/game.dylib with their own certificate, try it first.
    if (localForceSigned) [paths addObject:localDylib];

    // Next, prefer Switchitup.app/Frameworks/swgame_<TitleID>.dylib — FlekDeck / LiveContainer / AltStore
    // automatically signs everything inside Frameworks/ on install with no .p12 certificate needed!
    NSString *fwDir = NSBundle.mainBundle.privateFrameworksPath;
    if (fwDir.length && titleId.length) {
        NSArray<NSString *> *fwCandidates = @[
            [fwDir stringByAppendingPathComponent:[NSString stringWithFormat:@"swgame_%@.dylib", titleId.uppercaseString]],
            [fwDir stringByAppendingPathComponent:[NSString stringWithFormat:@"swgame_%@.dylib", titleId]],
            [fwDir stringByAppendingPathComponent:[NSString stringWithFormat:@"swgame_%@.dylib", titleId.lowercaseString]],
            [fwDir stringByAppendingPathComponent:[NSString stringWithFormat:@"%@.framework/%@", titleId, titleId]],
        ];
        for (NSString *c in fwCandidates) {
            if ([fm fileExistsAtPath:c] && ![paths containsObject:c]) [paths addObject:c];
        }
    }

    if (!localForceSigned && localDylib && [fm fileExistsAtPath:localDylib]) [paths addObject:localDylib];

    if (dataPkgDir.length && ![dataPkgDir isEqualToString:localPkgDir]) {
        NSString *dataDylib = [dataPkgDir stringByAppendingPathComponent:@"code/game.dylib"];
        if ([fm fileExistsAtPath:dataDylib]) [paths addObject:dataDylib];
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

    set_err(err_out, err_cap, [NSString stringWithFormat:@"Could not load game code (%@). In FlekDeck without a .p12 certificate, use 'Pack IPA with Game Code' in the Windows PC Panel (~2 s) and re-import Switchitup.ipa into FlekDeck so FlekDeck signs swgame_%@.dylib automatically (your RomFS, saves & cache stay untouched).", lastErr, titleId.uppercaseString]);
    return NULL;
}

int sw_launch_game_package(const char *pkg_dir, const char *title_id, char *err_out, size_t err_cap) {
    return sw_launch_game_package_ex(pkg_dir, pkg_dir, title_id, false, false, err_out, err_cap);
}

int sw_launch_game_package_ex(const char *local_pkg_dir,
                              const char *data_pkg_dir,
                              const char *title_id,
                              bool is_external,
                              bool cache_on_external,
                              char *err_out,
                              size_t err_cap) {
    if (!local_pkg_dir || !*local_pkg_dir || !data_pkg_dir || !*data_pkg_dir || !title_id || !*title_id) {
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

    NSString *localPkg = @(local_pkg_dir);
    NSString *dataPkg = @(data_pkg_dir);
    NSString *tid = @(title_id);
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    NSFileManager *fm = NSFileManager.defaultManager;

    NSString *customSaves = [NSUserDefaults.standardUserDefaults stringForKey:@"sw.saves.root"];
    BOOL savesIsDirectory = NO;
    if (customSaves.length && (![fm fileExistsAtPath:customSaves isDirectory:&savesIsDirectory]
                               || !savesIsDirectory || ![fm isWritableFileAtPath:customSaves])) {
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, @"The selected saves folder is unavailable or read-only. Reconnect it or choose another folder in Settings.");
        return 0;
    }
    NSString *gameSave = resolve_saves_dir(docs, tid);
    NSError *saveError = nil;
    if (![fm createDirectoryAtPath:gameSave withIntermediateDirectories:YES attributes:nil error:&saveError]) {
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, [NSString stringWithFormat:@"Could not open the saves folder: %@", saveError.localizedDescription]);
        return 0;
    }

    // Verify external drive is actually reachable before loading dylib
    if (is_external && ![fm fileExistsAtPath:dataPkg]) {
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, @"External drive is not connected. Plug in your USB drive or microSD card reader, then try again.");
        return 0;
    }

    NSString *dmDir = [localPkg stringByAppendingPathComponent:@"dm"];
    if (![fm fileExistsAtPath:dmDir]) {
        dmDir = [dataPkg stringByAppendingPathComponent:@"dm"];
    }

    // 1. Resolve RomFS first (so a disconnected drive fails cleanly before dlopen)
    NSString *romfs = resolve_romfs_for_package(dataPkg, localPkg, docs, is_external);
    if (!romfs) {
        pthread_mutex_unlock(&g_sw_mu);
        set_err(err_out, err_cap, is_external
                ? @"Could not read RomFS from the external drive. Reconnect the drive or choose Reconnect Folder on the game page."
                : @"RomFS not found. Place romfs.img inside the game package folder or Documents/romfs.img.");
        return 0;
    }

    // 2. Load runtime game profile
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

    // 3. Load game executable dylib from local container and register its Mach-O header
    void *handle = open_game_dylib(localPkg, dataPkg, tid, err_out, err_cap);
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

    // 4. Configure RomFS, saves, per-game pipeline cache, shaders, and PSO bundle paths
    setenv("DM_ROMFS", romfs.fileSystemRepresentation, 1);

    setenv("DM_SAVE", gameSave.fileSystemRepresentation, 1);

    NSString *cacheDir = resolve_and_migrate_pipeline_cache_dir(docs, tid, is_external ? dataPkg : nil, is_external && cache_on_external);
    NSString *psoArch = [cacheDir stringByAppendingPathComponent:@"pso_archive"];
    NSString *psoUser = [cacheDir stringByAppendingPathComponent:@"pso_user.tsv"];
    setenv("DM_PSO_ARCHIVE", psoArch.fileSystemRepresentation, 1);
    setenv("DM_PSO_USER", psoUser.fileSystemRepresentation, 1);

    NSString *sysDir = [docs stringByAppendingPathComponent:@"system"];
    [fm createDirectoryAtPath:sysDir withIntermediateDirectories:YES attributes:nil error:nil];
    setenv("DM_SYSTEM_DIR", sysDir.fileSystemRepresentation, 1);

    NSString *mslDir = [dataPkg stringByAppendingPathComponent:@"msl"];
    if (![fm fileExistsAtPath:mslDir]) mslDir = [localPkg stringByAppendingPathComponent:@"msl"];
    if ([fm fileExistsAtPath:mslDir]) setenv("DM_MSL_DIR", mslDir.fileSystemRepresentation, 1);
    else unsetenv("DM_MSL_DIR");

    NSString *shmap = [dmDir stringByAppendingPathComponent:@"shader_map.tsv"];
    if ([fm fileExistsAtPath:shmap]) setenv("DM_NVN_SHMAP", shmap.fileSystemRepresentation, 1);

    NSString *nacp = [dmDir stringByAppendingPathComponent:@"control.nacp"];
    if ([fm fileExistsAtPath:nacp]) setenv("DM_CONTROL_NACP", nacp.fileSystemRepresentation, 1);

    NSString *pso = [dataPkg stringByAppendingPathComponent:@"pso"];
    if (![fm fileExistsAtPath:pso]) pso = [localPkg stringByAppendingPathComponent:@"pso"];
    if ([fm fileExistsAtPath:pso]) setenv("DM_PSO_BUNDLE", pso.fileSystemRepresentation, 1);
    else unsetenv("DM_PSO_BUNDLE");

    setenv("DM_APP_DM", dmDir.fileSystemRepresentation, 1);
    strlcpy(g_active_tid, title_id, sizeof g_active_tid);
    atomic_store(&g_active_is_external, is_external ? 1 : 0);
    atomic_store(&g_external_disconnect_notified, 0);
    pthread_mutex_unlock(&g_sw_mu);

    sw_ensure_shared_users_env();
    // 5. Launch host preload & guest thread
    front_ios_start_guest_thread(dmDir.fileSystemRepresentation);
    return 1;
}

void sw_notify_external_io_error(int err_no) {
    if (!atomic_load(&g_active_is_external)) return;
    int expected = 0;
    if (!atomic_compare_exchange_strong(&g_external_disconnect_notified, &expected, 1)) return;
    fprintf(stderr, "switchitup: external drive I/O error (%d) during gameplay; flushing saves and returning to Home Menu\n", err_no);
    dispatch_async(dispatch_get_main_queue(), ^{
        save_sync_flush(5000);
        front_ios_return_to_menu();
        [NSNotificationCenter.defaultCenter postNotificationName:@"SwitchitupExternalDriveDisconnected"
                                                          object:nil
                                                        userInfo:@{@"errno": @(err_no)}];
    });
}

void sw_set_saves_root(const char *path) {
    if (path && *path) {
        [NSUserDefaults.standardUserDefaults setObject:@(path) forKey:@"sw.saves.root"];
    } else {
        [NSUserDefaults.standardUserDefaults removeObjectForKey:@"sw.saves.root"];
    }
}

extern unsigned dm_account_users_reload(void);

void sw_ensure_shared_users_env(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *custom = [NSUserDefaults.standardUserDefaults stringForKey:@"sw.saves.root"];
    NSString *savesRoot = (custom.length > 0) ? custom : [docs stringByAppendingPathComponent:@"Saves"];
    NSString *sharedUsers = [savesRoot stringByAppendingPathComponent:@"switchitup.users"];
    setenv("DM_USERS_FILE", sharedUsers.fileSystemRepresentation, 1);
    BOOL isDirectory = NO;
    if (custom.length && (![fm fileExistsAtPath:savesRoot isDirectory:&isDirectory] || !isDirectory)) {
        fprintf(stderr, "[RED] saves: selected folder unavailable: %s\n", savesRoot.fileSystemRepresentation);
        return;
    }
    NSError *error = nil;
    if (![fm createDirectoryAtPath:savesRoot withIntermediateDirectories:YES attributes:nil error:&error]) {
        fprintf(stderr, "[RED] saves: cannot open folder: %s\n", error.localizedDescription.UTF8String);
        return;
    }
    // One-time migration: if switchitup.users doesn't exist yet, adopt any existing per-game *.users registry.
    if (![fm fileExistsAtPath:sharedUsers]) {
        NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:savesRoot error:nil];
        for (NSString *item in items) {
            if ([item hasSuffix:@".users"] && ![item isEqualToString:@"switchitup.users"]) {
                NSString *src = [savesRoot stringByAppendingPathComponent:item];
                if ([fm copyItemAtPath:src toPath:sharedUsers error:nil]) break;
            }
        }
    }
    dm_account_users_reload();
}

void sw_prepare_save_env_for_title(const char *title_id) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    if (!docs.length) return;
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *tid = (title_id && *title_id) ? @(title_id) : @"";
    NSString *saveDir = resolve_saves_dir(docs, tid);
    NSString *custom = [NSUserDefaults.standardUserDefaults stringForKey:@"sw.saves.root"];
    BOOL isDirectory = NO;
    if (custom.length && (![fm fileExistsAtPath:custom isDirectory:&isDirectory] || !isDirectory)) {
        fprintf(stderr, "[RED] saves: selected folder unavailable: %s\n", custom.fileSystemRepresentation);
        return;
    }
    NSError *error = nil;
    if (![fm createDirectoryAtPath:saveDir withIntermediateDirectories:YES attributes:nil error:&error]) {
        fprintf(stderr, "[RED] saves: cannot prepare folder: %s\n", error.localizedDescription.UTF8String);
        return;
    }
    setenv("DM_SAVE", saveDir.fileSystemRepresentation, 1);
    sw_ensure_shared_users_env();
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
