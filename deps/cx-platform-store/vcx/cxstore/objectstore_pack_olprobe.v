@[has_globals]
module cxstore

import os
import time
import sync.stdatomic

// objectstore_pack_olprobe.v — cx-private#2037 P21X (CX_2037_OLPROBE): the
// put path's dedup probe of the held packs, made by the appending thread off
// the store's lock.
//
// W2 (64 writers, the 10 M kit: 48 held packs) spent ~1.0 ms of a 10.6 ms
// group-commit round in the leader's flush, under the store lock, asking
// every held pack's filter (and, on a filter pass, its index) whether each
// staged object is durable already — packs_have, 219 of 298 under-lock flush
// samples. Almost every answer is 'absent'. With the switch on, an append's
// own staged keys (the sink tail its scope added) are probed by the appending
// thread after its hold is released and before a leader stages them; each
// answer (present | absent) is left with G, the pack-set generation. The
// leader takes an answer only while G is still the store's: every change of
// b.packs (a seal or flush adding a pack, a fold, a compaction, a close, a
// reopen) bumps G, so an answer read against another pack set is probed again
// under the lock, as before (counted: G-stale re-probes). The active, sealing
// and pending sets are still asked under the lock (memory only).
//
// GUARD: a prober enters a counted read section (olp_readers) with the store
// lock let go — it counts itself in, then backs out if a change is in flight
// (olp_closing) — and reads b.packs and G inside it; every change of b.packs
// (and every PackReader.close of a held pack) first sets olp_closing and
// waits for the section to empty (olp_hold .. olp_unhold, the shape of
// cold_free_read_enter / cold_retire_begin), so a prober never reads an
// unmapped pack or a moving array, and the G it reads is the generation of
// the packs it asks. A released backend is not probed (the probe never calls
// ensure_packs). The keys an append probes are read from the sink under the
// lock (store_olp_keys).

// OlpAns — one off-lock answer: the key is in a held pack (present) or in
// none (absent), read against pack-set generation gen
struct OlpAns {
	present bool
	gen     u64
}

// OlpStats — the CX_COLD_STATS counters of the off-lock probe
struct OlpStats {
mut:
	sw         u64 // 0 unread, 1 off, 2 on
	packs_held u64 // the held packs the last off-lock probe asked
	probes     u64 // keys probed off the lock
	passes     u64 // filter passes (off-lock probes)
	searches   u64 // index searches (off-lock probes)
	taken      u64 // answers the leader took
	stale      u64 // answers left with another G: probed again under the lock
	ul_probes  u64 // under-lock pack probes of the put path (packs_have)
	drains     u64 // b.packs changes that found a prober inside and waited
	// design-private2037u 01:31 (the P21X ADDENDUM): the under-lock side's
	// filter passes and index searches, and the footer-index blocks read
	// from the file and CRC-checked (fd_block_ok) on each side — a filter's
	// false pass that reads a block is the stall of a staging over 1 ms
	ul_passes   u64
	ul_searches u64
	blk_off     u64
	blk_ul      u64
	map_full    u64 // answers not kept: the map was at its bound
	map_max_n   u64 // the most answers the map held (published + taken)
	map_max_b   u64 // ... and their bytes (olp_entry_bytes each)
	cap_b       u64 // the bound in bytes (0: olp_map_cap_bytes; tests set it)
}

__global g_olp = OlpStats{}

// olp_map_cap_bytes — the most bytes the answer map holds, published and
// taken together (design-private2037u 02:27: <= 1 MB)
const olp_map_cap_bytes = u64(1 << 20)

// olp_entry_bytes — an answer's bytes in the map: its key's bytes (a copy
// the map keeps), the key's string header (16), the answer (16) and the
// map's own key/value metadata (~16)
pub fn olp_entry_bytes(key_len int) int {
	return key_len + 48
}

// olp_map_cap — the bound in bytes
pub fn olp_map_cap() u64 {
	c := unsafe { stdatomic.load_u64(&g_olp.cap_b) }
	return if c == 0 { olp_map_cap_bytes } else { c }
}

// olp_map_cap_set — the bound for this process (tests; 0: the default)
pub fn olp_map_cap_set(bytes u64) {
	unsafe { stdatomic.store_u64(&g_olp.cap_b, bytes) }
}

// olp_map_held — the answers the map holds now (published + taken) and
// their bytes
pub fn (mut b PackObjectBackend) olp_map_held() (int, int) {
	b.olp_lock()
	n, by := b.olp_ans.len + b.olp_take.len, int(b.olp_ans_b + b.olp_take_b)
	b.olp_unlock()
	return n, by
}

// olp_map_note_max — under olp_lk: the map's size against its run's most
fn (b &PackObjectBackend) olp_map_note_max() {
	n := u64(b.olp_ans.len + b.olp_take.len)
	by := b.olp_ans_b + b.olp_take_b
	unsafe {
		if n > stdatomic.load_u64(&g_olp.map_max_n) {
			stdatomic.store_u64(&g_olp.map_max_n, n)
		}
		if by > stdatomic.load_u64(&g_olp.map_max_b) {
			stdatomic.store_u64(&g_olp.map_max_b, by)
		}
	}
}

// g_olp_side — what the thread's next index block read is for: 0 other, 1
// an off-lock probe, 2 the put path's probe under the lock
@[thread_local]
__global (
	g_olp_side int
)

// olp_block_read — fd_block_ok read a footer-index block from the file
@[inline]
fn olp_block_read() {
	if g_olp_side == 1 {
		unsafe { stdatomic.add_u64(&g_olp.blk_off, 1) }
	} else if g_olp_side == 2 {
		unsafe { stdatomic.add_u64(&g_olp.blk_ul, 1) }
	}
}

// olprobe_on — CX_2037_OLPROBE: on unless set to 0 (landing default), read once a process
pub fn olprobe_on() bool {
	mut st := unsafe { stdatomic.load_u64(&g_olp.sw) }
	if st == 0 {
		st = if os.getenv('CX_2037_OLPROBE') != '0' { u64(2) } else { u64(1) }
		unsafe { stdatomic.store_u64(&g_olp.sw, st) }
	}
	return st == 2
}

// olprobe_set sets CX_2037_OLPROBE for this process (tests)
pub fn olprobe_set(on bool) {
	unsafe { stdatomic.store_u64(&g_olp.sw, if on { u64(2) } else { u64(1) }) }
}

// OlpCounts — a read of the counters (CX_COLD_STATS wl-steps line, tests)
pub struct OlpCounts {
pub:
	packs_held u64
	probes     u64
	passes     u64
	searches   u64
	taken      u64
	stale      u64
	ul_probes  u64
	drains     u64
	ul_passes   u64
	ul_searches u64
	blk_off     u64
	blk_ul      u64
	map_full    u64
	map_max_n   u64
	map_max_b   u64
}

pub fn olprobe_counts() OlpCounts {
	unsafe {
		return OlpCounts{
			packs_held: stdatomic.load_u64(&g_olp.packs_held)
			probes:     stdatomic.load_u64(&g_olp.probes)
			passes:     stdatomic.load_u64(&g_olp.passes)
			searches:   stdatomic.load_u64(&g_olp.searches)
			taken:      stdatomic.load_u64(&g_olp.taken)
			stale:      stdatomic.load_u64(&g_olp.stale)
			ul_probes:  stdatomic.load_u64(&g_olp.ul_probes)
			drains:     stdatomic.load_u64(&g_olp.drains)
			ul_passes:   stdatomic.load_u64(&g_olp.ul_passes)
			ul_searches: stdatomic.load_u64(&g_olp.ul_searches)
			blk_off:     stdatomic.load_u64(&g_olp.blk_off)
			blk_ul:      stdatomic.load_u64(&g_olp.blk_ul)
			map_full:    stdatomic.load_u64(&g_olp.map_full)
			map_max_n:   stdatomic.load_u64(&g_olp.map_max_n)
			map_max_b:   stdatomic.load_u64(&g_olp.map_max_b)
		}
	}
}

// olp_hold — before a change of b.packs or a close of a held reader: no
// prober is admitted from here, and the ones inside leave first
fn (mut b PackObjectBackend) olp_hold() {
	stdatomic.add_u64(&b.olp_closing, 1)
	if stdatomic.load_u64(&b.olp_readers) > 0 {
		unsafe { stdatomic.add_u64(&g_olp.drains, 1) }
		for stdatomic.load_u64(&b.olp_readers) > 0 {
			time.sleep(5 * time.microsecond)
		}
	}
}

// olp_unhold — after the change: a new pack-set generation, probers admitted
fn (mut b PackObjectBackend) olp_unhold() {
	stdatomic.add_u64(&b.olp_gen, 1)
	stdatomic.sub_u64(&b.olp_closing, 1)
}

// pack_set_gen — G, the held pack set's generation (tests)
pub fn (b &PackObjectBackend) pack_set_gen() u64 {
	return stdatomic.load_u64(&b.olp_gen)
}

// olp_lock / olp_unlock — the published answers' spin lock (held for a map
// insert or a swap; never across a probe)
fn (mut b PackObjectBackend) olp_lock() {
	for {
		mut want := u64(0)
		if C.atomic_compare_exchange_strong_u64(voidptr(&b.olp_lk), voidptr(&want), 1) {
			return
		}
		for stdatomic.load_u64(&b.olp_lk) != 0 {
		}
	}
}

fn (mut b PackObjectBackend) olp_unlock() {
	stdatomic.store_u64(&b.olp_lk, 0)
}

fn C.atomic_compare_exchange_strong_u64(voidptr, voidptr, u64) bool

// OlpProbe — an append's off-lock probe: made by olp_begin (the keys its
// scope staged, the section entered, G read) and run (both with the store
// lock let go)
pub struct OlpProbe {
mut:
	b    &PackObjectBackend = unsafe { nil }
	keys []string
	gen  u64
	on   bool
}

// olp_begin — with the store lock let go: an OlpProbe for `keys` (hex object
// names), or an idle one (switch off, keyed or released backend, no packs, a
// change of the pack set in flight)
pub fn (mut b PackObjectBackend) olp_begin(keys []string) OlpProbe {
	mut p := OlpProbe{}
	if keys.len == 0 || !olprobe_on() || b.keyed {
		return p
	}
	stdatomic.add_u64(&b.olp_readers, 1)
	if stdatomic.load_u64(&b.olp_closing) > 0 || b.released || b.packs.len == 0 {
		stdatomic.sub_u64(&b.olp_readers, 1)
		return p
	}
	p.b = unsafe { b }
	p.keys = keys
	p.gen = stdatomic.load_u64(&b.olp_gen)
	p.on = true
	return p
}

// run — with the store lock let go: probe each key against the held packs
// (read inside the section: no change of them can start until it is left),
// leave the section, publish the answers at G
pub fn (mut p OlpProbe) run() {
	if !p.on {
		return
	}
	p.on = false
	mut b := p.b
	mut ans := []bool{len: p.keys.len}
	mut passes := 0
	mut searches := 0
	np := b.packs.len
	g_olp_side = 1
	for i, hx in p.keys {
		key := hex_to_bytes_named(hx) or { continue }
		if key.len < 24 {
			for j in 0 .. np {
				rd := unsafe { &b.packs[j].rd }
				searches++
				if rd.index_has(key) {
					ans[i] = true
					break
				}
			}
			continue
		}
		w := xor_words(key)
		for j in 0 .. np {
			rd := unsafe { &b.packs[j].rd }
			if rd.maybe_has_words(w, key) {
				passes++
				searches++
				if rd.index_search(key) {
					ans[i] = true
					break
				}
			}
		}
	}
	g_olp_side = 0
	stdatomic.sub_u64(&b.olp_readers, 1)
	unsafe {
		stdatomic.store_u64(&g_olp.packs_held, u64(np))
		stdatomic.add_u64(&g_olp.probes, p.keys.len)
		stdatomic.add_u64(&g_olp.passes, passes)
		stdatomic.add_u64(&g_olp.searches, searches)
	}
	// the map holds at most olp_map_cap bytes, published and taken
	// together: past it an answer is not kept (its key is probed under the
	// lock at the stage, as with the switch off)
	cap := olp_map_cap()
	mut full := 0
	b.olp_lock()
	for i, hx in p.keys {
		if hx !in b.olp_ans {
			cost := u64(olp_entry_bytes(hx.len))
			if b.olp_ans_b + b.olp_take_b + cost > cap {
				full++
				continue
			}
			b.olp_ans_b += cost
		}
		b.olp_ans[hx] = OlpAns{
			present: ans[i]
			gen:     p.gen
		}
	}
	b.olp_map_note_max()
	b.olp_unlock()
	if full > 0 {
		unsafe { stdatomic.add_u64(&g_olp.map_full, full) }
	}
}

// olp_take_answers — the leader, under the store lock, at the start of a
// flush's stage: the answers published so far become this flush's (the
// previous flush's are dropped; an answer published later waits for the next)
fn (mut b PackObjectBackend) olp_take_answers() {
	if !olprobe_on() {
		return
	}
	b.olp_lock()
	b.olp_take = b.olp_ans.move()
	b.olp_take_b = b.olp_ans_b
	b.olp_ans = map[string]OlpAns{}
	b.olp_ans_b = 0
	b.olp_unlock()
}

// olp_drop_answers — the flush's stage is over: its answers leave the map
// (every key they answer is staged, or durable, by now)
fn (mut b PackObjectBackend) olp_drop_answers() {
	if b.olp_take.len > 0 || b.olp_take_b > 0 {
		b.olp_lock()
		b.olp_take = map[string]OlpAns{}
		b.olp_take_b = 0
		b.olp_unlock()
	}
}

// put_durable — the put path's 'is this object durable already' (under the
// store lock): the active log, the sealing one, then an off-lock answer at
// the current G, else the held packs (packs_have, counted)
fn (b &PackObjectBackend) put_durable(hx string, key []u8) bool {
	if b.active_has(key) || b.sealing_has(key) {
		return true
	}
	if b.olp_take.len > 0 && hx != '' {
		if a := b.olp_take[hx] {
			if a.gen == stdatomic.load_u64(&b.olp_gen) && !b.released {
				unsafe { stdatomic.add_u64(&g_olp.taken, 1) }
				return a.present
			}
			unsafe { stdatomic.add_u64(&g_olp.stale, 1) }
		}
	}
	unsafe { stdatomic.add_u64(&g_olp.ul_probes, 1) }
	return b.packs_have_counted(key)
}

// packs_have_counted — packs_have, its filter passes, index searches and
// index block reads counted as the put path's under the lock
fn (b &PackObjectBackend) packs_have_counted(key []u8) bool {
	b.ensure_packs()
	g_olp_side = 2
	defer {
		g_olp_side = 0
	}
	if key.len < 24 {
		for r in b.packs {
			unsafe { stdatomic.add_u64(&g_olp.ul_searches, 1) }
			if r.rd.index_has(key) {
				return true
			}
		}
		return false
	}
	w := xor_words(key)
	for i in 0 .. b.packs.len {
		rd := unsafe { &b.packs[i].rd }
		if rd.maybe_has_words(w, key) {
			unsafe {
				stdatomic.add_u64(&g_olp.ul_passes, 1)
				stdatomic.add_u64(&g_olp.ul_searches, 1)
			}
			if rd.index_search(key) {
				return true
			}
		}
	}
	return false
}
