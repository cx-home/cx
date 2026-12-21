// hook_suspend.c — cli_order_hook_test's harness (cx-private#2063). Built with
// -fsanitize-coverage=func,trace-pc-guard and linked with scripts/cli_order/order_cov.c,
// as make cli-order builds the coverage cli. It does to the hook what the collector does
// on macOS: a worker thread enters fresh functions (each first entry runs the hook) and
// the main thread suspends it with thread_suspend at an arbitrary point, then enters a
// fresh function of its own — as a GC mark worker did in box-p-h2063's stacks. A hook that
// takes a lock (stdio's FILE lock) is held by the suspended thread for some of those
// points and the main thread never returns: alarm() ends the run with SIGALRM.
// Exit 0: every trial returned.
#include <mach/mach.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <unistd.h>

#define PER 100
#define TRIALS 200
#define D1(p, n) __attribute__((noinline)) void p##n(void) { __asm__ volatile(""); }
#define D10(p, n) D1(p, n##0) D1(p, n##1) D1(p, n##2) D1(p, n##3) D1(p, n##4) D1(p, n##5) D1(p, n##6) D1(p, n##7) D1(p, n##8) D1(p, n##9)
#define D100(p, n) D10(p, n##0) D10(p, n##1) D10(p, n##2) D10(p, n##3) D10(p, n##4) D10(p, n##5) D10(p, n##6) D10(p, n##7) D10(p, n##8) D10(p, n##9)
#define D1000(p, n) D100(p, n##0) D100(p, n##1) D100(p, n##2) D100(p, n##3) D100(p, n##4) D100(p, n##5) D100(p, n##6) D100(p, n##7) D100(p, n##8) D100(p, n##9)
#define R1(p, n) p##n,
#define R10(p, n) R1(p, n##0) R1(p, n##1) R1(p, n##2) R1(p, n##3) R1(p, n##4) R1(p, n##5) R1(p, n##6) R1(p, n##7) R1(p, n##8) R1(p, n##9)
#define R100(p, n) R10(p, n##0) R10(p, n##1) R10(p, n##2) R10(p, n##3) R10(p, n##4) R10(p, n##5) R10(p, n##6) R10(p, n##7) R10(p, n##8) R10(p, n##9)
#define R1000(p, n) R100(p, n##0) R100(p, n##1) R100(p, n##2) R100(p, n##3) R100(p, n##4) R100(p, n##5) R100(p, n##6) R100(p, n##7) R100(p, n##8) R100(p, n##9)

// the worker's 20,000 functions (TRIALS x PER) and the main thread's 1,000 (one a trial)
D1000(w, 1) D1000(w, 2) D1000(w, 3) D1000(w, 4) D1000(w, 5) D1000(w, 6) D1000(w, 7) D1000(w, 8) D1000(w, 9)
D1000(w, 10) D1000(w, 11) D1000(w, 12) D1000(w, 13) D1000(w, 14) D1000(w, 15) D1000(w, 16) D1000(w, 17) D1000(w, 18)
D1000(w, 19) D1000(w, 20)
D1000(m, 1)
static void (*const wf[])(void) = {
	R1000(w, 1) R1000(w, 2) R1000(w, 3) R1000(w, 4) R1000(w, 5) R1000(w, 6) R1000(w, 7) R1000(w, 8) R1000(w, 9)
	R1000(w, 10) R1000(w, 11) R1000(w, 12) R1000(w, 13) R1000(w, 14) R1000(w, 15) R1000(w, 16) R1000(w, 17) R1000(w, 18)
	R1000(w, 19) R1000(w, 20)
};
static void (*const mf[])(void) = { R1000(m, 1) };

static atomic_int go = -1, done = -1;

__attribute__((no_sanitize("coverage"))) static void *worker(void *arg) {
	(void)arg;
	for (int t = 0; t < TRIALS; t++) {
		while (atomic_load(&go) != t) {
		}
		for (int i = 0; i < PER; i++) wf[t * PER + i]();
		atomic_store(&done, t);
	}
	return NULL;
}

__attribute__((no_sanitize("coverage"))) int main(void) {
	alarm(60);
	pthread_t th;
	pthread_create(&th, NULL, worker, NULL);
	mach_port_t port = pthread_mach_thread_np(th);
	srandom(2063);
	for (int t = 0; t < TRIALS; t++) {
		atomic_store(&go, t);
		usleep((useconds_t)(random() % 150));
		thread_suspend(port);
		mf[t]();
		thread_resume(port);
		while (atomic_load(&done) != t) {
		}
	}
	pthread_join(th, NULL);
	return 0;
}
