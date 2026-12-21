/*
 * host_safe_region_probe.c — a host runtime that OWNS the collector's suspend
 * signal and keeps threads outside libcx while collections run
 * (cx-private#834; the darwin twin was cx-private#743).
 *
 * The shape of a Go host: every notify-class signal has the host's handler
 * installed over the library's, and a user-generated (SI_USER) signal is never
 * forwarded — so the collector's suspend ack from a thread that is executing
 * host code never arrives, and a stop-the-world that needs that thread hangs
 * (vgc_platform.h: the 0x0acd spin). On linux this probe installs exactly such
 * a handler on vgc's suspend signal (SIGRTMIN+6, Boehm's GC_SIG_SUSPEND
 * precedent; PROBE_SIG overrides) AFTER the library's constructor ran, so the
 * host wins, as Go does. On darwin the collector is signal-free (mach
 * thread_suspend) and the probe grades the same contract through that path.
 *
 * What runs: `parkers` host threads each make one libcx call (registering
 * themselves with the collector on their first V allocation) and then spin in
 * HOST code, calling back in every few thousand spins (the exit handshake of
 * the safe region: a call that starts while a stop-the-world is in progress
 * blocks until the world resumes). One churner converts a document in a loop
 * so collections fire (run with VGC_NEXT_GC_MB=4 to force many). The contract
 * under test (spec/03-approved/core/abi.md §1.5.6): between calls a host
 * thread is a GC-safe region — the collector takes its roots from the stack
 * prefix it recorded at the end of the last call and never has to stop it.
 *
 * Exit 0: every iteration finished. Exit 2: the watchdog fired — a collection
 * waited on a host thread that could not be stopped (the #834 hang).
 *
 * Usage: PROBE_ITERS=2000 PROBE_PARKERS=4 PROBE_TIMEOUT=60 ./host_safe_region_probe
 */
#define _GNU_SOURCE
#include <pthread.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "cx.h"

static atomic_int stop_flag;
static atomic_long parker_calls;
static atomic_long swallowed;

static long env_long(const char* name, long dflt) {
    const char* v = getenv(name);
    return (v && *v) ? strtol(v, 0, 10) : dflt;
}

#ifdef __linux__
/* The host's handler: consumes the signal, acks nothing, forwards nothing. */
static void swallow(int sig, siginfo_t* si, void* uc) {
    (void)sig; (void)si; (void)uc;
    atomic_fetch_add(&swallowed, 1);
}
#endif

static const char* doc =
    "[root [items"
    " [item id=1 name=alpha v=1.5 [tags a b c]]"
    " [item id=2 name=beta v=2.5 [tags d e f]]"
    " [item id=3 name=gamma v=3.5 [tags g h i]]"
    " [item id=4 name=delta v=4.5 [tags j k l]]"
    "]]";

static void one_call(void) {
    char* err = 0;
    char* out = cx_to_json(doc, &err);
    if (!out) {
        fprintf(stderr, "cx_to_json failed: %s\n", err ? err : "(no message)");
        if (err) cx_free(err);
        _exit(3);
    }
    cx_free(out);
}

static atomic_long events_pulled;

/* A parker holds an OPEN events handle across its whole time outside the
 * library (§1.5.6: the open pinned it, so the host may keep it anywhere — here
 * a local the optimizer is free to keep in a register), then drains it: a
 * handle the collector had reclaimed would garble or crash the drain. */
static void* parker(void* arg) {
    (void)arg;
    cx_thread_register();
    char* err = 0;
    cx_events_handle h = cx_events_open(doc, &err); /* registers this thread: its first V allocation */
    if (!h) {
        fprintf(stderr, "cx_events_open failed: %s\n", err ? err : "(no message)");
        _exit(3);
    }
    uint64_t spins = 0;
    while (!atomic_load(&stop_flag)) {
        spins++;
        if ((spins & 0xfffff) == 0) {
            one_call(); /* the exit handshake: block if a stop-the-world is in progress */
            atomic_fetch_add(&parker_calls, 1);
        }
    }
    long n = 0;
    for (;;) {
        char* ev = cx_events_next(h, &err);
        if (!ev) {
            if (err) {
                fprintf(stderr, "cx_events_next failed after %ld events: %s\n", n, err);
                _exit(3);
            }
            break;
        }
        n++;
        cx_free(ev);
    }
    if (n < 10) { /* the document above yields well over ten events */
        fprintf(stderr, "cx_events_next drained only %ld events from a handle held across collections\n", n);
        _exit(3);
    }
    atomic_fetch_add(&events_pulled, n);
    cx_events_close(h);
    cx_thread_unregister();
    return 0;
}

static void* watchdog(void* arg) {
    long secs = *(long*)arg;
    for (long i = 0; i < secs * 10; i++) {
        usleep(100000);
        if (atomic_load(&stop_flag)) return 0;
    }
    fprintf(stderr, "RESULT hang: %ld s without finishing (parker calls=%ld, swallowed=%ld)\n",
            secs, atomic_load(&parker_calls), atomic_load(&swallowed));
    _exit(2);
}

int main(void) {
    long iters = env_long("PROBE_ITERS", 2000);
    long nparkers = env_long("PROBE_PARKERS", 4);
    long timeout = env_long("PROBE_TIMEOUT", 60);
    cx_init();
#ifdef __linux__
    {
        int sig = (int)env_long("PROBE_SIG", SIGRTMIN + 6);
        struct sigaction sa;
        memset(&sa, 0, sizeof sa);
        sa.sa_sigaction = swallow;
        sa.sa_flags = SA_SIGINFO | SA_RESTART;
        sigemptyset(&sa.sa_mask);
        if (sigaction(sig, &sa, 0) != 0) {
            perror("sigaction");
            return 4;
        }
    }
#endif
    pthread_t wd;
    pthread_create(&wd, 0, watchdog, &timeout);
    pthread_t* th = calloc((size_t)nparkers, sizeof *th);
    for (long i = 0; i < nparkers; i++) pthread_create(&th[i], 0, parker, 0);
    /* the churner: this thread */
    cx_thread_register();
    for (long i = 0; i < iters; i++) one_call();
    atomic_store(&stop_flag, 1);
    for (long i = 0; i < nparkers; i++) pthread_join(th[i], 0);
    printf("RESULT ok iters=%ld parkers=%ld parker_calls=%ld events_pulled=%ld swallowed=%ld\n", iters,
           nparkers, atomic_load(&parker_calls), atomic_load(&events_pulled), atomic_load(&swallowed));
    return 0;
}
