/* cx_native_gc_unit.c — native code the way s2b emits it, reaching the
 * collector only through include/cx_native_gc.h and the driver's exported
 * allocation calls (cxn_alloc = the runtime's GC allocation, cxn_collect =
 * gc_collect). Each mode is one of the header's rules under a forced
 * collection; a RED variant breaks the rule so the test shows the loss the
 * rule prevents. */
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <unistd.h>
#include "cx_native_gc.h"
#include "cx_native_gc_unit.h"

void* cxn_alloc(int len, unsigned char fill); /* driver.v: V's GC malloc + memset */
void cxn_collect(void);                       /* driver.v: gc_collect() */
void cxn_churn(int n);                        /* driver.v: n GC allocations, dropped */

#define LEN 2048
#define NREF 12
#define MASK ((uintptr_t)0x5a5a5a5a5a5a5a5aULL)

static int whole(const unsigned char* p, unsigned char fill) {
	for (int k = 0; k < LEN; k += 97) if (p[k] != fill) return 0;
	return 1;
}

/* Rule 1 — frame slots in C locals. The refs live in this frame only (a C
 * array on the stack, a conservative-scan root); the collector runs
 * `rounds` times with churn in between; every buffer must still read whole. */
__attribute__((noinline)) int cxn_frames(int rounds) {
	void* slot[NREF];
	for (int i = 0; i < NREF; i++) slot[i] = cxn_alloc(LEN, (unsigned char)(0x10 + i));
	int bad = 0;
	for (int r = 0; r < rounds; r++) {
		cxn_collect();
		cxn_churn(4000);
		for (int i = 0; i < NREF; i++) if (!whole((unsigned char*)slot[i], (unsigned char)(0x10 + i))) bad++;
	}
	return bad;
}

/* Rule 1 + 4 — native threads. Each thread takes one buffer through a
 * masked handoff (the data segment scan sees no pointer), holds it only in a
 * local while main collects and churns, then checks it. attach=1: the thread
 * attaches first (rule 4); attach=0 is the RED variant: the thread never
 * registers and never allocates, so the collector cannot see its stack. */
static uintptr_t hand[64];
static volatile int go, held, release_, tbad, tmode;
static pthread_mutex_t mu = PTHREAD_MUTEX_INITIALIZER;
static void bump(volatile int* c) { pthread_mutex_lock(&mu); (*c)++; pthread_mutex_unlock(&mu); }
static void* holder(void* a) {
	int i = (int)(intptr_t)a;
	if (tmode == 1) CX_THREAD_ATTACH();
	while (!go) usleep(200);
	unsigned char* p = (unsigned char*)(hand[i] ^ MASK);
	if (tmode == 2) p = (unsigned char*)cxn_alloc(LEN, (unsigned char)(0xA0 + i)); /* the thread's own allocation registers it */
	/* the slot holds the POINTER ITSELF from here on: without this the
	 * compiler keeps the masked word and unmasks it at the use, and the
	 * conservative scan sees no pointer (8/8 lost on this box, 10-15) */
	__asm__ volatile("" : "+r"(p));
	bump(&held);
	while (!release_) usleep(500);
	if (!whole(p, (unsigned char)(0xA0 + i))) bump(&tbad);
	return 0;
}
int cxn_threads(int attach, int n) {
	pthread_t tid[64];
	if (n > 64) n = 64;
	go = held = release_ = tbad = 0; tmode = attach;
	for (int i = 0; i < n; i++) hand[i] = (uintptr_t)cxn_alloc(LEN, (unsigned char)(0xA0 + i)) ^ MASK;
	for (int i = 0; i < n; i++) pthread_create(&tid[i], 0, holder, (void*)(intptr_t)i);
	go = 1;
	while (held < n) usleep(500);
	/* main holds nothing now: the only references are the threads' locals */
	for (int r = 0; r < 6; r++) { cxn_collect(); cxn_churn(4000); }
	release_ = 1;
	for (int i = 0; i < n; i++) pthread_join(tid[i], 0);
	return tbad;
}

/* Rule 2 — heap stores. `frame` is a V-allocated struct of 12 void* fields
 * and `a`, `b` the data pointers of two V []voidptr of n elements (what cgen
 * passes as the gate's base for a field store and an element store): OLD
 * containers. The buffers are allocated before any cycle runs; the driver's
 * collector thread then runs cycles back to back while this thread MOVES each
 * buffer between the containers, clearing the source — gated=1 through
 * CX_STORE_REF on both the store and the clear, gated=0 (RED) with raw stores.
 * Between moves a buffer is reachable from one container only, never from
 * this frame: a concurrent mark that scanned the destination already and the
 * source not yet loses it without the barrier. After every round each buffer
 * must read whole. */
#define FR 12
int cxn_stores(int gated, void* frame, void* a_, void* b_, int n, int steps) {
	void** f = (void**)frame;
	void** a = (void**)a_;
	void** b = (void**)b_;
	int bad = 0;
	for (int i = 0; i < n; i++) {
		void* p = cxn_alloc(LEN, (unsigned char)(0x30 + (i & 63)));
		if (gated) CX_STORE_REF(a, a[i], p); else a[i] = p;
	}
	for (int i = 0; i < FR; i++) {
		void* p = cxn_alloc(LEN, (unsigned char)(0x80 + i));
		if (gated) CX_STORE_REF(f, f[i], p); else f[i] = p;
	}
	for (int s = 0; s < steps; s++) {
		for (int i = 0; i < n; i++) {           /* a -> b */
			if (gated) { CX_STORE_REF(b, b[i], a[i]); CX_STORE_REF(a, a[i], (void*)0); }
			else { b[i] = a[i]; a[i] = 0; }
		}
		for (int i = 0; i < FR; i++) {          /* f[i] <-> b's tail slot: the field flavour */
			int j = n - 1 - i;
			void* t = b[j];                     /* transient: this frame holds t for four stores */
			if (gated) { CX_STORE_REF(b, b[j], f[i]); CX_STORE_REF(f, f[i], (void*)0); CX_STORE_REF(f, f[i], b[j]); CX_STORE_REF(b, b[j], t); }
			else { b[j] = f[i]; f[i] = 0; f[i] = b[j]; b[j] = t; }
		}
		cxn_churn(64);
		for (int i = 0; i < n; i++) {           /* b -> a */
			if (gated) { CX_STORE_REF(a, a[i], b[i]); CX_STORE_REF(b, b[i], (void*)0); }
			else { a[i] = b[i]; b[i] = 0; }
		}
		cxn_churn(64);
		for (int i = 0; i < n; i++)
			if (!whole((unsigned char*)a[i], (unsigned char)(0x30 + (i & 63)))) bad++;
		for (int i = 0; i < FR; i++)
			if (!whole((unsigned char*)f[i], (unsigned char)(0x80 + i))) bad++;
	}
	return bad;
}

/* Rule 2 under k mutators — the MP cell of the linkage's cost row (BARS-2):
 * k native pthreads, each attached (rule 4) and each moving its OWN 1024 + 12
 * refs between its own two V arrays and V struct (cxn_stores above, gated or
 * RED) under the driver's one collector thread. The barrier is one atomic
 * byte store on the span's dirty flag, taken only while the mark is
 * concurrent, so k mutators should scale as k independent store streams do;
 * the collector's rescans grow with the dirty spans. Returns the sum of bad. */
struct mt_arg { int gated; void* f; void* a; void* b; int n; int steps; int bad; };
static void* mt_run(void* v) {
	struct mt_arg* m = (struct mt_arg*)v;
	CX_THREAD_ATTACH();
	m->bad = cxn_stores(m->gated, m->f, m->a, m->b, m->n, m->steps);
	return 0;
}
int cxn_stores_mt(int gated, void** frames, void** as, void** bs, int n, int steps, int k) {
	pthread_t tid[64];
	struct mt_arg arg[64];
	if (k > 64) k = 64;
	if (k < 1) k = 1;
	for (int i = 0; i < k; i++) {
		arg[i].gated = gated; arg[i].f = frames[i]; arg[i].a = as[i]; arg[i].b = bs[i];
		arg[i].n = n; arg[i].steps = steps; arg[i].bad = 0;
		pthread_create(&tid[i], 0, mt_run, &arg[i]);
	}
	int bad = 0;
	for (int i = 0; i < k; i++) { pthread_join(tid[i], 0); bad += arg[i].bad; }
	return bad;
}

/* Rule 3 — a loop with no runtime call (no allocation, no poll body on this
 * pin: CX_SAFEPOINT is the no-op). The driver's collector thread runs its
 * collections meanwhile; `*done` is set when they are all through. Returns
 * the iteration at which the loop saw *done (the collections completed under
 * a running native loop: the suspend fallback stopped this frame), -1 if the
 * loop ended first. */
long cxn_loop(long iters, volatile int* done) {
	volatile uint64_t acc = 1;
	long seen = -1;
	for (long i = 0; i < iters; i++) {
		acc = acc * 6364136223846793005ULL + 1442695040888963407ULL;
		CX_SAFEPOINT();
		if (seen < 0 && *done) seen = i;
	}
	return seen + (acc == 0);
}
