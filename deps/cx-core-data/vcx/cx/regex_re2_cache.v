@[has_globals]
module cx

import sync

// regex_re2_cache.v — compiled-RE2-handle reuse (#1080, RULED: RP-1).
//
// Before this file, EVERY re2 shim entry point compiled and destroyed the
// RE2 program per call — and the find-all/replace loop paid that per match
// iteration, so one `re:replace` with k matches performed k+1 full compiles
// (~10µs each). spec/03-approved/stdlib/re.md §3 promises "compile once and reuse the
// value" as the idiomatic performance path; the compiled `[regex …]` value
// carries only (pattern, flags), so honoring that promise means the reuse
// lives HERE, behind the shim, as an implementation detail. The opaque
// value model is unchanged, and `compile` still memoizes nothing at the
// VALUE level (each call returns a fresh element — exactly what §3 says).
//
// Design: a process-wide bounded LRU on a REGULAR global (regular globals
// are in the collector's root set; a @[thread_local] holder is NOT scanned
// under -gc e — the first cut here used one and the map was collected out
// from under a live borrow, surfacing as a garbage handle in
// re2_match_at_handle). The map is mutex-guarded; entries are refcounted
// borrows: acquire marks the entry borrowed, release unmarks, and eviction
// (which only runs inside an insert, under the lock) destroys ONLY entries
// with refs == 0 — a handle held across a match loop can never be
// destroyed under a concurrent thread's insert. RE2 match over a compiled
// object is const and thread-safe, so two threads sharing one handle is
// fine. Compilation happens OUTSIDE the lock (it is the expensive part);
// a lost insert race destroys the loser's fresh handle and borrows the
// winner's.
//
// Two key namespaces, because the two compile paths differ:
//   'f<imsulg-bits>|<pattern>' — re2_compile_checked (effective-pattern
//                                rewriting + option flags)
//   'r|<pattern>'              — raw C.cx_re2_compile (the pattern-only
//                                entry points: full/partial match,
//                                tokenize, replace-all)
// `max_match_bytes` is a MATCH budget, not a compile option — excluded.

const re2_cache_cap = 128

@[heap]
pub struct Re2Cached {
pub mut:
	handle &C.cx_re2 = unsafe { nil }
	refs   int
	tick   u64
}

__global (
	re2_cache_mu   &sync.Mutex
	re2_cache      map[string]&Re2Cached
	re2_cache_tick u64
)

fn init() {
	// A VALUE-typed zeroed sync.Mutex global is non-functional on Darwin
	// (the cx_shared_listener / arrow registry precedent) — heap-init here.
	re2_cache_mu = sync.new_mutex()
	// parser_json_scratch.v: the strict JSON parser's pooled per-parse
	// scratch, one pool and mutex per stripe (cx-private#1910).
	json_scratch_init()
	// cx-private#1812 section 4: the source-file id table (source_files.v).
	g_source_files_mu = sync.new_mutex()
}

fn re2_cache_key(pattern string, flags Re2Flags) string {
	mut bits := [u8(`f`), `-`, `-`, `-`, `-`, `-`, `-`, `|`]
	if flags.case_insensitive {
		bits[1] = `i`
	}
	if flags.multiline {
		bits[2] = `m`
	}
	if flags.dotall {
		bits[3] = `s`
	}
	if flags.unicode {
		bits[4] = `u`
	}
	if flags.literal {
		bits[5] = `l`
	}
	if flags.longest_match {
		bits[6] = `g`
	}
	return bits.bytestr() + pattern
}

// re2_cache_lookup borrows an existing entry, or returns none. Lock held
// only for the map probe.
fn re2_cache_lookup(key string) ?&Re2Cached {
	re2_cache_mu.lock()
	defer { re2_cache_mu.unlock() }
	re2_cache_tick++
	if mut e := re2_cache[key] {
		e.refs++
		e.tick = re2_cache_tick
		return e
	}
	return none
}

// re2_cache_store races a freshly compiled handle into the cache under
// `key` and returns the borrowed entry that WON — the caller's handle is
// destroyed if another thread inserted first. Evicts the least-recently-
// used unborrowed entry when the cache is full.
fn re2_cache_store(key string, handle &C.cx_re2) &Re2Cached {
	re2_cache_mu.lock()
	defer { re2_cache_mu.unlock() }
	re2_cache_tick++
	if mut existing := re2_cache[key] {
		C.cx_re2_destroy(handle)
		existing.refs++
		existing.tick = re2_cache_tick
		return existing
	}
	if re2_cache.len >= re2_cache_cap {
		mut oldest_key := ''
		mut oldest_tick := u64(18446744073709551615)
		for k, e in re2_cache {
			if e.refs == 0 && e.tick < oldest_tick {
				oldest_tick = e.tick
				oldest_key = k
			}
		}
		if oldest_key != '' {
			if victim := re2_cache[oldest_key] {
				C.cx_re2_destroy(victim.handle)
			}
			re2_cache.delete(oldest_key)
		}
		// No evictable entry (every one borrowed) → overflow transiently;
		// the next insert with an unborrowed entry present shrinks it back.
	}
	e := &Re2Cached{
		handle: handle
		refs:   1
		tick:   re2_cache_tick
	}
	re2_cache[key] = e
	return e
}

// re2_cache_acquire returns a borrowed compiled handle for (pattern,
// flags), compiling on miss (outside the lock). Errors carry the
// compile-time classes (CXER3200 / CXER3201) exactly as
// re2_compile_checked surfaces them. EVERY successful acquire must be
// paired with re2_cache_release.
pub fn re2_cache_acquire(pattern string, flags Re2Flags) !&Re2Cached {
	key := re2_cache_key(pattern, flags)
	if e := re2_cache_lookup(key) {
		return e
	}
	handle := re2_compile_checked(pattern, flags)!
	return re2_cache_store(key, handle)
}

// re2_cache_acquire_raw is the pattern-only variant backing the
// C.cx_re2_compile entry points (full/partial match, tokenize,
// replace-all — no flag rewriting).
pub fn re2_cache_acquire_raw(pattern string) ?&Re2Cached {
	key := 'r|' + pattern
	if e := re2_cache_lookup(key) {
		return e
	}
	handle := C.cx_re2_compile(pattern.str)
	if handle == unsafe { nil } {
		return none
	}
	return re2_cache_store(key, handle)
}

// re2_cache_release returns a borrowed handle. The handle stays live in
// the cache; destruction only ever happens through eviction at refs == 0
// under the lock.
pub fn re2_cache_release(mut e Re2Cached) {
	re2_cache_mu.lock()
	if e.refs > 0 {
		e.refs--
	}
	re2_cache_mu.unlock()
}

// re2_full_match_bytes reports whether the `n` bytes at `p` fully match the compiled pattern a
// borrowed handle holds (re2_cache_acquire), with no copy of the text and no cache lookup: a reader
// checking a declared pattern on every field of a column (csv.md §3.1 rows-with-schema) acquires
// the handle once.
pub fn re2_full_match_bytes(e &Re2Cached, p &u8, n int) bool {
	return C.cx_re2_full_match(e.handle, unsafe { &char(p) }, u64(n)) == 1
}
