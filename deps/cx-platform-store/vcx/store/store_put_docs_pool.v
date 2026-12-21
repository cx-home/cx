@[has_globals]
module store

import cx
import sync

// ── a bulk session's put-docs workers (cx-platform-store#99 P5) ──────────
// A put-docs call of 10,000 documents prepared them on 15 threads it started
// and joined (store_put_docs_preps), then read the cold stack on 15 more
// (store_put_docs_cold_read): 30 thread starts and exits a call. Whether a
// collection fell while those threads lived was chance, and the collector's
// small-span set for the rest of the load followed it — on the 1M native load
// 18.8-20.4k spans at the first stop of calls 16-40 when none had, 27.5-31.2k
// when one had, and with the small set the calling thread missed the pool and
// carved 4,700 spans in those calls against 462-1,085 (design-vgc1b, RESULT T3
// A judged 14:00 ET 12-03; box-p state/measure/t3/a). A local columnar table's
// bulk session (its first put-docs call to its last close) keeps its prep and
// cold-read workers instead: started by the first call that needs them, each
// parked on its own semaphore between calls (a gc-safe wait), fed one range a
// call in a slot of the pool's, and stopped at the store's last close
// (store_put_pool_stop). The answers are the per-call threads' — the same
// ranges, joined in the same order. A call that finds the pool held (a
// put-docs nested in another's scope, or concurrent writers' preps) or a
// store with no bulk session starts its own threads as before.

const put_pool_prep = 1
const put_pool_cold = 2

// PutPoolJob — one worker's range of a call: kind put_pool_prep fills res,
// put_pool_cold writes out's slots [lo, hi). The slot is cleared when the
// call gives the pool back, so a call's documents are not held by it.
struct PutPoolJob {
mut:
	kind  int
	ms    &MemStore = unsafe { nil }
	args  []cx.Node
	docs  []cx.Node
	st    &ColdStack = unsafe { nil }
	lin   &LinStack  = unsafe { nil }
	preps []PutPrep
	names []string
	out   &ColdReads = unsafe { nil }
	lo    int
	hi    int
	res   []PutPrep
}

@[heap]
struct PutDocsPool {
mut:
	busy bool
	quit bool
	kick []&sync.Semaphore
	jobs []PutPoolJob
	wg   &sync.WaitGroup = sync.new_waitgroup()
	ths  []thread
}

const store_put_pool_mu = &sync.Mutex(sync.new_mutex())

// store_put_pool_runs counts the ranges the session's workers ran (tests read it)
// store_put_pool_cap — tests only: -1 = no pool (each call starts its own
// threads), 0 = as many workers as the batch's ranges, n > 0 = at most n
// (store_put_docs_pool_held_99_test.v reads the held memory per parked worker)
__global (
	store_put_pool_runs u64
	store_put_pool_cap  int
)

// store_put_pool_k — the ranges a call of `k` ranges runs when the session's
// pool takes it (store_put_pool_cap's bound; k itself without one)
fn store_put_pool_k(k int) int {
	if store_put_pool_cap > 0 && k - 1 > store_put_pool_cap {
		return store_put_pool_cap + 1
	}
	return k
}

// store_put_pool_take — `ms`'s session pool with at least `n` workers, held
// by the caller until store_put_pool_give; nil when the store is not a local
// columnar table or another call holds it. Workers it lacks start here (each
// counted in store_put_docs_thread_starts).
fn store_put_pool_take(ms &MemStore, n int) &PutDocsPool {
	if n < 1 || store_put_pool_cap < 0 || !store_columnar_is_local(ms) {
		return unsafe { nil }
	}
	store_put_pool_mu.lock()
	mut m := unsafe { ms }
	if m.put_pool == unsafe { nil } {
		m.put_pool = &PutDocsPool{}
	}
	mut p := m.put_pool
	if p.busy || p.quit {
		store_put_pool_mu.unlock()
		return unsafe { nil }
	}
	for p.ths.len < n {
		w := p.ths.len
		p.kick << sync.new_semaphore()
		p.jobs << PutPoolJob{}
		p.ths << spawn store_put_pool_worker(p, w)
		store_put_docs_thread_starts++
	}
	p.busy = true
	store_put_pool_mu.unlock()
	return p
}

// store_put_pool_worker — worker `w`: waits for its kick, runs the range in
// its slot (store_put_pool_job, which returns before the worker waits again:
// this loop's frame holds no slice or pointer of a range), reports it done;
// ends when the pool quits
fn store_put_pool_worker(pp &PutDocsPool, w int) {
	mut p := unsafe { pp }
	mut sem := p.kick[w] // the list may grow; this semaphore stays
	for {
		sem.wait()
		if p.quit {
			break
		}
		store_put_pool_job(p, w)
		p.wg.done()
	}
}

// store_put_pool_job runs slot `w`'s range. Its own frame and its callees'
// hold the batch's slices (a cold range is handed the whole batch's preps and
// names) — words the parked worker's stack kept after the range returned, and
// the collector scans a parked thread's stack conservatively: on slice 6a's
// load (store_put_docs_pool_held_99_test.v) one parked worker held the last
// call's batch, ~1 KB a row, +10.4 MB at 10,000-row calls whatever the worker
// count, while the range ran in the wait loop's own frame. Here those words
// live in a frame that is gone before the worker waits, and the feeder clears
// the slot at the call's end (store_put_pool_give).
@[noinline]
fn store_put_pool_job(pp &PutDocsPool, w int) {
	mut p := unsafe { pp }
	mut j := unsafe { &p.jobs[w] }
	if j.kind == put_pool_prep {
		j.res = store_put_docs_prep_range_w(j.ms, j.args[0], j.docs, j.lo, j.hi)
	} else if j.kind == put_pool_cold {
		store_put_docs_cold_read_range_w(j.st, j.lin, j.preps, j.names, j.lo, j.hi, j.out)
	}
}

// store_put_pool_start — the first `n` slots' jobs are filled: run them
fn store_put_pool_start(mut p PutDocsPool, n int) {
	if n <= 0 {
		return
	}
	p.wg.add(n)
	for w in 0 .. n {
		mut s := p.kick[w]
		s.post()
	}
	store_put_pool_runs += u64(n)
}

// store_put_pool_give — the call is done with the pool: its `n` slots are
// cleared (nothing of the call stays reachable from them) and the pool is free
fn store_put_pool_give(mut p PutDocsPool, n int) {
	for w in 0 .. n {
		p.jobs[w] = PutPoolJob{}
	}
	store_put_pool_mu.lock()
	p.busy = false
	store_put_pool_mu.unlock()
}

// store_put_pool_stop ends `ms`'s session pool, if it has one (the store's
// last close): every worker is told to quit and joined
fn store_put_pool_stop(mut ms MemStore) {
	store_put_pool_mu.lock()
	pp := ms.put_pool
	ms.put_pool = unsafe { nil }
	store_put_pool_mu.unlock()
	if pp == unsafe { nil } {
		return
	}
	mut p := unsafe { pp }
	p.quit = true
	for i in 0 .. p.kick.len {
		mut s := p.kick[i]
		s.post()
	}
	for t in p.ths {
		t.wait()
	}
}
