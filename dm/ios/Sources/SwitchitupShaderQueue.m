// SwitchitupShaderQueue.m: prepare another installed game's shaders and Metal 4 pipeline archive in the background.
// Calls dm_bg_prepare_game_pso() in nvn_mtl.m so the compiled bases are written to that game's own pso_archive/
// in the exact indexed format that nvn_mtl.m reuses on launch, while coordinating with g_ser_mu so active gameplay
// never stalls or crashes. Works for both internal and external storage.
#import <Foundation/Foundation.h>
#include <os/proc.h>
#include <stdatomic.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <string.h>
#include "SwitchitupRuntime.h"

extern int dm_bg_prepare_game_pso(const char *dm_dir,
                                  const char *msl_dir,
                                  const char *cache_dir,
                                  const _Atomic int *cancel_flag,
                                  int (*should_pause)(void),
                                  int (*is_game_active)(void),
                                  void (*on_progress)(long done, long total, long compiled, int state),
                                  char *err_out,
                                  size_t err_cap);

static NSMutableArray<NSDictionary *> *g_queue;
static NSLock *g_lock;
static _Atomic int g_running;
static _Atomic int g_cancel;
static _Atomic int g_state;   // 0 idle, 1 compiling, 2 paused for memory, 3 done, 4 failed, 5 scanning, 6 saving archive
static _Atomic long g_done, g_total, g_compiled;
static char g_tid[32];
static char g_name[160];
static char g_err[384];

static void ensure(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_queue = [NSMutableArray array];
        g_lock = [NSLock new];
    });
}

static int memory_low(void) {
    size_t avail = os_proc_available_memory();
    return avail > 0 && avail < (size_t)512 * 1024 * 1024;
}

static int game_is_actively_playing(void) {
    char active[32] = {0};
    return sw_active_title_id(active, sizeof active) && !sw_game_is_suspended();
}

static void on_pso_progress(long done, long total, long compiled, int state) {
    atomic_store(&g_total, total);
    atomic_store(&g_done, done);
    atomic_store(&g_compiled, compiled);
    atomic_store(&g_state, state);
}

static void run_one(NSDictionary *job) {
    NSString *tid = job[@"tid"];
    NSString *name = job[@"name"];
    NSString *dm = job[@"dm"];
    NSString *msl = job[@"msl"];
    NSString *cache = job[@"cache"];

    [g_lock lock];
    strlcpy(g_tid, tid.UTF8String ?: "", sizeof g_tid);
    strlcpy(g_name, (name.length ? name : tid).UTF8String ?: "", sizeof g_name);
    g_err[0] = 0;
    [g_lock unlock];

    atomic_store(&g_done, 0);
    atomic_store(&g_total, 0);
    atomic_store(&g_compiled, 0);
    atomic_store(&g_state, 5);

    pthread_set_qos_class_self_np(game_is_actively_playing() ? QOS_CLASS_BACKGROUND : QOS_CLASS_UTILITY, 0);
    char err_buf[384] = {0};
    int rc = dm_bg_prepare_game_pso(dm.fileSystemRepresentation,
                                    msl.fileSystemRepresentation,
                                    cache.fileSystemRepresentation,
                                    &g_cancel,
                                    memory_low,
                                    game_is_actively_playing,
                                    on_pso_progress,
                                    err_buf,
                                    sizeof err_buf);
    if (rc == 0) {
        atomic_store(&g_state, 3);
    } else if (rc == 1) {
        atomic_store(&g_state, 0);
    } else {
        [g_lock lock];
        strlcpy(g_err, err_buf[0] ? err_buf : "Could not prepare shaders.", sizeof g_err);
        [g_lock unlock];
        atomic_store(&g_state, 4);
    }
    front_ios_bg_bar_refresh();
}

static void pump(void) {
    if (atomic_exchange(&g_running, 1)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        for (;;) {
            NSDictionary *job = nil;
            [g_lock lock];
            if (g_queue.count) { job = g_queue.firstObject; [g_queue removeObjectAtIndex:0]; }
            [g_lock unlock];
            if (!job) break;
            atomic_store(&g_cancel, 0);
            run_one(job);
        }
        atomic_store(&g_running, 0);
    });
}

void sw_shader_queue_start_ex(const char *title_id,
                              const char *game_name,
                              const char *dm_dir,
                              const char *msl_dir,
                              const char *cache_dir) {
    if (!title_id || !*title_id || !dm_dir || !*dm_dir || !msl_dir || !*msl_dir || !cache_dir || !*cache_dir) return;
    ensure();
    NSString *tidStr = @(title_id);
    NSString *nameStr = (game_name && *game_name) ? @(game_name) : tidStr;
    NSDictionary *job = @{
        @"tid": tidStr,
        @"name": nameStr,
        @"dm": @(dm_dir),
        @"msl": @(msl_dir),
        @"cache": @(cache_dir),
    };
    [g_lock lock];
    BOOL dup = NO;
    int curState = atomic_load(&g_state);
    if (g_tid[0] && !strcmp(g_tid, title_id) && (curState == 1 || curState == 2 || curState == 5 || curState == 6)) dup = YES;
    for (NSDictionary *q in g_queue) {
        if ([q[@"tid"] isEqualToString:tidStr]) { dup = YES; break; }
    }
    if (!dup) {
        [g_queue addObject:job];
        if (!atomic_load(&g_running)) {
            strlcpy(g_tid, tidStr.UTF8String ?: "", sizeof g_tid);
            strlcpy(g_name, nameStr.UTF8String ?: "", sizeof g_name);
            g_err[0] = 0;
            atomic_store(&g_done, 0);
            atomic_store(&g_total, 0);
            atomic_store(&g_compiled, 0);
            atomic_store(&g_state, 5);
        }
    }
    [g_lock unlock];
    if (!dup) {
        pump();
        front_ios_bg_bar_refresh();
    }
}

void sw_shader_queue_start(const char *title_id, const char *msl_dir, const char *progress_dir) {
    if (!title_id || !msl_dir || !progress_dir) return;
    NSString *msl = @(msl_dir);
    NSString *dm = [[msl stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"dm"];
    sw_shader_queue_start_ex(title_id, title_id, dm.fileSystemRepresentation, msl_dir, progress_dir);
}

void sw_shader_queue_cancel(void) {
    ensure();
    atomic_store(&g_cancel, 1);
    [g_lock lock];
    [g_queue removeAllObjects];
    if (!atomic_load(&g_running)) {
        atomic_store(&g_state, 0);
        g_err[0] = 0;
    }
    [g_lock unlock];
    front_ios_bg_bar_refresh();
}

void sw_shader_queue_dismiss(void) {
    ensure();
    int st = atomic_load(&g_state);
    if (st == 3 || st == 4) {
        [g_lock lock];
        atomic_store(&g_state, 0);
        g_err[0] = 0;
        [g_lock unlock];
        front_ios_bg_bar_refresh();
    }
}

int sw_shader_queue_progress(char *title_id, size_t cap, long *done, long *total, int *state) {
    return sw_shader_queue_status(title_id, cap, NULL, 0, NULL, 0, done, total, state);
}

int sw_shader_queue_status(char *title_id, size_t tid_cap,
                           char *game_name, size_t name_cap,
                           char *err_out, size_t err_cap,
                           long *done, long *total, int *state) {
    ensure();
    int st = atomic_load(&g_state);
    [g_lock lock];
    if (title_id && tid_cap) strlcpy(title_id, g_tid, tid_cap);
    if (game_name && name_cap) strlcpy(game_name, g_name, name_cap);
    if (err_out && err_cap) strlcpy(err_out, g_err, err_cap);
    [g_lock unlock];
    if (done) *done = atomic_load(&g_done);
    if (total) *total = atomic_load(&g_total);
    if (state) *state = st;
    return st == 1 || st == 2 || st == 5 || st == 6;
}

long sw_shader_queue_compiled(void) {
    return atomic_load(&g_compiled);
}
