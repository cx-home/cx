// cx_stack_guard.c — native-stack headroom probe for the CX evaluator (#319).
//
// Non-tail cx eval recursion consumes C stack per level (the evaluator is a
// tree-walker; only tail calls are trampolined — see run_closure_body). Before
// this guard, ~120 levels of non-tail recursion overflowed the default 8 MB
// thread stack and died by SIGSEGV. The evaluator now probes the remaining
// stack at every eval_node entry and raises a catchable coded error
// (cx-err:CXER0272 E_STACK_EXHAUSTED) while there is still ample headroom to
// unwind — see eval_stack_guard.c.v for the V-side wiring and margin.
//
// Mechanism: a per-thread stack watermark. On the first probe in a thread we
// resolve the thread's stack bounds once into TLS; every probe is then one
// TLS load + a pointer subtraction — build-mode agnostic (dev -O0 frames are
// ~8x prod frames, so a depth COUNTER would need a per-build bound; a
// watermark measures the real thing).
//
// Bounds resolution is per-platform:
//   macOS   — pthread_get_stackaddr_np/pthread_get_stacksize_np. For the MAIN
//             thread pthread_get_stacksize_np reports the 8 MB default even
//             when the rlimit was raised at exec (e.g. the #282 arena test
//             runs under `ulimit -s 65520`), so the main thread sizes from
//             getrlimit(RLIMIT_STACK) instead.
//   Linux   — pthread_getattr_np/pthread_attr_getstack (glibc and musl both
//             derive the main thread's extent from the stack rlimit — glibc
//             resolves an `unlimited` rlimit against the neighbouring mapping,
//             so the result is always finite; worker threads report the size
//             pthread_create was given — V's `spawn` sets it explicitly,
//             8 MB default).
//   wasm    — emscripten_stack_get_free()/emscripten_stack_get_base/end are
//             the direct equivalents.
//
// Worker threads ([?worker] bodies spawn V threads) arm lazily on their own
// first probe, so every eval thread is guarded with its own bounds.
//
// If the bounds cannot be resolved (unknown platform, API failure) the guard
// stays DISABLED on that thread (probe reports "plenty") — behaviour is then
// exactly the pre-#319 status quo, never a false CXER0272.

#include <stddef.h>
#include <stdint.h>

#if defined(__EMSCRIPTEN__)
#include <emscripten/stack.h>

/* #353: wasm call frames live on the HOST-JS engine stack (~1 MB under V8),
   NOT the 8 MB linear-memory stack — only aggregates/spills go to linear
   memory. Probing emscripten_stack_get_free() therefore measured the wrong
   stack: deep non-tail recursion died as an uncatchable host RangeError at
   depth ~94-100 (node v22, default stack) long before the linear watermark
   approached the 1 MiB margin, wedging the module (#329 verification).

   Wasm has exactly ONE build mode, so linear-bytes-per-level is a fixed
   constant and linear CONSUMPTION is a faithful DEPTH COUNTER (the #319
   objection to depth proxies — 8x frame variance across native build modes —
   does not apply). The guard presents a synthetic budget through the same
   remaining()/stack_size() interface, so the shared V-side margin math
   (eval_stack_guard.c.v, incl. its small-stack proportional trip at
   remaining < total/4) is unchanged.

   CX_WASM_HOST_BUDGET is CALIBRATED, not derived: with the V-side trip at
   used > 3/4 * budget, the budget is sized so the guard raises catchable
   CXER0272 at roughly HALF the measured host RangeError depth. Calibration
   method + numbers: scripts/wasm/check_stack_guard.mjs and issue #353. */
/* Calibrated 2026-07-11 (emcc via scripts/wasm/build_libcx_wasm.sh, node
   v22): linear consumption ≈ 21 KB/level on the deep non-tail shape, host
   RangeError at depth ~94-100 → 1.25 MiB budget trips the guard (V-side
   proportional rule: used > 3/4 x budget) at depth ~46 — half the host
   window, with the deep/fallback/tail lanes verified by
   scripts/wasm/check_stack_guard.mjs. */
#ifndef CX_WASM_HOST_BUDGET
#define CX_WASM_HOST_BUDGET ((size_t)(1280 * 1024))
#endif

size_t cx_stack_guard_used(void) {
	size_t total = (size_t)(emscripten_stack_get_base() - emscripten_stack_get_end());
	size_t freeb = (size_t)emscripten_stack_get_free();
	return total > freeb ? total - freeb : 0;
}

size_t cx_stack_guard_remaining(void) {
	size_t used = cx_stack_guard_used();
	if (used >= (size_t)CX_WASM_HOST_BUDGET) {
		return 0;
	}
	return (size_t)CX_WASM_HOST_BUDGET - used;
}

size_t cx_stack_guard_stack_size(void) {
	return (size_t)CX_WASM_HOST_BUDGET;
}

#else /* native: macOS + Linux (pthread) */

#include <pthread.h>
#if defined(__APPLE__)
#include <sys/resource.h>
#endif
#if defined(__linux__) && !defined(__USE_GNU)
/* pthread_getattr_np is _GNU_SOURCE-gated in glibc's pthread.h; declare it
   directly so this file does not force _GNU_SOURCE on the whole translation
   unit (V concatenates all C into one TU). musl exports it too. */
extern int pthread_getattr_np(pthread_t thread, pthread_attr_t *attr);
#endif

/* Lowest legal stack address for this thread; 0 = not yet armed,
   1 = resolution failed, guard disabled on this thread. */
static __thread uintptr_t cx_stack_guard_floor = 0;
/* Total stack size of this thread (bytes); 0 until armed / when disabled. */
static __thread size_t cx_stack_guard_size = 0;

static void cx_stack_guard_arm(void) {
#if defined(__APPLE__)
	pthread_t self = pthread_self();
	uintptr_t top = (uintptr_t)pthread_get_stackaddr_np(self);
	size_t size = pthread_get_stacksize_np(self);
	if (pthread_main_np()) {
		/* Main thread: the larger of the exec-time rlimit (see header note)
		   and what pthread reports — a `cx build` executable asks for its
		   evaluation stack in LC_MAIN's stacksize (cx-core-code#268), which
		   pthread_get_stacksize_np reports and the 8 MB rlimit does not.
		   pthread reports more than its 8 MB default only for that request;
		   otherwise the rlimit stands, raised or lowered. */
		size_t asked = size > (size_t)8 * 1024 * 1024 ? size : 0;
		struct rlimit rl;
		if (getrlimit(RLIMIT_STACK, &rl) == 0 && rl.rlim_cur != RLIM_INFINITY
			&& rl.rlim_cur > 0) {
			size = (size_t)rl.rlim_cur;
		}
		if (asked > size) {
			size = asked;
		}
	}
	if (top == 0 || size == 0) {
		cx_stack_guard_floor = 1; /* disabled */
		return;
	}
	cx_stack_guard_floor = top - (uintptr_t)size;
	cx_stack_guard_size = size;
#elif defined(__linux__)
	pthread_attr_t attr;
	void *stack_lo = 0;
	size_t size = 0;
	if (pthread_getattr_np(pthread_self(), &attr) != 0) {
		cx_stack_guard_floor = 1; /* disabled */
		return;
	}
	int rc = pthread_attr_getstack(&attr, &stack_lo, &size);
	pthread_attr_destroy(&attr);
	if (rc != 0 || stack_lo == 0 || size == 0) {
		cx_stack_guard_floor = 1; /* disabled */
		return;
	}
	cx_stack_guard_floor = (uintptr_t)stack_lo;
	cx_stack_guard_size = size;
#else
	cx_stack_guard_floor = 1; /* unknown platform: guard disabled */
#endif
}

/* Bytes of stack left below the caller's frame, or SIZE_MAX when the guard is
   disabled on this thread. One TLS load + subtraction on the armed path. */
size_t cx_stack_guard_remaining(void) {
	char probe;
	if (cx_stack_guard_floor == 0) {
		cx_stack_guard_arm();
	}
	if (cx_stack_guard_floor == 1) {
		return SIZE_MAX; /* disabled */
	}
	uintptr_t sp = (uintptr_t)&probe;
	if (sp <= cx_stack_guard_floor) {
		return 0; /* already past the floor (should be unreachable) */
	}
	return (size_t)(sp - cx_stack_guard_floor);
}

/* Total stack size of the current thread, 0 when unknown/disabled. */
size_t cx_stack_guard_stack_size(void) {
	if (cx_stack_guard_floor == 0) {
		cx_stack_guard_arm();
	}
	return cx_stack_guard_size;
}

#endif /* native */

/* cx_call_depth — the evaluating thread's count of cx calls in progress
   (cx-private#1839): run_closure_body and run_compiled enter and leave it, a
   trampolined tail call is no new level. CXER0272 names it, so a refusal
   says how deep the recursion went. */
#if defined(__EMSCRIPTEN__)
static long cx_call_depth_v = 0;
#else
static __thread long cx_call_depth_v = 0;
#endif
static inline void cx_call_depth_enter(void) { cx_call_depth_v++; }

/* cx_crun_guard — how many compiled runs whose bail re-runs on the walker
   are open on this thread (cx-core-code#176). While it is above zero no
   effect may run: an impure call the walker meets inside such a run refuses
   before it acts, the abort counter moves, and the outermost run bails —
   so the walker's re-run is the one that acts. A [par] worker started
   inside such a run adopts the spawner's guard (CapCarry). */
#if defined(__EMSCRIPTEN__)
static long cx_crun_guard_v = 0;
#else
static __thread long cx_crun_guard_v = 0;
#endif
static inline void cx_crun_enter(void) { cx_crun_guard_v++; }
static inline void cx_crun_leave(void) { cx_crun_guard_v--; }
static inline long cx_crun_guard(void) { return cx_crun_guard_v; }
static inline void cx_crun_set_guard(long g) { cx_crun_guard_v = g; }
/* cx_eff_open — how many effectful runs (DESIGN-413: a compiled run that acts
   through logged effect points and may still bail) are open on this thread
   with no logged call of theirs in progress
   (https://github.com/cx-home/cx-core-code/issues/433 Rule G). While it is
   above zero the guard is lifted only by such a run's logged effect points,
   which set it to zero for their one call and restore it: any other lift
   (a comprehension handed to the interpreter, a native unit's host call or
   source read) keeps the guard, so the effect under it is refused and noted
   and the walker's re-run makes it once. A [par] worker adopts the spawner's
   count with its guard (CapCarry). */
#if defined(__EMSCRIPTEN__)
static long cx_eff_open_v = 0;
#else
static __thread long cx_eff_open_v = 0;
#endif
static inline void cx_eff_open_enter(void) { cx_eff_open_v++; }
static inline void cx_eff_open_leave(void) { cx_eff_open_v--; }
static inline long cx_eff_open(void) { return cx_eff_open_v; }
static inline void cx_eff_open_set(long n) { cx_eff_open_v = n; }
/* cx_native_ext — how many native host calls (native_host_call: a native unit
   calling back into the evaluator) are open on this thread
   (https://github.com/cx-home/cx-core-code/issues/342). While it is above zero
   the compact tier's def-entry kernel stays out: a kernel run inside a native
   extent is not shown safe. */
#if defined(__EMSCRIPTEN__)
static long cx_native_ext_v = 0;
#else
static __thread long cx_native_ext_v = 0;
#endif
static inline void cx_native_ext_enter(void) { cx_native_ext_v++; }
static inline void cx_native_ext_leave(void) { cx_native_ext_v--; }
static inline long cx_native_ext(void) { return cx_native_ext_v; }
/* cx_crun_plant — a test's hook at the OUTERMOST compiled run's entry
   (cx-core-code#286; crun_outer_enter in eval_stack_guard.c.v). A compiled
   run's frames (CRun.exec_node's, ~2.5 KB at -O0) open on the dead stack below
   its entry, and a slot a frame never writes in that call keeps whatever an
   earlier call left there: a start-up, parse or compile leftover written after
   the program-level scrub, which then named a dropped 12 MB answer at every
   collection inside the run (box-p-vr286r: fp_off 440-457 of the outer
   exec_node frame, 2 of 108 loaded runs). With a word set
   (cx_crun_plant_set), each outermost entry fills the 15 KB of dead stack under
   it with that word before the entry's own work (cx_crun_plant_now), and
   counts, after it (cx_crun_plant_check), the copies still there for the run's
   frames to open on — by construction, not by the luck of which slot a frame
   leaves unwritten. 0 = off: one load and a compare an outermost entry. */
enum { cx_crun_plant_words = 1920 };
static unsigned long long cx_crun_plant_x = 0;
static unsigned long long cx_crun_plant_n = 0;
static unsigned long long cx_crun_plant_seen_n = 0;
static inline void cx_crun_plant_set(unsigned long long w) { cx_crun_plant_x = w; }
static inline unsigned long long cx_crun_plant_count(void) { return cx_crun_plant_n; }
static inline unsigned long long cx_crun_plant_seen(void) { return cx_crun_plant_seen_n; }
static inline int cx_crun_planting(void) { return cx_crun_plant_x != 0; }
__attribute__((noinline)) static void cx_crun_plant_now(void) {
	volatile unsigned long long buf[cx_crun_plant_words];
	unsigned long long w = cx_crun_plant_x;
	for (int i = 0; i < cx_crun_plant_words; i++) buf[i] = w;
	__asm__ volatile("" : : "r"(buf) : "memory");
	cx_crun_plant_n++;
}
/* the copies of the planted word in the dead stack under this frame (the
   plant's 15 KB, called from the same frame as cx_crun_plant_now) */
__attribute__((noinline)) static void cx_crun_plant_check(void) {
	unsigned long long w = cx_crun_plant_x;
	uintptr_t hi = ((uintptr_t)__builtin_frame_address(0) - 256) & ~(uintptr_t)7;
	volatile unsigned long long *p = (volatile unsigned long long *)(hi - (uintptr_t)cx_crun_plant_words * 8);
	unsigned long long seen = 0;
	for (int i = 0; i < cx_crun_plant_words - 32; i++) seen += p[i] == w;
	cx_crun_plant_seen_n += seen;
}
/* cx_fold_plant — a test's hook at a streamed fold's scrub point
   (cx-core-code#431; fold_scrub_stream in eval_stack_guard.c.v). A streamed
   fold makes two calls a row from one frame, the pull and the step, and each
   lays its frames over what the other left: a word the pull leaves in that
   band, in a slot the step's frames never write, stays named for the whole
   fold (the profile-guided pin kept a dead 96 KB array backing that way,
   +2.1 MB peak on csv bulk 200k). With a word set (cx_fold_plant_set), each
   row's scrub point fills the 15 KB of dead stack under it with that word
   before its own work (cx_fold_plant_now) and, after it, counts the copies
   still there (cx_fold_plant_check) — only at a row where a collection ran
   since the row before, the row whose scrub the collection brings due: the
   word survives one collection at most. 0 = off: one load and a compare a row. */
static unsigned long long cx_fold_plant_x = 0;
static unsigned long long cx_fold_plant_n = 0;
static unsigned long long cx_fold_plant_rows_n = 0;
static unsigned long long cx_fold_plant_seen_n = 0;
static unsigned long long cx_fold_plant_cyc = ~0ULL;
static inline void cx_fold_plant_set(unsigned long long w) { cx_fold_plant_x = w; cx_fold_plant_cyc = ~0ULL; }
static inline unsigned long long cx_fold_plant_count(void) { return cx_fold_plant_n; }
static inline unsigned long long cx_fold_plant_rows(void) { return cx_fold_plant_rows_n; }
static inline unsigned long long cx_fold_plant_seen(void) { return cx_fold_plant_seen_n; }
static inline int cx_fold_planting(void) { return cx_fold_plant_x != 0; }
__attribute__((noinline)) static void cx_fold_plant_now(void) {
	volatile unsigned long long buf[cx_crun_plant_words];
	unsigned long long w = cx_fold_plant_x;
	for (int i = 0; i < cx_crun_plant_words; i++) buf[i] = w;
	__asm__ volatile("" : : "r"(buf) : "memory");
	cx_fold_plant_n++;
}
/* called from the same frame as cx_fold_plant_now; `cyc` = gc_cycles() */
__attribute__((noinline)) static void cx_fold_plant_check(unsigned long long cyc) {
	unsigned long long w = cx_fold_plant_x;
	uintptr_t hi = ((uintptr_t)__builtin_frame_address(0) - 256) & ~(uintptr_t)7;
	volatile unsigned long long *p = (volatile unsigned long long *)(hi - (uintptr_t)cx_crun_plant_words * 8);
	if (cx_fold_plant_cyc != ~0ULL && cyc != cx_fold_plant_cyc) {
		unsigned long long seen = 0;
		for (int i = 0; i < cx_crun_plant_words - 32; i++) seen += p[i] == w;
		cx_fold_plant_seen_n += seen;
		cx_fold_plant_rows_n++;
	}
	cx_fold_plant_cyc = cyc;
}
/* cx_fold_stream_scrub_on — the streamed folds' collection clause switch
   (fold_scrub_stream, cx-core-code#431): CX_FOLD_STREAM_SCRUB=0 turns it off,
   for the control arm of the profile-guided read. Read from the environment
   at the first fold and kept (-1 = unread): a getenv a fold scanned environ
   once per inner [?reduce]. cx_fold_stream_scrub_reset is a test's hook after
   it sets or unsets the variable. */
#include <stdlib.h>
static int cx_fold_stream_scrub_v = -1;
static inline int cx_fold_stream_scrub_on(void) {
	int v = cx_fold_stream_scrub_v;
	if (v < 0) {
		const char *s = getenv("CX_FOLD_STREAM_SCRUB");
		v = !(s != NULL && s[0] == '0');
		cx_fold_stream_scrub_v = v;
	}
	return v;
}
static inline void cx_fold_stream_scrub_reset(void) { cx_fold_stream_scrub_v = -1; }
/* cx_crun_outer / cx_crun_scrubs — the outermost compiled-run entries and the
   dead-stack scrubs those entries made (crun_outer_enter, cx-core-code#286),
   counted process-wide while a test turns counting on (cx_crun_count_set): a
   test reads how many scrubs a walker loop of compiled steps pays on any
   thread (cx-core-code#296). Off: one load and a compare an outermost entry. */
static int cx_crun_count_on = 0;
static unsigned long long cx_crun_outer_n = 0;
static unsigned long long cx_crun_scrubs_n = 0;
static inline void cx_crun_count_set(int on) { cx_crun_count_on = on; }
static inline void cx_crun_outer_note(void) { if (cx_crun_count_on) __atomic_add_fetch(&cx_crun_outer_n, 1, __ATOMIC_RELAXED); }
static inline unsigned long long cx_crun_outer(void) { return __atomic_load_n(&cx_crun_outer_n, __ATOMIC_RELAXED); }
static inline void cx_crun_scrub_note(void) { if (cx_crun_count_on) __atomic_add_fetch(&cx_crun_scrubs_n, 1, __ATOMIC_RELAXED); }
static inline unsigned long long cx_crun_scrubs(void) { return __atomic_load_n(&cx_crun_scrubs_n, __ATOMIC_RELAXED); }
/* cx_crun_scrub_due — the bytes of dead stack this outermost compiled run's
   entry zeroes under it, 0 when no scrub is due (crun_outer_enter,
   cx-core-code#286 / #296 / #385). The thread keeps the stack RANGE its entry
   scrubs zeroed since its marks (this thread's allocation count and the
   collector's cycle count at the scrub that set them). An entry whose `n`
   bytes below lie inside the range is not due while the thread allocated less
   than `min_alloc` since the marks and no collection ran since them with
   allocation since — scrub_point's standard, the evaluator's own at a def's
   call (#296): every slot under such an entry was written since the marks or
   zeroed by a scrub since them, so a stale one names at most what this thread
   did over its last `min_alloc`, or one collection. Anywhere else the entry
   is due — the dead stack under it may hold what start-up, parse, compile or
   a deeper call left before the marks (#286's leftover). An entry above the
   range zeroes down to the range's top (at least `n`), which joins it; under
   the range's floor it zeroes `n` more than its own, so the next entries a
   little deeper are inside; the scrub that renews the marks reaches down to
   the range's floor when that is within `reach` bytes (only the touched pages
   are zeroed, cx_stack_scrub_kept), so one scrub covers the spread of depths
   the walker enters from. A walker loop whose step is a
   compiled closure re-enters at one position (one 16 KB scrub a step was a
   third of sql-roundtrips' CPU at k=1, #296); the connector walk's walker
   enters compiled defs from hundreds of depths (270 entry frames in 615
   entries over two pages), and a scrub at every change of position was 89
   scrubs and 20 mincore calls a page of the walk-only row, 10.2 % of the
   optimized build's CPU (#385). At the marks' renewal the range restarts at
   the due scrub's own bytes. `alloc` is this thread's allocation count,
   `cycles` the collector's. The frame address of this call stands for the
   entry's position (its caller's frame is fixed per call site). Per thread. */
#if defined(__EMSCRIPTEN__)
static uintptr_t cx_crun_lo_v = 0;
static uintptr_t cx_crun_hi_v = 0;
static unsigned long long cx_crun_alloc_v = 0;
static unsigned long long cx_crun_cycle_v = 0;
#else
static __thread uintptr_t cx_crun_lo_v = 0;
static __thread uintptr_t cx_crun_hi_v = 0;
static __thread unsigned long long cx_crun_alloc_v = 0;
static __thread unsigned long long cx_crun_cycle_v = 0;
#endif
__attribute__((noinline)) static size_t cx_crun_scrub_due(unsigned long long alloc, unsigned long long cycles, unsigned long long min_alloc, size_t n, size_t reach) {
	uintptr_t top = (uintptr_t)__builtin_frame_address(0);
	uintptr_t lo = cx_crun_lo_v, hi = cx_crun_hi_v;
	int fresh = hi != 0 && alloc - cx_crun_alloc_v < min_alloc
		&& (alloc == cx_crun_alloc_v || cycles == cx_crun_cycle_v);
	if (top <= n) {
		return 0;
	}
	if (fresh && top <= hi && top - n >= lo) {
		return 0;
	}
	size_t m = n;
	if (fresh && top > hi) {
		/* above the range: down to its top is enough to join it */
		if (top - hi > n && top - hi <= reach) {
			m = (size_t)(top - hi);
		}
	} else if (hi != 0 && !fresh && lo < top - n) {
		/* the marks' renewal: down to the range's floor, so the depths the
		   walker entered from are zeroed in this one scrub */
		if (top - lo <= reach) {
			m = (size_t)(top - lo);
		}
	} else if (hi != 0 && 2 * n <= reach) {
		/* below the range's floor: a further `n` past the entry's own, so the
		   next entries a little deeper are inside */
		m = 2 * n;
	}
	if (fresh && top >= lo && top - m <= hi) {
		if (top - m < lo) cx_crun_lo_v = top - m;
		if (top > hi) cx_crun_hi_v = top;
	} else {
		cx_crun_lo_v = top - m;
		cx_crun_hi_v = top;
		if (!fresh) {
			cx_crun_alloc_v = alloc;
			cx_crun_cycle_v = cycles;
		}
	}
	return m;
}
/* cx_let_base — this thread's allocation count at the start of each open
   compiled [?let] binding that may call a def (let_base_push / let_scrub in
   eval_stack_guard.c.v; https://github.com/cx-home/cx-examples/issues/249):
   the binding's own baseline, kept here and not in a local of exec_node (a
   frame of every level of a compiled recursion; the wasm stack budget), so a
   scrub a deeper binding made does not hide what THIS binding allocated — one
   shared mark was moved every megabyte by the lets of the recursion that
   built the tree, and the outer [?let] never read a megabyte since it. The
   first cx_let_base_max open bindings of a thread have a baseline; a deeper
   one answers ~0 (no scrub: the shallow ones cover the stack under them). */
enum { cx_let_base_max = 32 };
#if defined(__EMSCRIPTEN__)
static unsigned long long cx_let_base_v[cx_let_base_max];
static int cx_let_base_n = 0;
#else
static __thread unsigned long long cx_let_base_v[cx_let_base_max];
static __thread int cx_let_base_n = 0;
#endif
static inline void cx_let_base_push(unsigned long long a) {
	int n = cx_let_base_n++;
	if (n >= 0 && n < cx_let_base_max) cx_let_base_v[n] = a;
}
static inline unsigned long long cx_let_base_pop(void) {
	int n = --cx_let_base_n;
	if (n < 0) { cx_let_base_n = 0; return ~0ULL; }
	return n < cx_let_base_max ? cx_let_base_v[n] : ~0ULL;
}
/* cx_eff_allow_v / cx_eff_replay_v (compiled_effects.v): the permission
   invoke_closure_l gives the next compiled run to make its effect calls, and
   the effect log a bailed run hands the walker's re-run. Per thread. */
#if defined(__EMSCRIPTEN__)
static int cx_eff_allow_v = 0;
static void *cx_eff_replay_v = 0;
static int cx_eq_bits_v = 0;
#else
static __thread int cx_eff_allow_v = 0;
static __thread void *cx_eff_replay_v = 0;
/* cx_eq_bits: nodes_equal reads two floats by their bits (a NaN equals the
   same NaN) while the effect replay compares a call's arguments */
static __thread int cx_eq_bits_v = 0;
#endif
static inline void cx_eq_bits_set(int v) { cx_eq_bits_v = v; }
static inline int cx_eq_bits_get(void) { return cx_eq_bits_v; }
static inline void cx_eff_allow_set(int v) { cx_eff_allow_v = v; }
/* cx_eff_hole — how many walker holes of an effectful compiled run (an impure
   def's tree) are open on this thread with no def entry inside them
   (https://github.com/cx-home/cx-core-code/issues/418): while it is above zero
   an effect-point directive the walker meets refuses before it acts, and
   cx_eff_hole_abort counts the refusals so the hole bails whatever its own
   code made of the raise. Per thread. A [par] worker started inside an
   open hole adopts the spawner's count (CapCarry.hole) and a sink, the
   counter of its one fan-out (cx_eff_hole_sink): a refusal on the worker's
   thread moves the sink too, and the spawner notes one refusal of its own
   after the join when the sink moved
   (https://github.com/cx-home/cx-core-code/issues/440). */
#if defined(__EMSCRIPTEN__)
static long cx_eff_hole_v = 0;
static long cx_eff_hole_abort_v = 0;
static long long *cx_eff_hole_sink_v = 0;
#else
static __thread long cx_eff_hole_v = 0;
static __thread long cx_eff_hole_abort_v = 0;
static __thread long long *cx_eff_hole_sink_v = 0;
#endif
static inline long cx_eff_hole(void) { return cx_eff_hole_v; }
static inline void cx_eff_hole_set(long v) { cx_eff_hole_v = v; }
static inline long cx_eff_hole_aborts(void) { return cx_eff_hole_abort_v; }
static inline void cx_eff_hole_abort_note(void) {
	cx_eff_hole_abort_v++;
	if (cx_eff_hole_sink_v) __atomic_add_fetch(cx_eff_hole_sink_v, 1, __ATOMIC_RELAXED);
}
static inline void cx_eff_hole_sink_set(void *p) { cx_eff_hole_sink_v = (long long *)p; }
static inline long long cx_eff_hole_sink_read(void *p) { return __atomic_load_n((long long *)p, __ATOMIC_RELAXED); }
/* cx_native_acted — whether the native run of an impure def that just answered
   on this thread had an effect site act (https://github.com/cx-home/cx-core-code/issues/420
   S2): run_compiled keeps such a run's answer though a nested compiled run's
   refusal moved cx_crun_aborts — the walker must not run the def again. Set
   after every native run (native_try_x), read by run_compiled. Per thread. */
#if defined(__EMSCRIPTEN__)
static int cx_native_acted_v = 0;
#else
static __thread int cx_native_acted_v = 0;
#endif
static inline void cx_native_acted_set(int v) { cx_native_acted_v = v; }
static inline int cx_native_acted(void) { return cx_native_acted_v; }
/* cx_native_g0 — the compiled-run guard that was open on this thread before
   the native run now running entered its own level: an enclosing compiled
   run's, or one a [par] worker adopted from its spawner (CapCarry.crun). While
   it is above zero a host site of that run lifts no guard (Rule L,
   https://github.com/cx-home/cx-core-code/issues/467): the guard is not the
   run's own, and an effect made under the lift would act inside a run that may
   still bail and be run again. Set by each caller of native_try around its
   call and put back after it. Per thread. */
#if defined(__EMSCRIPTEN__)
static long cx_native_g0_v = 0;
#else
static __thread long cx_native_g0_v = 0;
#endif
static inline void cx_native_g0_set(long v) { cx_native_g0_v = v; }
static inline long cx_native_g0(void) { return cx_native_g0_v; }
static inline int cx_eff_allow_take(void) { int v = cx_eff_allow_v; cx_eff_allow_v = 0; return v; }
static inline void cx_eff_replay_set(void *p) { cx_eff_replay_v = p; }
static inline void *cx_eff_replay_get(void) { return cx_eff_replay_v; }
/* cx_eff_hop (https://github.com/cx-home/cx-core-code/issues/424): the hop
   slot invoke_closure_lx hands the effectful run it starts (an EffHop on its
   own frame, which the collector scans); run_compiled_y takes it at its start,
   so a run nested in that one never sees it. Per thread. */
#if defined(__EMSCRIPTEN__)
static void *cx_eff_hop_v = 0;
#else
static __thread void *cx_eff_hop_v = 0;
#endif
static inline void cx_eff_hop_set(void *p) { cx_eff_hop_v = p; }
static inline void *cx_eff_hop_take(void) { void *p = cx_eff_hop_v; cx_eff_hop_v = 0; return p; }
/* cx_cy_* (compiled_effects.v compiled_yield_of, cx-private#1923): the impure
   yield this thread looked up last — its key, its scope, its compiled body and
   the shared cache's generation when it was read — so a [par] worker finds the
   yield it runs on every item without taking the cache's lock. Per thread; the
   collector does not scan it: the body stays reachable from g_compiled_yields
   while the generation is unchanged, and every insert and reset moves it. */
#if defined(__EMSCRIPTEN__)
static void *cx_cy_key_v = 0;
static void *cx_cy_ds_v = 0;
static void *cx_cy_cd_v = 0;
static unsigned long long cx_cy_seen_v = 0;
#else
static __thread void *cx_cy_key_v = 0;
static __thread void *cx_cy_ds_v = 0;
static __thread void *cx_cy_cd_v = 0;
static __thread unsigned long long cx_cy_seen_v = 0;
#endif
static unsigned long long cx_cy_gen_v = 1;
static inline unsigned long long cx_cy_gen_now(void) { return __atomic_load_n(&cx_cy_gen_v, __ATOMIC_ACQUIRE); }
static inline void cx_cy_gen_bump(void) { __atomic_add_fetch(&cx_cy_gen_v, 1, __ATOMIC_ACQ_REL); }
static inline int cx_cy_hit(void *key, void *ds, unsigned long long gen) { return cx_cy_seen_v == gen && cx_cy_key_v == key && cx_cy_ds_v == ds; }
static inline void *cx_cy_cd(void) { return cx_cy_cd_v; }
static inline void cx_cy_put(void *key, void *ds, void *cd, unsigned long long gen) { cx_cy_key_v = key; cx_cy_ds_v = ds; cx_cy_cd_v = cd; cx_cy_seen_v = gen; }
static unsigned long long cx_crun_aborts_v = 0;
static inline void cx_crun_abort_note(void) { __atomic_add_fetch(&cx_crun_aborts_v, 1, __ATOMIC_RELAXED); }
static inline unsigned long long cx_crun_aborts(void) { return __atomic_load_n(&cx_crun_aborts_v, __ATOMIC_RELAXED); }
static inline void cx_call_depth_leave(void) { cx_call_depth_v--; }
static inline long cx_call_depth(void) { return cx_call_depth_v; }

/* cx_stack_scrub — zero the dead stack below the caller's frame, `n` bytes of
   it at most (cx-private#1869). The collector scans a thread's stack
   conservatively, and a loop that calls the same step again re-enters the same
   frames at the same addresses: a slot the previous step wrote (a result
   temporary, a spilled register) still names the previous step's answer until
   the new step writes it, so a fold whose step builds a large value kept TWO of
   them reachable while the next was built. A scrub before the next step leaves
   nothing there. Callers bound `n` by the stack left (cx_stack_guard_remaining).
   The empty asm with a memory clobber keeps the memset from being dropped as a
   dead store.

   Only the stack this thread has TOUCHED is zeroed (cx-core-code#145). A page
   of a thread's stack the thread never reached is zero already and holds no
   slot; writing zeros to it makes it resident. A thread that evaluates 20 KB
   deep paid 256 KB of resident stack for its first scrub — fannkuch-redux's
   evaluating thread and its four [par] workers 1.2 MB of an 11 MB process.
   mincore names the touched pages of the `n` bytes (macOS, Linux); the scrub
   zeroes from the lowest touched page up. A mincore costs about four memsets
   of 256 KB (4 us, M-series), and a thread's deepest page moves rarely, so the
   frequent scrub (cx_stack_scrub_kept) keeps the answer per thread
   (cx_scrub_low_v) and asks again every cx_scrub_ask_every scrubs, when the
   caller's frame is deeper than the last answer, and when the last answer
   reached its window's floor and this window starts lower. A slot in a page
   first reached since the last answer therefore waits for the next one, at
   most cx_scrub_ask_every kept scrubs whose window reaches below the answer
   (cx-core-code#385 P2: the tick counts only those, and an answer never moves
   up — an ask keeps the lower page and window floor); cx_stack_scrub asks every
   time. The
   first cx_scrub_slack bytes from the lowest touched page's floor are zeroed
   in line, so memset's own frame lies in a page already resident and not in
   the untouched page below. Where mincore is not there, or fails, the scrub
   zeroes all `n` bytes as it did. */
#if !defined(__EMSCRIPTEN__)
#include <string.h>
#if defined(__APPLE__) || defined(__linux__)
#include <sys/mman.h>
#include <unistd.h>
#define CX_SCRUB_MINCORE 1
#if defined(__linux__) && !defined(__USE_MISC)
/* mincore is _DEFAULT_SOURCE-gated in glibc's sys/mman.h (see pthread_getattr_np above). */
extern int mincore(void *addr, size_t length, unsigned char *vec);
#endif
#if defined(__APPLE__)
#define CX_SCRUB_TOUCHED(v) (((unsigned char)(v) & 0x7f) != 0) /* all but MINCORE_ANONYMOUS: in core, paged out, copied */
#else
#define CX_SCRUB_TOUCHED(v) (((unsigned char)(v) & 1) != 0)
#endif
#endif
enum { cx_scrub_ask_every = 16, cx_scrub_slack = 4096, cx_scrub_vec_max = 264 };
/* This thread's last mincore answer: the floor of the window it asked about
   (cx_scrub_win_v) and the lowest touched page in it (cx_scrub_low_v; 0 = not
   asked yet); the scrubs since (cx_scrub_tick_v); the bytes this thread's last
   scrub zeroed (cx_scrub_last_v, read by tests). */
static _Thread_local uintptr_t cx_scrub_low_v;
static _Thread_local uintptr_t cx_scrub_win_v;
static _Thread_local unsigned cx_scrub_tick_v;
static _Thread_local size_t cx_scrub_last_v;
static size_t cx_scrub_page_v;
size_t cx_stack_scrub_last(void) { return cx_scrub_last_v; }
/* The scrubs this process has run (cx-core-code#142: a test counts the top-level
   loop's scrubs over a defs-only load). */
static size_t cx_scrub_calls_v;
/* The scrubs invoke_closure_l ran at a closure call's entry, from the caller's
   side, on this thread (cx-core-code#469; a test's reading). CX_CALLER_SCRUB=0
   switches that scrub off: read once, at the first call. */
static _Thread_local size_t cx_scrub_call_v;
static inline size_t cx_scrub_call_n(void) { return cx_scrub_call_v; }
static inline void cx_scrub_call_note(void) { cx_scrub_call_v++; }
/* This thread's allocation count (gc_thread_allocated) at its last scrub at a
   call's entry (call_scrub_point): its own mark, which the deeper scrubs do not
   reset. */
static _Thread_local unsigned long long cx_call_scrub_mark_v;
static inline unsigned long long cx_call_scrub_mark(void) { return cx_call_scrub_mark_v; }
static inline void cx_call_scrub_mark_set(unsigned long long v) { cx_call_scrub_mark_v = v; }
/* Set by every dead-stack scrub this thread runs, cleared by the scrub at a call's
   entry once it has run: a scrub deeper in the last call (a loop's step) says that
   call reached deep and allocated since, so the next call's entry scrubs. */
static _Thread_local int cx_scrub_deep_v;
static inline int cx_scrub_deep(void) { return cx_scrub_deep_v; }
static inline void cx_scrub_deep_clear(void) { cx_scrub_deep_v = 0; }
static int cx_caller_scrub_v = -1;
static inline int cx_caller_scrub_on(void) {
	int v = cx_caller_scrub_v;
	if (v < 0) {
		const char *e = getenv("CX_CALLER_SCRUB");
		v = (e != 0 && e[0] == '0') ? 0 : 1;
		cx_caller_scrub_v = v;
	}
	return v;
}
size_t cx_stack_scrub_calls(void) { return __atomic_load_n(&cx_scrub_calls_v, __ATOMIC_RELAXED); }
/* The mincore asks this process's scrubs have made (cx-core-code#385 P2: a test
   counts the asks of kept scrubs). */
static size_t cx_scrub_asks_v;
size_t cx_scrub_asks(void) { return __atomic_load_n(&cx_scrub_asks_v, __ATOMIC_RELAXED); }

#if defined(CX_SCRUB_MINCORE)
/* cx_stack_touched_low — the lowest touched page of [here - n, here), asked of
   mincore; 0 when it cannot say. Sets *win to the window's floor. */
__attribute__((noinline)) static uintptr_t cx_stack_touched_low(uintptr_t here, size_t n, uintptr_t *win) {
	char vec[cx_scrub_vec_max];
	size_t pg = cx_scrub_page_v;
	if (pg == 0) {
		long v = sysconf(_SC_PAGESIZE);
		pg = v > 0 ? (size_t)v : 4096;
		cx_scrub_page_v = pg;
	}
	uintptr_t lo = (here - n) & ~(uintptr_t)(pg - 1);
	size_t np = (here - lo + pg - 1) / pg;
	if (np == 0 || np > (size_t)cx_scrub_vec_max) {
		return 0;
	}
	if (mincore((void *)lo, np * pg, (void *)vec) != 0) {
		return 0;
	}
	*win = lo;
	for (size_t i = 0; i < np; i++) {
		if (CX_SCRUB_TOUCHED(vec[i])) {
			return lo + i * pg;
		}
	}
	return lo + (np - 1) * pg;
}
#endif

/* cx_stack_touched_below — the bytes of touched pages in the `n` below the
   caller's frame, or SIZE_MAX where mincore cannot say (a test's reading). */
__attribute__((noinline)) size_t cx_stack_touched_below(size_t n) {
#if defined(CX_SCRUB_MINCORE)
	char vec[cx_scrub_vec_max];
	char probe;
	size_t pg = cx_scrub_page_v;
	if (pg == 0) {
		long v = sysconf(_SC_PAGESIZE);
		pg = v > 0 ? (size_t)v : 4096;
		cx_scrub_page_v = pg;
	}
	uintptr_t here = (uintptr_t)&probe & ~(uintptr_t)(pg - 1); /* this frame's own page is not counted */
	uintptr_t lo = (here - n) & ~(uintptr_t)(pg - 1);
	size_t np = (here - lo) / pg;
	if (np == 0 || np > (size_t)cx_scrub_vec_max || mincore((void *)lo, np * pg, (void *)vec) != 0) {
		return SIZE_MAX;
	}
	size_t touched = 0;
	for (size_t i = 0; i < np; i++) {
		if (CX_SCRUB_TOUCHED(vec[i])) {
			touched += pg;
		}
	}
	return touched;
#else
	(void)n;
	return SIZE_MAX;
#endif
}

#if defined(__clang__) || defined(__GNUC__)
#define CX_SCRUB_NOSAN __attribute__((no_sanitize("address")))
#else
#define CX_SCRUB_NOSAN
#endif
/* CX_SCRUB_ALLOCA — the scrub's buffer, uninitialized where the compiler can say so. A -prod
   build is compiled with -ftrivial-auto-var-init=zero (V's vgc builder, cx-private#1910), which
   zero-fills every alloca: the buffer was zeroed twice, once by the compiler and once by the
   scrub's memset below — half the kept scrub (cx-core-code#385 P3e). The memset is the scrub,
   so it stays; only the compiler's fill goes. */
#if defined(__has_builtin)
#if __has_builtin(__builtin_alloca_uninitialized)
#define CX_SCRUB_ALLOCA(m) __builtin_alloca_uninitialized(m)
#endif
#endif
#if !defined(CX_SCRUB_ALLOCA)
#define CX_SCRUB_ALLOCA(m) __builtin_alloca(m)
#endif
CX_SCRUB_NOSAN static inline __attribute__((always_inline)) void cx_stack_scrub_do(size_t n, int ask) {
	/* `top` is this frame's floor: every byte below it is dead stack. */
	__atomic_fetch_add(&cx_scrub_calls_v, 1, __ATOMIC_RELAXED);
	cx_scrub_deep_v = 1;
	uintptr_t top = (uintptr_t)__builtin_alloca(16);
	size_t m = n;
	size_t did = 0;
#if defined(CX_SCRUB_MINCORE)
	if (n > 2 * (size_t)cx_scrub_slack && top > n) {
		uintptr_t low = cx_scrub_low_v;
		uintptr_t want = top - n;
		/* The tick counts only a scrub whose window reaches below the cached
		   lowest touched page: only that one can use a new answer (#385 P2). */
		if (ask || low == 0 || (want < low && (++cx_scrub_tick_v % cx_scrub_ask_every) == 0)
			|| top < low + (uintptr_t)cx_scrub_slack
			|| (low <= cx_scrub_win_v && want < cx_scrub_win_v)) {
			uintptr_t win = 0;
			__atomic_fetch_add(&cx_scrub_asks_v, 1, __ATOMIC_RELAXED);
			uintptr_t got = cx_stack_touched_low(top, n, &win);
			/* A cached answer never moves up: a touched stack page stays touched,
			   so an ask keeps the lower of the old and new lowest touched page and
			   window floor (a shallow window's answer would otherwise make the next
			   deep scrub ask again). 0 (mincore could not say) is kept as 0. */
			if (got != 0 && low != 0) {
				if (low < got) {
					got = low;
				}
				if (cx_scrub_win_v != 0 && cx_scrub_win_v < win) {
					win = cx_scrub_win_v;
				}
			}
			low = got;
			cx_scrub_low_v = low;
			cx_scrub_win_v = win;
		}
		if (low != 0 && low < top) {
			if (low < want) {
				low = want;
			}
			/* The floor of the lowest touched page is zeroed here, word by word and
			   with no call: memset's own frame then lies in these bytes, in a page
			   already resident, and nothing a deep call wrote is left under it. */
			uintptr_t end = top - low <= 2 * (uintptr_t)cx_scrub_slack ? top : low + (uintptr_t)cx_scrub_slack;
			volatile uintptr_t *w = (volatile uintptr_t *)((low + sizeof(uintptr_t) - 1) & ~(uintptr_t)(sizeof(uintptr_t) - 1));
			volatile uintptr_t *we = (volatile uintptr_t *)(end & ~(uintptr_t)(sizeof(uintptr_t) - 1));
			while (w < we) {
				*w++ = 0;
			}
			did = (size_t)(end - low);
			m = (size_t)(top - end);
		}
	}
#endif
	if (m > 0) {
		unsigned char *b = (unsigned char *)CX_SCRUB_ALLOCA(m);
		memset(b, 0, m);
		__asm__ volatile("" : : "r"(b) : "memory");
	}
	cx_scrub_last_v = did + m;
}
/* cx_stack_scrub asks mincore every time (a literal's element: this thread
   allocated a megabyte since; a fold's step that did, #466); cx_stack_scrub_kept keeps the answer
   cx_scrub_ask_every scrubs (scrub_point: every 64 KB a thread allocates; a
   fold's step: every quarter megabyte the PROCESS allocates, k times as often
   under [par k]). */
CX_SCRUB_NOSAN __attribute__((noinline)) void cx_stack_scrub(size_t n) { cx_stack_scrub_do(n, 1); }
CX_SCRUB_NOSAN __attribute__((noinline)) void cx_stack_scrub_kept(size_t n) { cx_stack_scrub_do(n, 0); }
#else
void cx_stack_scrub(size_t n) { (void)n; }
void cx_stack_scrub_kept(size_t n) { (void)n; }
static inline size_t cx_scrub_call_n(void) { return 0; }
static inline void cx_scrub_call_note(void) {}
static inline unsigned long long cx_call_scrub_mark(void) { return 0; }
static inline void cx_call_scrub_mark_set(unsigned long long v) { (void)v; }
static inline int cx_scrub_deep(void) { return 0; }
static inline void cx_scrub_deep_clear(void) {}
static inline int cx_caller_scrub_on(void) { return 0; }
size_t cx_stack_scrub_last(void) { return 0; }
size_t cx_stack_scrub_calls(void) { return 0; }
size_t cx_scrub_asks(void) { return 0; }
size_t cx_stack_touched_below(size_t n) { (void)n; return (size_t)-1; }
#endif

/* cx_scrub_mark — this thread's gc_thread_allocated at its last scrub point
   that scrubbed (cx-private#1924 cut 4b, scrub_point): the scrub points ask
   whether a quarter megabyte was allocated since, so a run that allocates
   little never pays the memset. */
static _Thread_local unsigned long long cx_scrub_mark_v;
static inline unsigned long long cx_scrub_mark(void) { return cx_scrub_mark_v; }
static inline void cx_scrub_mark_set(unsigned long long v) { cx_scrub_mark_v = v; }
/* cx_scrub_cycle — the collector's cycle count (gc_cycles) at this thread's
   last scrub: a collection since brings the next scrub point's scrub due once
   this thread has allocated (cx-home/v#62). */
static _Thread_local unsigned long long cx_scrub_cycle_v;
static inline unsigned long long cx_scrub_cycle(void) { return cx_scrub_cycle_v; }
static inline void cx_scrub_cycle_set(unsigned long long v) { cx_scrub_cycle_v = v; }

/* cx_scrub_pace — scrub_point's due bytes (https://github.com/cx-home/cx-core-code/issues/385):
   the smaller of what a thread allocated per collection cycle (the
   allocation over `cycles` collections, per cycle, >> `shift`) and the live
   heap after the last collection (`live` >> `live_shift`), held between
   `floor` and `cap`. The live term holds `due` still while the pacer's
   headroom moves the cycle (box-p's bus loop: 17 MB live, a cycle of 16-32 MB
   -> 1 MB either way; P3a scrub-pace-live): what a thread's stale slots may
   name stays at most 1/16 of the live heap, all threads together at most 1/8
   of a cycle, never more than `cap` a thread. No cycle reads `floor`. One
   function with explicit arguments, so scrub_pace_test.v reads it by numbers
   with no collector. */
static inline unsigned long long cx_scrub_pace(unsigned long long alloc, unsigned long long cycles,
	unsigned long long live, unsigned long long floor, unsigned long long cap, unsigned shift,
	unsigned live_shift) {
	if (cycles == 0) {
		return floor;
	}
	unsigned long long d = (alloc / cycles) >> shift;
	unsigned long long l = live >> live_shift;
	if (l < d) {
		d = l;
	}
	return d < floor ? floor : (d > cap ? cap : d);
}
/* The pace's own per-thread state (cx_scrub_mark / cx_scrub_cycle keep their
   meaning, and the other scrubs set them too): the due bytes (64 KB, the
   floor = scrub_point_min_alloc, before this thread's first reading), and this
   thread's allocation and the cycle count at its last reading. scrub_point
   reads again at a scrub that sees a cycle count other than the last
   reading's, so a thread that drops from heavy to light allocation keeps a
   large due for at most one collection: the collection clause brings the next
   scrub and the next reading. */
static _Thread_local unsigned long long cx_scrub_due_v = 64 * 1024;
static _Thread_local unsigned long long cx_scrub_pace_alloc_v;
static _Thread_local unsigned long long cx_scrub_pace_cycle_v;
static inline unsigned long long cx_scrub_due(void) { return cx_scrub_due_v; }
static inline void cx_scrub_due_set(unsigned long long v) { cx_scrub_due_v = v; }
static inline unsigned long long cx_scrub_pace_cycle(void) { return cx_scrub_pace_cycle_v; }
static inline void cx_scrub_pace_read(unsigned long long alloc, unsigned long long cycles,
	unsigned long long live, unsigned long long floor, unsigned long long cap, unsigned shift,
	unsigned live_shift) {
	if (cycles != cx_scrub_pace_cycle_v) {
		cx_scrub_due_v = cx_scrub_pace(alloc - cx_scrub_pace_alloc_v, cycles - cx_scrub_pace_cycle_v,
			live, floor, cap, shift, live_shift);
		cx_scrub_pace_alloc_v = alloc;
		cx_scrub_pace_cycle_v = cycles;
	}
}
