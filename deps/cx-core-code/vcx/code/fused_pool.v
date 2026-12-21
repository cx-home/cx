@[has_globals]
module code

import os
import sync
import sync.stdatomic

// fused_pool.v — cx-core-code#309 (the column engine for cx pivots), piece 78 (pool): the fused
// passes' workers are kept across passes. A pass split its rows over t workers by spawning t
// threads and joining them: q21 spawned ~120 threads a query (1,222 in a profile-only copy of ten
// queries, cell box-p-cea34, cx build --native, box-p arm64), and its caller's thread spent ~10 % of
// the query's samples creating, joining and deallocating them (pthread create, the stack's map,
// guard and unmap, vgc_register_thread), each worker starting a create after the last. fw_run
// hands a pass's t parts to parked workers instead: each waits on its own semaphore (V's
// Semaphore wait is a GC-safe region: the collector covers a parked worker from its entry-time
// stack and never suspends it), runs part i of the pass's closure and counts itself done; the
// caller runs part 0 on its own thread and waits for the rest.
//
// The parts, their ranges and every answer are the spawned workers' (both tiers: the one pass).
// A pass started while the pool runs another (a part's own pass, or a second thread's) spawns its
// workers as before. CX_FUSED_POOL=0: every pass spawns, as before; g_fw_pool_runs counts the
// passes the pool ran, g_fw_pool_spawned the passes that spawned.

const fw_pool_max = 64

// fused_pool_off (CX_FUSED_POOL=0): every pass spawns its workers, as before
const fused_pool_off = os.getenv('CX_FUSED_POOL') == '0'

__global g_fw_pool_runs = u64(0)
__global g_fw_pool_spawned = u64(0)
__global g_fw_pool_off = false
__global g_fw_pool = &FwPool(unsafe { nil })

// g_fused_threads counts the threads the fused engine started (the kept workers, a pass's spawned
// workers); the load marks it at its end (g_fused_load_threads_at): a pass after a load that
// starts no thread leaves it as it was (cx-core-code#273 piece P1a, fused_scratch_resident_test.v).
__global g_fused_threads = u64(0)
__global g_fused_load_threads_at = u64(0)

// g_fw_pool_wide (a test's) and CX_FUSED_POOL_WIDE=1: the load starts the kept workers at the
// widest pass's part count, 2t - 1 (fl_lane_split runs its t ranges and up to t merge ranges in
// one pass), so no pass after the load starts a thread (cx-core-code#309 piece P1, design-core309f
// 06:30 ET 12-03). Unset / 0: the load starts t - 1 (P1a as read).
__global g_fw_pool_wide = false

const fw_pool_wide_env = os.getenv('CX_FUSED_POOL_WIDE') == '1'

// CX_FUSED_THREAD_TRACE=1: one stderr line '[fthread] +<n>' as the engine starts n threads (a
// read stamps the lines that fall inside the timed statement; box-p-pc309p1r's census)
const fused_thread_trace = os.getenv('CX_FUSED_THREAD_TRACE') == '1'

@[inline]
fn fused_threads_add(n int) {
	stdatomic.add_u64(&g_fused_threads, n)
	if fused_thread_trace {
		eprintln('[fthread] +${n}')
	}
}

// fw_pool_load_width: the part count the load starts the kept workers for — the widest pass's
// (2t) under CX_FUSED_POOL_WIDE=1 / g_fw_pool_wide, else t
fn fw_pool_load_width(t int) int {
	if fw_pool_wide_env || g_fw_pool_wide {
		return if 2 * t > fw_pool_max { fw_pool_max } else { 2 * t }
	}
	return t
}

// FwPool is the kept workers: worker i (1 .. n) parks on go[i]; a pass's closure is `task`, its
// parts 1 .. t-1 the workers' and part 0 the caller's; `left` counts the workers' parts not done
// and the last one posts `done`.
@[heap]
struct FwPool {
mut:
	busy u32 // 1 while a pass holds the pool (a compare-and-swap takes it)
	mine bool // the pass's caller does the running statement's work (fused_stmt_tmp.v)
	n    int // workers started (1 .. n)
	go   []&sync.Semaphore
	done &sync.Semaphore = unsafe { nil }
	task fn (int) = unsafe { nil }
	left u32
}

fn fw_pool_get() &FwPool {
	if isnil(g_fw_pool) {
		mut p := &FwPool{
			done: sync.new_semaphore()
		}
		for _ in 0 .. fw_pool_max {
			p.go << sync.new_semaphore()
		}
		g_fw_pool = p
	}
	return g_fw_pool
}

// fw_worker is kept worker i: it waits for a pass, runs its part i and counts itself done.
fn fw_worker(mut p FwPool, i int) {
	for {
		p.go[i].wait()
		f := p.task
		g_st_mine = p.mine
		f(i)
		g_st_mine = false
		if C.atomic_fetch_sub_u32(&p.left, 1) == 1 {
			p.done.post()
		}
	}
}

fn fw_call(f fn (int), i int, mine bool) {
	g_st_mine = mine
	f(i)
	g_st_mine = false
}

fn C.builtin__closure__closure_try_destroy(f voidptr)

// fw_release ends a pass's closure `f` (cx-platform-store#93, fused_closure_release_test.v): its
// captured values are a block V allocates outside the collector's reach (memdup_uncollectable —
// the one word naming it is in the closure's own page) and frees only when the closure is
// destroyed, and V destroys no closure passed as an argument. So every pass left what it captured
// — its parts, its groups' maps, the answer's columns — live for the life of the process: 33 MB a
// statement of a grouped join over 1 M rows. Called once a pass, by the entry the pass's caller
// called (fw_run, fw_run_pass, fw_run_part, fm_run), after every part has returned: no part reads
// the closure again, and every caller writes the closure in the call (`fw_run(t, fn […] …)`), so
// no one else holds it. A function that is no closure, or one already released, is left alone
// (closure_try_destroy reads its own table).
@[inline]
fn fw_release(f fn (int)) {
	C.builtin__closure__closure_try_destroy(voidptr(f))
}

// fn_release ends any closure `f` once its last call has returned (cx-core-code#330,
// sort_closure_release_test.v): V destroys a closure only where it is bound to a local and
// called directly — one handed on as an argument (a sort's comparing function) stays, and its
// captured values with it, until this.
@[inline]
fn fn_release(f voidptr) {
	C.builtin__closure__closure_try_destroy(f)
}

// fw_run runs f(0) .. f(t - 1), each once, and returns when every one has returned: on the kept
// workers (f(0) on the caller's thread) when the pool is free, else on t spawned threads. The
// pass's closure is released on return (fw_release).
fn fw_run(t int, f fn (int)) {
	fw_run_parts(t, f)
	fw_release(f)
}

// fw_run_parts is fw_run's pass, the closure kept.
fn fw_run_parts(t int, f fn (int)) {
	if t <= 1 {
		if t == 1 {
			f(0)
		}
		return
	}
	if fused_pool_off || g_fw_pool_off || t > fw_pool_max {
		fw_spawn(t, f)
		return
	}
	mut p := fw_pool_get()
	mut free := u32(0)
	if !C.atomic_compare_exchange_strong_u32(&p.busy, &free, 1) {
		// the pool runs another pass (a part's own pass, or another thread's)
		fw_spawn(t, f)
		return
	}
	for p.n < t - 1 {
		p.n++
		fused_threads_add(1)
		spawn fw_worker(mut p, p.n)
	}
	p.task = f
	p.mine = g_st_mine
	C.atomic_store_u32(&p.left, u32(t - 1))
	for i in 1 .. t {
		p.go[i].post()
	}
	f(0)
	p.done.wait()
	p.task = unsafe { nil }
	g_fw_pool_runs++
	C.atomic_store_u32(&p.busy, 0)
}

// fw_pool_start starts the kept workers a pass of `t` parts runs on (cx-core-code#273 piece P1a):
// the load calls it, so the program's first grouped pass finds them started. Nothing when the
// pool is off or runs a pass.
fn fw_pool_start(t int) {
	if fused_pool_off || g_fw_pool_off || t <= 1 || t > fw_pool_max {
		return
	}
	mut p := fw_pool_get()
	mut free := u32(0)
	if !C.atomic_compare_exchange_strong_u32(&p.busy, &free, 1) {
		return
	}
	for p.n < t - 1 {
		p.n++
		fused_threads_add(1)
		spawn fw_worker(mut p, p.n)
	}
	C.atomic_store_u32(&p.busy, 0)
}

fn fw_spawn(t int, f fn (int)) {
	mut ths := []thread{cap: t}
	fused_threads_add(t)
	for i in 0 .. t {
		ths << spawn fw_call(f, i, g_st_mine)
	}
	ths.wait()
	// counted atomically: the parts of a pool pass spawn their own passes at once
	stdatomic.add_u64(&g_fw_pool_spawned, 1)
}

// g_fw_part_runs counts the passes of a grouping by partition handed to the kept workers (piece
// 117, fused_part_pool_test.v). fw_part_env_off (CX_FUSED_PART_POOL=0) and g_fw_part_off (a
// test's): a thread a range a pass, as before (a measurement reads both).
__global g_fw_part_runs = u64(0)
__global g_fw_part_off = false

const fw_part_env_off = os.getenv('CX_FUSED_PART_POOL') == '0'

// fw_run_part is fw_run for a pass of a grouping by partition (fa_intern_runs, fa_part_groups;
// cx-core-code#309 piece 119): f(0) .. f(t - 1), each once, on the kept workers — where each of
// those passes made and joined a thread a range.
fn fw_run_part(t int, f fn (int)) {
	if t > 1 && (fw_part_env_off || g_fw_part_off) {
		fw_spawn(t, f)
		fw_release(f)
		return
	}
	if t > 1 {
		g_fw_part_runs++
	}
	fw_run(t, f)
}

// g_fw_pass_runs counts the passes of a join and of a grouping handed to the kept workers (piece
// 122, fused_pass_pool_test.v). fw_pass_env_off (CX_FUSED_PASS_POOL=0) and g_fw_pass_off (a
// test's): a thread a range a pass, as before (a measurement reads both).
__global g_fw_pass_runs = u64(0)
__global g_fw_pass_off = false

const fw_pass_env_off = os.getenv('CX_FUSED_PASS_POOL') == '0'

// fw_run_pass is fw_run for a join's passes (fj_scatter_int, the partitions' tables,
// fj_unmatched) and a grouping's (fa_dense_groups_par, fa_pack_plan_k, fa_runs_asc, the groups'
// [where]s, fl_calc_vecs; cx-core-code#309 piece 122): f(0) .. f(t - 1), each once, on the kept
// workers — where each of those passes made and joined a thread a range.
fn fw_run_pass(t int, f fn (int)) {
	if t > 1 && (fw_pass_env_off || g_fw_pass_off) {
		fw_spawn(t, f)
		fw_release(f)
		return
	}
	if t > 1 {
		g_fw_pass_runs++
	}
	fw_run(t, f)
}
