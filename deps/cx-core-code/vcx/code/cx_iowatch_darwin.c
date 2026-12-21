// cx_iowatch_darwin.h — C shim for cx-stdlib/io's continuous filesystem watch
// (io.md §3.7; cxstore #128-B), built on the macOS FSEvents API.
//
// FSEvents is the only macOS facility that watches a whole subtree recursively
// AND sees files created in subdirectories after the watch begins (a per-fd
// kqueue does not — hence FSEvents, per the locked contract). It requires a
// dedicated thread running a CFRunLoop: cx_iowatch_fse_run creates the stream,
// publishes the run loop ref back to V (so watch-close can stop it), then blocks
// in CFRunLoopRun until cx_iowatch_fse_stop breaks it from the V eval thread.
//
// The stream callback classifies each event and calls back into V
// (cx_iowatch_emit, an @[export] V function) to push it onto the watcher's
// channel — the channel is thread-safe, so no lock crosses the thread boundary.
// CoreServices-only, opened at the first watch (below); compiled solely by the
// _darwin-guarded .c.v.
#ifndef CX_IOWATCH_DARWIN_H
#define CX_IOWATCH_DARWIN_H

#if defined(__APPLE__)

#include <CoreServices/CoreServices.h>
#include <dlfcn.h>
#include <pthread.h>
#include <sys/stat.h>
#include <string.h>

// CoreServices and CoreFoundation are OPENED ON THE FIRST WATCH, never linked
// (cx-core-code#111): a binary that links them pays ~4.4 MB of resident pages at
// every start — the frameworks' initializers and the dylibs they pull in — for a
// facility almost no program uses (an empty C program: 1.6 MB max RSS; the same
// linked against CoreFoundation: 6.0 MB). The header above supplies the types
// and constants only; every function and the two data symbols FSEvents needs
// are resolved here, once, by dlsym.
static struct {
    int ok;
    __typeof__(&CFStringCreateWithCString) string_create;
    __typeof__(&CFArrayCreate) array_create;
    __typeof__(&CFRelease) release;
    __typeof__(&CFRunLoopGetCurrent) runloop_current;
    __typeof__(&CFRunLoopRun) runloop_run;
    __typeof__(&CFRunLoopStop) runloop_stop;
    __typeof__(&CFRunLoopWakeUp) runloop_wakeup;
    __typeof__(&FSEventStreamCreate) stream_create;
    __typeof__(&FSEventStreamScheduleWithRunLoop) stream_schedule;
    __typeof__(&FSEventStreamStart) stream_start;
    __typeof__(&FSEventStreamStop) stream_stop;
    __typeof__(&FSEventStreamInvalidate) stream_invalidate;
    __typeof__(&FSEventStreamRelease) stream_release;
    const CFArrayCallBacks *array_callbacks; // &kCFTypeArrayCallBacks
    const CFStringRef *default_mode;         // &kCFRunLoopDefaultMode
} cx_fse;
static pthread_once_t cx_fse_once = PTHREAD_ONCE_INIT;

static void cx_fse_load(void) {
    void *cf = dlopen("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation", RTLD_LAZY | RTLD_LOCAL);
    void *cs = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    if (!cf || !cs) return;
#define CX_FSE_SYM(h, field, name) cx_fse.field = (__typeof__(cx_fse.field))dlsym(h, name); if (!cx_fse.field) return;
    CX_FSE_SYM(cf, string_create, "CFStringCreateWithCString")
    CX_FSE_SYM(cf, array_create, "CFArrayCreate")
    CX_FSE_SYM(cf, release, "CFRelease")
    CX_FSE_SYM(cf, runloop_current, "CFRunLoopGetCurrent")
    CX_FSE_SYM(cf, runloop_run, "CFRunLoopRun")
    CX_FSE_SYM(cf, runloop_stop, "CFRunLoopStop")
    CX_FSE_SYM(cf, runloop_wakeup, "CFRunLoopWakeUp")
    CX_FSE_SYM(cf, array_callbacks, "kCFTypeArrayCallBacks")
    CX_FSE_SYM(cf, default_mode, "kCFRunLoopDefaultMode")
    CX_FSE_SYM(cs, stream_create, "FSEventStreamCreate")
    CX_FSE_SYM(cs, stream_schedule, "FSEventStreamScheduleWithRunLoop")
    CX_FSE_SYM(cs, stream_start, "FSEventStreamStart")
    CX_FSE_SYM(cs, stream_stop, "FSEventStreamStop")
    CX_FSE_SYM(cs, stream_invalidate, "FSEventStreamInvalidate")
    CX_FSE_SYM(cs, stream_release, "FSEventStreamRelease")
#undef CX_FSE_SYM
    cx_fse.ok = 1;
}

// Implemented in V (@[export]). `watcher` is the &Watcher pointer passed as the
// FSEvents context info; `op`: 1 created, 2 modified, 3 deleted, 4 overflow.
// `path` is non-const to match V's emitted `char*` signature exactly (a const
// mismatch is a hard C type conflict).
extern void cx_iowatch_emit(void *watcher, char *path, int op);
// Implemented in V (@[export]). Publishes the run loop ref (NULL on setup
// failure) and signals the `started` gate so watch-open can return.
extern void cx_iowatch_publish_runloop(void *watcher, void *runloop);

// Classify FSEvents flags into the contract's op codes. Overflow
// (MustScanSubDirs) wins. Otherwise filesystem existence is ground truth — a
// path that no longer exists is a deletion regardless of which flags coalesced;
// a created/renamed-in path that exists is a creation; everything else that
// still exists is treated as a modification.
static int cx_fse_op(FSEventStreamEventFlags f, const char *path) {
    if (f & kFSEventStreamEventFlagMustScanSubDirs) return 4;
    struct stat st;
    if (lstat(path, &st) != 0) return 3;
    if (f & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRenamed))
        return 1;
    return 2;
}

static void cx_fse_cb(ConstFSEventStreamRef stream, void *info,
                      size_t n, void *paths,
                      const FSEventStreamEventFlags flags[],
                      const FSEventStreamEventId ids[]) {
    (void)stream;
    (void)ids;
    char **pp = (char **)paths;
    for (size_t i = 0; i < n; i++) {
        int op = cx_fse_op(flags[i], pp[i]);
        if (op == 4) {
            cx_iowatch_emit(info, (char *)"", 4); // overflow → no path; rescan
            continue;
        }
        cx_iowatch_emit(info, pp[i], op);
    }
}

// Backend thread body (spawned from V). Blocks in CFRunLoopRun until stopped.
void cx_iowatch_fse_run(void *watcher, const char *root) {
    pthread_once(&cx_fse_once, cx_fse_load);
    // The frameworks did not open: the same refusal as a stream that did not start.
    if (!cx_fse.ok) { cx_iowatch_publish_runloop(watcher, NULL); return; }
    CFStringRef cfpath = cx_fse.string_create(NULL, root, kCFStringEncodingUTF8);
    if (!cfpath) { cx_iowatch_publish_runloop(watcher, NULL); return; }
    CFArrayRef paths = cx_fse.array_create(NULL, (const void **)&cfpath, 1, cx_fse.array_callbacks);
    FSEventStreamContext ctx;
    memset(&ctx, 0, sizeof(ctx));
    ctx.info = watcher;
    FSEventStreamRef stream = cx_fse.stream_create(
        NULL, &cx_fse_cb, &ctx, paths, kFSEventStreamEventIdSinceNow, 0.05,
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer |
        kFSEventStreamCreateFlagWatchRoot);
    cx_fse.release(paths);
    cx_fse.release(cfpath);
    if (!stream) { cx_iowatch_publish_runloop(watcher, NULL); return; }
    CFRunLoopRef rl = cx_fse.runloop_current();
    cx_fse.stream_schedule(stream, rl, *cx_fse.default_mode);
    if (!cx_fse.stream_start(stream)) {
        cx_fse.stream_invalidate(stream);
        cx_fse.stream_release(stream);
        cx_iowatch_publish_runloop(watcher, NULL);
        return;
    }
    cx_iowatch_publish_runloop(watcher, (void *)rl);
    cx_fse.runloop_run(); // blocks until cx_iowatch_fse_stop
    cx_fse.stream_stop(stream);
    cx_fse.stream_invalidate(stream);
    cx_fse.stream_release(stream);
}

// Called from the V eval thread (watch-close) to break CFRunLoopRun. A run loop
// was published, so the frameworks are open.
void cx_iowatch_fse_stop(void *runloop) {
    if (!runloop || !cx_fse.ok) return;
    CFRunLoopRef rl = (CFRunLoopRef)runloop;
    cx_fse.runloop_stop(rl);
    cx_fse.runloop_wakeup(rl);
}

#endif // __APPLE__
#endif // CX_IOWATCH_DARWIN_H
