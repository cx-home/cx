module cxstore

import os
import sync.stdatomic

// cx-private#2037 P22X step 3 (switch CX_2037_LEANAPP, on unless =0: the landing default): the open set out of
// the collector's count. On W2's 10 M kit the collector marks 14 MB from the open on, and
// 4.4 MB of it are the active log's refs and lineage records, kept as strings until a seal
// or a checkpoint writes them to the manifest (pack.active_refs 2.13 MB + active_lin
// 2.26 MB; pp2037-p22xa's open READ, 12-05). With the switch on the records the backend
// keeps are copied into a RecArena — malloc'd chunks the collector neither counts nor
// scans — one for the active log and one for the sealing log, each freed when its log's
// records are dropped (the seal's finish, the refs' persistence, a replay's reset) and at
// the backend's release (what is still kept is copied back to the collector first). Every
// reader of the records copies them (a join, a split, .bytes()), so no view outlives its
// arena.

struct RecArenaG {
mut:
	on    u64 // 0 unread, 1 off, 2 on
	bytes u64 // bytes the arenas hold (tests read it)
	kept  u64 // bytes of the records kept in them
}

const rec_arena_g = unsafe { &RecArenaG(counter_struct_noscan(sizeof(RecArenaG))) }

const rec_arena_chunk = 256 * 1024

// rec_arena_chunk_min — an arena's first chunk (P22X W1)
const rec_arena_chunk_min = 16 * 1024

pub fn rec_arena_on() bool {
	mut st := unsafe { stdatomic.load_u64(&rec_arena_g.on) }
	if st == 0 {
		st = if os.getenv('CX_2037_LEANAPP') != '0' { u64(2) } else { u64(1) }
		unsafe { stdatomic.store_u64(&rec_arena_g.on, st) }
	}
	return st == 2
}

// rec_arena_set — tests: the switch on or off for this process (0 = read the env again)
pub fn rec_arena_set(on int) {
	v := if on > 0 { u64(2) } else if on == 0 { u64(0) } else { u64(1) }
	unsafe { stdatomic.store_u64(&rec_arena_g.on, v) }
}

// rec_arena_bytes — the bytes every arena holds now
pub fn rec_arena_bytes() u64 {
	return unsafe { stdatomic.load_u64(&rec_arena_g.bytes) }
}

// rec_arena_kept — the bytes of the records the arenas keep now
pub fn rec_arena_kept() u64 {
	return unsafe { stdatomic.load_u64(&rec_arena_g.kept) }
}

struct RecArena {
mut:
	chunks []voidptr
	cur    &u8 = unsafe { nil }
	left   int
	held   u64
	kept   u64
}

// keep answers `s` copied into the arena (a NUL after it, as a V string has)
fn (mut a RecArena) keep(s string) string {
	if s.len == 0 {
		return ''
	}
	n := s.len + 1
	mut p := unsafe { &u8(nil) }
	if n > rec_arena_chunk / 4 {
		p = unsafe { &u8(C.malloc(usize(n))) }
		a.chunks << voidptr(p)
		a.held += u64(n)
		unsafe { stdatomic.add_u64(&rec_arena_g.bytes, n) }
	} else {
		if n > a.left {
			// P22X W1: a small first chunk, each next one as large as the arena holds
			// (up to rec_arena_chunk) — a 1-writer log keeps few records at a time
			mut cs := if a.held >= u64(rec_arena_chunk) { rec_arena_chunk } else { int(a.held) }
			if cs < rec_arena_chunk_min {
				cs = rec_arena_chunk_min
			}
			for cs < n {
				cs *= 2
			}
			a.cur = unsafe { &u8(C.malloc(usize(cs))) }
			a.chunks << voidptr(a.cur)
			a.left = cs
			a.held += u64(cs)
			unsafe { stdatomic.add_u64(&rec_arena_g.bytes, cs) }
		}
		p = a.cur
		unsafe {
			a.cur = a.cur + n
		}
		a.left -= n
	}
	a.kept += u64(s.len)
	unsafe { stdatomic.add_u64(&rec_arena_g.kept, s.len) }
	unsafe {
		vmemcpy(p, s.str, s.len)
		p[s.len] = 0
		return tos(p, s.len)
	}
}

// free_all releases every chunk; the strings it answered must be dropped first
fn (mut a RecArena) free_all() {
	if a.chunks.len == 0 {
		return
	}
	for c in a.chunks {
		unsafe { C.free(c) }
	}
	unsafe { stdatomic.sub_u64(&rec_arena_g.bytes, int(a.held)) }
	unsafe { stdatomic.sub_u64(&rec_arena_g.kept, int(a.kept)) }
	a.kept = 0
	a.chunks = []voidptr{}
	a.cur = unsafe { nil }
	a.left = 0
	a.held = 0
}

// rec_keep — a record the backend keeps for its active log: in the arena with the switch
// on, as it is without
fn (mut b PackObjectBackend) rec_keep(s string) string {
	if !rec_arena_on() {
		return s
	}
	return b.rec_arena.keep(s)
}

// rec_to_gc — the kept records copied back to the collector, then the arenas freed (the
// backend's release: whoever reads the records after it reads copies of its own)
fn (mut b PackObjectBackend) rec_to_gc() {
	if b.rec_arena.chunks.len == 0 && b.sealing.arena.chunks.len == 0 {
		return
	}
	b.active_refs = rec_copies(b.active_refs)
	b.active_lin = rec_copies(b.active_lin)
	b.sealing.refs = rec_copies(b.sealing.refs)
	b.sealing.lin = rec_copies(b.sealing.lin)
	b.rec_arena.free_all()
	b.sealing.arena.free_all()
}

fn rec_copies(a []string) []string {
	mut out := []string{cap: a.len}
	for s in a {
		out << s.clone()
	}
	return out
}

// rec_arena_trim (P22X W1, CX_2037_LEANAPP=1) — after a checkpoint dropped kept records
// (refs_persisted_upto, lin_persisted_upto): the arena frees nothing record by record, so
// when it holds more than twice the bytes of the records the log still keeps, plus one
// chunk, those records are copied into a fresh arena and the old one is freed. Without
// it a log that never seals (W1: 1 writer, 1 KB values) held every record of the run.
fn (mut b PackObjectBackend) rec_arena_trim() {
	if b.rec_arena.chunks.len == 0 {
		return
	}
	mut live := u64(0)
	for r in b.active_refs {
		live += u64(r.len + 1)
	}
	for r in b.active_lin {
		live += u64(r.len + 1)
	}
	if b.rec_arena.held <= 2 * live + u64(rec_arena_chunk) {
		return
	}
	mut fresh := RecArena{}
	mut refs := []string{cap: b.active_refs.len}
	for r in b.active_refs {
		refs << fresh.keep(r)
	}
	mut lins := []string{cap: b.active_lin.len}
	for r in b.active_lin {
		lins << fresh.keep(r)
	}
	b.active_refs = refs
	b.active_lin = lins
	b.rec_arena.free_all()
	b.rec_arena = fresh
}
