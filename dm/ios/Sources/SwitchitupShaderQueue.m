// SwitchitupShaderQueue.m: prepare another installed game's shader libraries while a different game is running.
//
// The running game's pipeline preparation is bound to process-wide state: the loaded shader map (g_shmap),
// the metallib directory, the pipeline archive folder (DM_PSO_ARCHIVE), the depth mode and the warm counters.
// Driving that path for a second game would mix the two games' shaders and caches.
//
// This queue never touches that state. It opens the other game's own msl folder or b-<chain>.img, loads each
// metallib with the shared Metal device and creates its functions, which is the device-wide Metal compile of
// those libraries. Progress is a count written only into that game's own PipelineCache folder.
// It does not write the other game's pso_archive: pipeline descriptors depend on the running game's state.
// Work is serial, background QoS, paced, and pauses while memory headroom is low. The saved count resumes later.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <os/proc.h>
#include <stdatomic.h>
#include <unistd.h>
#include <pthread.h>
#include <pthread/qos.h>
#include "SwitchitupRuntime.h"
#include "../../gfx/nvn/msl_image.h"
#include "../../gfx/nvn/dmsh_chain.h"

static NSMutableArray<NSDictionary *> *g_queue;
static NSLock *g_lock;
static _Atomic int g_running;
static _Atomic int g_cancel;
static _Atomic int g_state;   // 0 idle, 1 running, 2 paused for memory, 3 done, 4 failed
static _Atomic long g_done, g_total;
static char g_tid[32];

static void ensure(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        g_queue = [NSMutableArray array];
        g_lock = [NSLock new];
    });
}

static NSString *progress_path(NSString *dir) {
    return [dir stringByAppendingPathComponent:@"shader_library_prepare.txt"];
}

static long read_progress(NSString *dir) {
    NSString *s = [NSString stringWithContentsOfFile:progress_path(dir) encoding:NSUTF8StringEncoding error:nil];
    return s ? MAX(0, s.integerValue) : 0;
}

static void write_progress(NSString *dir, long done) {
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [[NSString stringWithFormat:@"%ld\n", done] writeToFile:progress_path(dir) atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

static int memory_low(void) {
    size_t avail = os_proc_available_memory();
    return avail > 0 && avail < (size_t)512 * 1024 * 1024;
}

static void compile_library(id<MTLDevice> dev, NSData *data) {
    if (!data.length) return;
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithData:dispatch_data_create(data.bytes, data.length, nil, DISPATCH_DATA_DESTRUCTOR_DEFAULT) error:&err];
    if (!lib) return;
    for (NSString *name in lib.functionNames) {
        @autoreleasepool { (void)[lib newFunctionWithName:name]; }
    }
}

static NSArray<NSData *> *load_libraries(NSString *mslDir) {
    NSMutableArray<NSData *> *out = [NSMutableArray array];
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *chain = [NSString stringWithFormat:@"b-%s", DMSH_CHAIN];
    NSString *folder = [mslDir stringByAppendingPathComponent:chain];
    BOOL isDir = NO;
    if ([fm fileExistsAtPath:folder isDirectory:&isDir] && isDir) {
        for (NSString *name in [[fm contentsOfDirectoryAtPath:folder error:nil] sortedArrayUsingSelector:@selector(compare:)]) {
            if (![name hasSuffix:@".metallib"]) continue;
            NSData *d = [NSData dataWithContentsOfFile:[folder stringByAppendingPathComponent:name] options:NSDataReadingMappedIfSafe error:nil];
            if (d) [out addObject:d];
        }
        if (out.count) return out;
    }
    NSString *img = [folder stringByAppendingString:@".img"];
    romfs_img *m = romfs_image_open(img.fileSystemRepresentation);
    if (!m) return out;
    for (uint64_t i = 1; i < m->n; i++) {
        const img_ent *x = &m->e[i];
        if (!x->type || x->nlen < 9) continue;
        if (memcmp(m->names + x->name + x->nlen - 9, ".metallib", 9)) continue;
        msl_map f;
        if (!msl_image_map(m, x, &f)) continue;
        NSData *d = [NSData dataWithBytes:f.data length:f.size];
        munmap(f.base, f.base_len);
        if (d) [out addObject:d];
    }
    romfs_image_close(m);
    return out;
}

static void run_one(NSDictionary *job) {
    NSString *tid = job[@"tid"];
    NSString *msl = job[@"msl"];
    NSString *prog = job[@"progress"];
    strlcpy(g_tid, tid.UTF8String ?: "", sizeof g_tid);
    atomic_store(&g_state, 1);
    NSArray<NSData *> *libs = load_libraries(msl);
    long total = (long)libs.count;
    long done = read_progress(prog);
    if (done > total) done = 0;
    atomic_store(&g_total, total);
    atomic_store(&g_done, done);
    if (total == 0) { atomic_store(&g_state, 4); return; }
    id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
    if (!dev) { atomic_store(&g_state, 4); return; }
    pthread_set_qos_class_self_np(QOS_CLASS_BACKGROUND, 0);
    for (long i = done; i < total; i++) {
        if (atomic_load(&g_cancel)) { write_progress(prog, i); atomic_store(&g_state, 0); return; }
        while (memory_low()) {
            atomic_store(&g_state, 2);
            write_progress(prog, i);
            if (atomic_load(&g_cancel)) { atomic_store(&g_state, 0); return; }
            usleep(500000);
        }
        atomic_store(&g_state, 1);
        @autoreleasepool { compile_library(dev, libs[(NSUInteger)i]); }
        atomic_store(&g_done, i + 1);
        write_progress(prog, i + 1);
        usleep(30000);
    }
    atomic_store(&g_state, 3);
}

static void pump(void) {
    if (atomic_exchange(&g_running, 1)) return;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_BACKGROUND, 0), ^{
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

void sw_shader_queue_start(const char *title_id, const char *msl_dir, const char *progress_dir) {
    if (!title_id || !msl_dir || !progress_dir) return;
    ensure();
    NSDictionary *job = @{ @"tid": @(title_id), @"msl": @(msl_dir), @"progress": @(progress_dir) };
    [g_lock lock];
    BOOL dup = NO;
    if (g_tid[0] && !strcmp(g_tid, title_id) && (atomic_load(&g_state) == 1 || atomic_load(&g_state) == 2)) dup = YES;
    for (NSDictionary *q in g_queue) if ([q[@"tid"] isEqualToString:job[@"tid"]]) dup = YES;
    if (!dup) [g_queue addObject:job];
    [g_lock unlock];
    if (!dup) pump();
}

void sw_shader_queue_cancel(void) {
    ensure();
    atomic_store(&g_cancel, 1);
    [g_lock lock];
    [g_queue removeAllObjects];
    [g_lock unlock];
}

int sw_shader_queue_progress(char *title_id, size_t cap, long *done, long *total, int *state) {
    int st = atomic_load(&g_state);
    if (title_id && cap) strlcpy(title_id, g_tid, cap);
    if (done) *done = atomic_load(&g_done);
    if (total) *total = atomic_load(&g_total);
    if (state) *state = st;
    return st == 1 || st == 2;
}
