@[has_globals]
module code

import sync
import sync.stdatomic

// handle_registry.v — the one locked id → handle table behind every process-global handle
// registry (cx-core-code#138).
//
// A handle a builtin hands back (an io file, a child process, an http connection, a bus, a
// watch, a full-text index — and, outside core, an sql connection) is an int id into a
// process-global table. Each table was a bare `map[int]&T` plus `next_id++`, written and read
// with no lock, which held only while one thread evaluated. `[par k]` runs k workers on k
// threads, and each may open, look up and close handles of its own at the same time: two
// workers drew the same id (one then closed the other's file — SIGSEGV in feof), an insert
// raced a map grow (a lost or corrupt entry — CXER3409 "closed or unknown handle", or a
// silently wrong answer). The repro in #138 crashed at k=8 and answered wrong 5 times in 20
// rounds; csv-aggregate-par and sql-roundtrips-par failed every round at k=28.
//
// HandleRegistry is that table with its lock: ids are drawn and entries written under the
// write lock, lookups take the read lock, so k workers that each look up their own handle per
// call (a read-line per row) do not serialise on each other. The value is a voidptr: every
// registry's handles are heap references, and the owning file casts back to its own type at
// its one lookup function, so a registry keeps its typed surface (io_lookup answers ?&IoHandle).
//
// Allocate one with new_handle_registry() before any thread exists — in a module's init(),
// never lazily on first use: a lazy `if g == nil { g = new }` is itself a race (two workers
// each build a table and one worker's handles land in the table nobody reads). A reference
// rwmutex, never a value one: a zeroed value sync.RwMutex global is a non-locking pthread
// rwlock on Darwin (#303, the authz #997 note).
@[heap]
pub struct HandleRegistry {
mut:
	mu      &sync.RwMutex = unsafe { nil }
	items   map[int]voidptr
	next_id int
	// gen counts removals (written under the write lock, read atomically): a thread's
	// last-lookup cache (hr_tl_*) answers only while gen is the one it was filled under
	gen u64
}

// The calling thread's last lookup (cx-private#1923): a worker reading its own file a row at a
// time asks the io table for the same id twice per row (csv:rows' pull, io:tell), and k workers
// taking one rwlock's read side per lookup bounced its cache line between cores — the
// csv-aggregate [par] rows read CPU per row 1.72x their k=1 by k=4. A hit costs one atomic load
// of `gen` and touches nothing shared. Plain ints and a pointer the registry itself keeps alive:
// a removal bumps `gen` before the entry can be freed, and ids are never reused, so a stale
// entry never answers. A @[thread_local] holder is no collector root, and needs none here.
@[thread_local]
__global (
	hr_tl_reg voidptr
	hr_tl_id  int
	hr_tl_gen u64
	hr_tl_val voidptr
)

// new_handle_registry answers an empty table; its first id is 1.
// hr_epoch hands each registry a distinct starting generation, so a thread's
// cached lookup can never match a NEW registry the collector placed at a
// freed one's address (same address, same id, generation 0 on both).
__global hr_epoch u64

pub fn new_handle_registry() &HandleRegistry {
	return &HandleRegistry{
		mu:    sync.new_rwmutex()
		items: map[int]voidptr{}
		gen:   stdatomic.add_u64(&hr_epoch, 1) << 32
	}
}

// add stores h under a fresh id and answers the id. Ids are never reused within a process.
pub fn (mut r HandleRegistry) add(h voidptr) int {
	r.mu.lock()
	r.next_id++
	id := r.next_id
	r.items[id] = h
	r.mu.unlock()
	return id
}

// get answers the handle stored under id, or nil when no handle is.
pub fn (mut r HandleRegistry) get(id int) voidptr {
	g := stdatomic.load_u64(&r.gen)
	if hr_tl_reg == voidptr(r) && hr_tl_id == id && hr_tl_gen == g {
		return hr_tl_val
	}
	r.mu.rlock()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	mut h := voidptr(0)
	if id in r.items {
		h = unsafe { r.items[id] }
	}
	r.mu.runlock()
	if h != unsafe { nil } {
		hr_tl_reg = voidptr(r)
		hr_tl_id = id
		hr_tl_gen = g
		hr_tl_val = h
	}
	return h
}

// get_or_put answers the handle stored under id; when there is none it stores h there first
// and answers h. One act under the write lock, so two callers asking for the same key (the
// one stdin handle) receive the same handle.
pub fn (mut r HandleRegistry) get_or_put(id int, h voidptr) voidptr {
	r.mu.lock()
	// a membership test, then the read: a missed read built an error value the generated code freed again, on a registry other threads share (cx-core-code#225, the #209 frame)
	if id in r.items {
		existing := unsafe { r.items[id] }
		r.mu.unlock()
		return existing
	}
	r.items[id] = h
	r.mu.unlock()
	return h
}

// remove drops the entry under id (no-op when absent).
pub fn (mut r HandleRegistry) remove(id int) {
	r.mu.lock()
	r.items.delete(id)
	stdatomic.add_u64(&r.gen, 1)
	r.mu.unlock()
}

// entries answers a copy of the table, taken under the read lock: a caller may then close and
// remove entries while it walks the copy (io_close_owned, cx-core-code#303).
pub fn (mut r HandleRegistry) entries() map[int]voidptr {
	r.mu.rlock()
	c := r.items.clone()
	r.mu.runlock()
	return c
}

// len answers the number of entries.
pub fn (mut r HandleRegistry) len() int {
	r.mu.rlock()
	n := r.items.len
	r.mu.runlock()
	return n
}
