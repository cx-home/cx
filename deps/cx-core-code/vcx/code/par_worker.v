@[has_globals]
module code

import sync.stdatomic

// par_worker.v — what a platform module may know about the `[par]` worker it runs
// on, and its one hook at the end of each item (cx-private#1936, RULED: SQLPAR-1).
//
// cx-platform-db's sqlite engine holds ONE read transaction per worker share
// instead of one per statement: k workers reading one SQLite file each took the
// file's per-process shm mutex at every autocommit SELECT and serialized on it
// (#1923: ~33 % of each worker waiting at k=2). The engine opens that
// transaction only on a `[par]` worker thread (par_worker_token != 0) and ends
// it when the item (the worker's share) ends, before its result reaches the
// parent: a handle a share hands back carries no transaction, and the parent
// never runs beside a worker's COMMIT.
//
// The token is per thread and per worker run: drawn from one counter at the
// worker's start, never reused, 0 off a worker. A plain u64 in thread-local
// storage holds no pointer, so it needs no collector root. The hooks are
// registered from module init() functions, before any thread exists, and
// only read afterwards.

@[thread_local]
__global (
	g_par_tl_token   u64
	g_par_tl_pending bool
)

__global (
	g_par_token_next u64
	g_par_item_hooks []fn ()
)

// par_worker_token answers the calling thread's `[par]` worker token, 0 when it
// is not a `[par]` worker.
pub fn par_worker_token() u64 {
	return g_par_tl_token
}

// par_worker_note_pending records that the calling worker holds per-share state
// a hook ends at the item's end (the sqlite engine's implicit read
// transaction): par_item_end runs the hooks only after one of these.
pub fn par_worker_note_pending() {
	g_par_tl_pending = true
}

// on_par_item_end registers `f` to run on a `[par]` worker's thread at the end
// of each item that noted pending state. Call it from a module's init().
pub fn on_par_item_end(f fn ()) {
	g_par_item_hooks << f
}

fn par_worker_begin() {
	g_par_tl_token = stdatomic.add_u64(&g_par_token_next, 1) + 1
	g_par_tl_pending = false
}

fn par_worker_end() {
	par_item_end()
	g_par_tl_token = 0
	// the worker's index in the per-thread spare tables goes to the next thread
	// (https://github.com/cx-home/cx-examples/issues/249)
	ru_spare_release()
}

// par_item_end ends the item's per-share state: called by each `[par]` worker
// before it sends an item's (or a chunk's) result to the parent.
fn par_item_end() {
	if !g_par_tl_pending {
		return
	}
	g_par_tl_pending = false
	for f in g_par_item_hooks {
		f()
	}
}
