module code

import time
import sync.stdatomic

// native_par_pool_unit_test.v — https://github.com/cx-home/cx-private/issues/2119
// S2 (par-pool-claim), read through native_par_run (ctx->par) itself with
// workers written here (vcx/tests/native_par_pool_test.v reads the same
// through programs): (1) 250 calls start at most W threads in all; (2) a map
// whose first item is slow keeps at most a quarter of an even share waiting
// behind it — the workers of the other chunks end every other item while item
// 0 still runs (counted, not timed: a loaded box changes how long it takes,
// never the answer; https://github.com/cx-home/cx-core-code/issues/452); (3) a [par] started inside a worker of a [par] —
// the pool held by its caller — answers on threads of its own and never
// waits on the pool. CX_NATIVE_PAR_POOL=0 (the off arm) is read once at the
// start: under it (1) and (2) are not the pool's to keep and are skipped.

struct NppEnv {
mut:
	out   []i64
	inner i64
	// npp_held: ENDED counts the items that ended; item 0 runs until WANT of
	// them have, or for LIMIT, and writes the count it saw to SEEN
	ended u64
	want  u64
	seen  u64
	limit time.Duration
}

// npp_square writes each item's square into the env's answers
fn npp_square(c voidptr, env voidptr, lo i64, hi i64) int {
	mut e := unsafe { &NppEnv(env) }
	for i in lo .. hi {
		e.out[int(i)] = i * i
	}
	return 0
}

// npp_held: item 0 is the slow one — it ends when WANT other items have ended
// (or at LIMIT). The items its own worker took with it cannot end before it.
fn npp_held(c voidptr, env voidptr, lo i64, hi i64) int {
	mut e := unsafe { &NppEnv(env) }
	for i in lo .. hi {
		e.out[int(i)] = i
		if i != 0 {
			stdatomic.add_u64(&e.ended, 1)
			continue
		}
		t0 := time.now()
		for stdatomic.load_u64(&e.ended) < e.want && time.since(t0) < e.limit {
			time.sleep(time.millisecond)
		}
		stdatomic.store_u64(&e.seen, stdatomic.load_u64(&e.ended))
	}
	return 0
}

// npp_outer: each item runs a [par] of its own over INNER items (the inner
// call finds the pool held by this worker's caller) and answers their sum
fn npp_outer(c voidptr, env voidptr, lo i64, hi i64) int {
	mut e := unsafe { &NppEnv(env) }
	for i in lo .. hi {
		mut ie := &NppEnv{
			out: []i64{len: int(e.inner)}
		}
		if native_par_run(c, e.inner, voidptr(npp_square), voidptr(ie)) != 0 {
			return 1
		}
		mut s := i64(0)
		for v in ie.out {
			s += v
		}
		e.out[int(i)] = s + i
	}
	return 0
}

fn npp_width() i64 {
	return i64(resolve_par_width(0, false) or { 1 })
}

fn test_250_par_calls_start_at_most_w_threads() {
	if !native_par_pool_on {
		return
	}
	w := npp_width()
	ctx := &NativeCtx{}
	n := w * 4
	before := stdatomic.load_u64(&g_native_par_started)
	for r in 0 .. 250 {
		mut e := &NppEnv{
			out: []i64{len: int(n)}
		}
		assert native_par_run(voidptr(ctx), n, voidptr(npp_square), voidptr(e)) == 0
		for i in 0 .. n {
			assert e.out[int(i)] == i * i, 'call ${r} item ${i}'
		}
	}
	started := stdatomic.load_u64(&g_native_par_started) - before
	println('native_par_pool_unit: 250 calls of ${n} items, W=${w}: ${started} threads started')
	// the calls before native_par_keep_from end their threads (P1c): W more
	// for each of them
	assert started <= u64(w) * native_par_keep_from, '250 calls started ${started} threads (W=${w})'
}

// npp_even runs WF over N items in W even shares on threads started here —
// native_par_run's spawn path, the arm before the pool (CX_NATIVE_PAR_POOL=0)
fn npp_even(ctx &NativeCtx, n i64, w i64, wf voidptr, env voidptr) {
	mut rs := []int{len: int(w), init: 1}
	mut ths := []thread{cap: int(w)}
	for k in 0 .. w {
		ths << spawn native_par_part_to(voidptr(ctx), wf, env, n * k / w, n * (k + 1) / w,
			unsafe { &NArena(nil) }, unsafe { &rs[k] })
	}
	ths.wait()
	for r in rs {
		assert r == 0
	}
}

fn test_a_slow_first_item_holds_only_its_own_chunk() {
	if !native_par_pool_on {
		return
	}
	w := npp_width()
	if w < 4 {
		return
	}
	share := i64(50)
	n := w * share
	// at most a quarter of an even share may wait behind item 0 (the claimed
	// chunk is an eighth); in even shares the other 49 items of its share do
	want := u64(n - share / 4)
	ctx := &NativeCtx{}
	for r in 0 .. 2 {
		// LIMIT is only how long a red takes: the claimed map leaves item 0
		// the moment WANT is reached
		mut e := &NppEnv{
			out:   []i64{len: int(n)}
			want:  want
			limit: 60 * time.second
		}
		assert native_par_run(voidptr(ctx), n, voidptr(npp_held), voidptr(e)) == 0
		for i in 0 .. n {
			assert e.out[int(i)] == i
		}
		println('native_par_pool_unit: ${n} items on ${w}, item 0 slow: ${e.seen} of the other ${n - 1} ended while it ran on the kept threads (call ${r})')
		assert e.seen >= want, 'call ${r}: ${e.seen} of ${n - 1} items ended while item 0 ran, ${want} must (an even share waits behind it)'
	}
	// the same read of even shares never reaches WANT, however long item 0
	// waits: the read tells the two apart
	mut f := &NppEnv{
		out:   []i64{len: int(n)}
		want:  want
		limit: 200 * time.millisecond
	}
	npp_even(ctx, n, w, voidptr(npp_held), voidptr(f))
	println('native_par_pool_unit: the same in even shares: ${f.seen} of the other ${n - 1}')
	assert f.seen <= u64(n - share), 'even shares: ${f.seen} items ended while item 0 ran'
}

fn test_a_par_inside_a_par_worker_does_not_wait_on_the_pool() {
	w := npp_width()
	n := w * 2
	ctx := &NativeCtx{}
	mut e := &NppEnv{
		out:   []i64{len: int(n)}
		inner: 64
	}
	mut done := u64(0)
	mut rc := 1
	th := spawn fn (ctx &NativeCtx, n i64, e &NppEnv, done &u64) int {
		r := native_par_run(voidptr(ctx), n, voidptr(npp_outer), voidptr(e))
		stdatomic.store_u64(done, 1)
		return r
	}(ctx, n, e, &done)
	t0 := time.now()
	for stdatomic.load_u64(&done) == 0 && time.since(t0) < 30 * time.second {
		time.sleep(5 * time.millisecond)
	}
	assert stdatomic.load_u64(&done) == 1, 'a [par] inside a [par] worker did not answer in 30 s (it waits on the pool its caller holds)'
	rc = th.wait()
	assert rc == 0
	mut sq := i64(0)
	for j in 0 .. 64 {
		sq += i64(j) * j
	}
	for i in 0 .. n {
		assert e.out[int(i)] == sq + i, 'item ${i}'
	}
	println('native_par_pool_unit: ${n} outer items, each a [par] of 64 inside its worker: answered in ${time.since(t0).milliseconds()} ms')
}
