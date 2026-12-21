@[has_globals]
module store

import os
import sync.stdatomic

// The precise stack filter (cx-private#2037 P8X; switch CX_2037_SFPREC=1,
// read when a filter is made; unset or 0 = the one Bloom over every capped
// level, as before). The Bloom answers yes / no once, and on 'maybe' every
// covered level was read in turn: a key a capped level holds read about half
// the stack (70.9 levels a present doc lookup on the 10 M kit). This table
// answers WHICH covered level holds a key: one 16-bit entry per key of each
// covered level (an 8-bit fingerprint, an 8-bit level slot) in 4-entry
// buckets, each key at one of two buckets (partial-key cuckoo), held outside
// the collector's heap. A lookup reads the levels its fingerprint names,
// newest first; a key no entry names is in no covered level.
//
// Soundness: an entry is never removed and never rewritten to another slot,
// so every covered level holding a key keeps an entry naming its slot. Slots
// carry an order (u64) that sorts as the stack does; a slot whose level left
// the stack (a merge of capped levels, or a level gone) is read through the
// live covered level of the smallest order at or above its own — the merged
// level takes the largest order of the dead slots it replaced — and when that
// level does not answer, the walk reads every covered level below it (the
// unfiltered walk). A table that cannot place a level (256 slots used, no
// order gap) is marked broken: every covered level is read, as without a
// filter, until the doubling job's rebuild replaces it.
const sfp_bucket = 4
const sfp_max_kicks = 500
const sfp_max_slots = 255
const sfp_gap = u64(1) << 32
const sfp_stash_max = 32
const sfp_max_subs = 4
const sfs_max_subs = 40 // with CX_2037_SFSMALL and a stored table (P18X-REGROW)
const sfp_hot_at = 3 // entries of one fingerprint in a key's two buckets
// the stored table's name: <stack filter prefix>p-<generation> (P18X)
const sfs_tag = 'p-'
// P25X (cx-private#2037): with CX_2037_SFSMALL a cuckoo sub-table's two
// candidate buckets of a key lie in one block of sfp_blk buckets (1 KiB): the
// second is the first XOR a nonzero offset below sfp_blk from the key's
// fingerprint, so a stored sub-table answers a key from ONE read. Sized for
// 85 % (not 93 %): a block's keys spread as Poisson around its mean, and at
// 85 % of 512 places ~1 block in 6,000 passes them (the stash takes those)
const sfp_blk = u64(128)
const sfp_blk_load = 75 // headroom for the folds (store_sfs_fold_2037.v)

@[heap]
struct SfpSub {
mut:
	ents []u16
	nbk  u64
	n    int
	wb   &SfiltWords = unsafe { nil }
	// (bucket << 16 | entry) of the entries the kicks left homeless
	stash []u64
	// a sub-table of a stored table (P18X, CX_2037_SFSMALL): no entries in
	// memory — a lookup preads its two buckets from the held file at foff
	sf   &SfsFile = unsafe { nil }
	foff i64
	// slice F3 (cx-private#2037, CX_2037_SFSMALL with a stored table): the
	// WIDE overflow — one u64 an entry, 1<<40 | the key hash's high 32 bits
	// << 8 | slot. In memory `w` is linear probing over `nbk` places (ideal =
	// h32 * nbk >> 32); stored, the entries are in h32 order (ordered linear
	// probing: place = max(ideal, the previous place + 1)) over `wlen`
	// places, so the next write MERGES them with the sealed in-memory ones as
	// a stream — no key read, no table in memory — and a table holds at most
	// one stored overflow beside its base. 32 hash bits answer a wrong level
	// for ~n / 2^32 of absent keys (none in practice).
	wide bool
	w    []u64
	wlen u64
	// P25X: the second bucket is in the first one's block (nbk a multiple of
	// sfp_blk); a stored CXSFLT03 sub-table, or a new one under the switch
	blk bool
}

@[heap]
struct SfpTable {
mut:
	subs    []&SfpSub
	sname   []string // slot -> the covered level's name
	sord    []u64    // slot -> its order (sorts as the stack)
	slot_of map[string]int
	scount  []int // slot -> the keys added under it
	// a key added under several slots (a stream advanced in most lineage
	// segments: 268 repeats over 135 segments on the 10 M kit) holds its two
	// buckets after a few: its full hash -> the newest slot it was added
	// under (by order) lives here instead; that level answers for it
	hot    map[u64]int
	nkeys  int
	broken bool
	cur    int // the slot the next adds name
	rng    u64
	// bytes of stored entries (CXSFLT02) the table's older sub-tables read
	// by pread from the held file (P18X, CX_2037_SFSMALL); 0 = none
	stored i64
	// a background image write the next adopt takes (P18X-REGROW)
	swap &SfsSwap = unsafe { nil }
}

// sfp_switch — CX_2037_SFPREC (on unless =0: the landing default) makes every new stack filter the precise table
fn sfp_switch() bool {
	return os.getenv('CX_2037_SFPREC') != '0'
}

// sfp_off — the second arm, CX_2037_SFOFF=1: no stack filter at all (P8X (b))
fn sfp_off() bool {
	return os.getenv('CX_2037_SFOFF') == '1'
}

fn sfp_sub_new(nkeys int) &SfpSub {
	// i64: at 10 M aggregates nkeys * 100 passes an int (cx-private#2037 P8X kit read)
	blk := sfs_switch()
	mut nbk := u64((i64(nkeys) * 100 / i64(if blk { sfp_blk_load } else { 93 }) + sfp_bucket - 1) / sfp_bucket)
	if nbk < 64 {
		nbk = 64
	}
	if blk {
		nbk = (nbk + sfp_blk - 1) / sfp_blk * sfp_blk
	}
	wb, words := sfilt_words_alloc(int((nbk * sfp_bucket + 3) / 4))
	mut e := []u16{}
	unsafe {
		e.data = words.data
		e.len = int(nbk * sfp_bucket)
		e.cap = e.len
		e.flags = .nofree
	}
	now := stdatomic.add_u64(&g_sfp_bytes, int(wb.len))
	if now > g_sfp_bytes_max {
		g_sfp_bytes_max = now // counted (racy, a read's peak)
	}
	return &SfpSub{
		ents: e
		nbk:  nbk
		wb:   wb
		blk:  blk
	}
}

// sfp_wide_new — an in-memory wide overflow of `bytes` (slice F3)
fn sfp_wide_new(bytes i64) &SfpSub {
	mut n := u64(bytes / 8)
	if n < 1024 {
		n = 1024
	}
	wb, words := sfilt_words_alloc(int(n))
	now := stdatomic.add_u64(&g_sfp_bytes, int(wb.len))
	if now > g_sfp_bytes_max {
		g_sfp_bytes_max = now // counted (racy, a read's peak)
	}
	return &SfpSub{
		wide: true
		w:    words
		nbk:  n
		wb:   wb
	}
}

// a fresh in-memory wide overflow's bytes: 64 KiB (or the due bytes, when
// less); each next one twice its predecessor's, at most the due bytes
fn sfw_first_bytes() i64 {
	d := sfs_due_bytes()
	return if d < 65536 { d } else { 65536 }
}

fn sfw_next_bytes(cur i64) i64 {
	d := sfs_due_bytes()
	return if 2 * cur > d { d } else { 2 * cur }
}

@[inline]
fn sfw_ent(h u64, slot int) u64 {
	return u64(1) << 40 | (h >> 32) << 8 | u64(slot)
}

@[inline]
fn sfw_h32(e u64) u64 {
	return (e >> 8) & 0xffffffff
}

@[inline]
fn sfw_ideal(h32 u64, n u64) u64 {
	return (h32 * n) >> 32
}

// wide_put — entry `e` into the in-memory wide overflow (an equal entry is
// kept once); the caller keeps the load under 90 %. A reader off the lock
// sees the place empty or filled, never a moved entry.
fn (mut s SfpSub) wide_put(e u64) {
	mut i := sfw_ideal(sfw_h32(e), s.nbk)
	for {
		v := s.w[i]
		if v == 0 {
			s.w[i] = e
			s.n++
			return
		}
		if v == e {
			return
		}
		i++
		if i == s.nbk {
			i = 0
		}
	}
}

fn sfw_out(e u64, mut out []int) {
	sl := int(e & 0xff)
	if sl !in out {
		out << sl
	}
}

// wide_find — the slots of `h32` in a wide overflow; false when a stored
// one could not be read
fn (s &SfpSub) wide_find(h32 u64, mut out []int) bool {
	if s.sf == unsafe { nil } {
		mut i := sfw_ideal(h32, s.nbk)
		for {
			v := s.w[i]
			if v == 0 {
				return true
			}
			if sfw_h32(v) == h32 {
				sfw_out(v, mut out)
			}
			i++
			if i == s.nbk {
				i = 0
			}
		}
		return true
	}
	mut pos := sfw_ideal(h32, s.nbk)
	mut win := [8]u64{}
	for pos < s.wlen {
		m := if s.wlen - pos < 8 { int(s.wlen - pos) } else { 8 }
		stdatomic.add_u64(&g_sfs_preads, 1)
		sfr_note_read(1)
		if cold_pread(s.sf.fd, voidptr(&win[0]), m * 8, s.foff + i64(pos) * 8) != m * 8 {
			return false
		}
		for j in 0 .. m {
			e := win[j]
			if e == 0 {
				return true
			}
			eh := sfw_h32(e)
			if eh > h32 {
				return true
			}
			if eh == h32 {
				sfw_out(e, mut out)
			}
		}
		pos += u64(m)
	}
	return true
}

fn sfp_new(nkeys int) &SfpTable {
	return &SfpTable{
		subs: [sfp_sub_new(nkeys)]
		rng:  0x9e3779b97f4a7c15
	}
}

// sfp_bytes — the table's memory (its entries), counted
fn sfp_bytes(t &SfpTable) i64 {
	mut b := i64(0)
	for s in t.subs {
		if s.wb != unsafe { nil } {
			b += i64(s.wb.len)
		}
	}
	return b
}

fn sfp_release(mut t SfpTable) {
	for mut s in t.subs {
		if s.wb != unsafe { nil } {
			stdatomic.sub_u64(&g_sfp_bytes, int(s.wb.len))
		}
		sfilt_words_drop(s.wb)
		sfs_file_drop(s.sf)
		s.sf = unsafe { nil }
		s.wb = unsafe { nil }
		s.ents = []u16{}
		s.w = []u64{}
		s.nbk = 0
	}
	t.subs = []
}

@[inline]
fn sfp_fp(h u64) u16 {
	f := u16(h >> 56)
	return if f == 0 { u16(1) } else { f }
}

@[inline]
fn sfp_mix(fp u16) u64 {
	return (u64(fp) * 0xc2b2ae3d27d4eb4f) >> 17
}

@[inline]
fn (s &SfpSub) b1(h u64) u64 {
	if s.blk {
		// P25X: from the high 32 bits, which a wide overflow entry keeps
		return ((h >> 32) * s.nbk) >> 32
	}
	return ((h & 0xffffffff) * s.nbk) >> 32
}

// fpk — the fingerprint of `h` in this sub-table (P25X: a blocked one's
// from bits 32-39, not the top 8 the first bucket depends on)
@[inline]
fn (s &SfpSub) fpk(h u64) u16 {
	if s.blk {
		return sfp_fpb(h >> 32)
	}
	return sfp_fp(h)
}

@[inline]
fn (s &SfpSub) alt(b u64, fp u16) u64 {
	// an involution: alt(alt(b)) == b
	if s.blk {
		// P25X: in b's block (b XOR 1..sfp_blk-1)
		return b ^ (sfp_mix(fp) % (sfp_blk - 1) + 1)
	}
	m := sfp_mix(fp) % s.nbk
	return (m + s.nbk - b) % s.nbk
}

// same_fp — the entries of bucket `b` with fingerprint `fp`
fn (s &SfpSub) same_fp(b u64, fp u16) int {
	at := int(b) * sfp_bucket
	mut n := 0
	for j in 0 .. sfp_bucket {
		if s.ents[at + j] >> 8 == fp {
			n++
		}
	}
	return n
}

fn (mut s SfpSub) put_in(b u64, e u16) bool {
	at := int(b) * sfp_bucket
	for j in 0 .. sfp_bucket {
		if s.ents[at + j] == 0 {
			s.ents[at + j] = e
			s.n++
			return true
		}
	}
	return false
}

// add_slot places entry (fp, slot) for `h` in the newest sub-table (the
// older ones are full): one of its two buckets, else cuckoo kicks; an entry
// left homeless after the kicks goes to the sub-table's stash (its bucket
// kept beside it), and a stash past sfp_stash_max closes the sub-table — the
// next keys go to a new one.
fn (mut t SfpTable) add_slot(h u64, slot int) {
	mut s := t.subs[t.subs.len - 1]
	fp := s.fpk(h)
	mut e := (fp << 8) | u16(slot)
	t.nkeys++
	// `in` first: an option read of a map key it does not hold allocates
	// its error (24 B) — once a key added, the precise cover's whole heap
	// cost (cx-private#2037 L1-C: +53 B a document of a put-docs commit)
	if t.hot.len > 0 && h in t.hot {
		old := t.hot[h]
		if t.sord[slot] > t.sord[old] {
			t.hot[h] = slot
		}
		return
	}
	if s.wide {
		// slice F3: a key added under several slots holds one entry each;
		// past 70 % a new one twice the size (at most sfs_due_bytes) takes
		// the adds — the image write (sfs_mem_due) takes them all
		if i64(s.n + 1) * 100 > i64(s.nbk) * 70 {
			s = sfp_wide_new(sfw_next_bytes(i64(s.nbk) * 8))
			t.subs << s
		}
		s.wide_put(sfw_ent(h, slot))
		return
	}
	mut b := s.b1(h)
	if s.same_fp(b, fp) + s.same_fp(s.alt(b, fp), fp) >= sfp_hot_at {
		t.hot[h] = slot
		return
	}
	if s.put_in(b, e) || s.put_in(s.alt(b, fp), e) {
		return
	}
	for _ in 0 .. sfp_max_kicks {
		t.rng ^= t.rng << 13
		t.rng ^= t.rng >> 7
		t.rng ^= t.rng << 17
		j := int(t.rng % sfp_bucket)
		at := int(b) * sfp_bucket + j
		v := s.ents[at]
		s.ents[at] = e
		e = v
		b = s.alt(b, u16(e >> 8))
		if s.put_in(b, e) {
			return
		}
	}
	s.stash << (b << 16) | u64(e)
	if s.stash.len > sfp_stash_max {
		// half the keys so far: a table grown level by level (the lineage at
		// open adopts its segments a few at a time) stays within a few
		// sub-tables; past sfp_max_subs the background rebuild makes one
		// table of the keys' size (on the 10 M kit, a sixteenth made 29)
		if sfs_switch() && t.stored > 0 {
			// P18X-REGROW: sized to the keys held in memory (those capped
			// since the last image), not to the stored ones too: half the
			// table's keys made a 32 MB sub-table on the 10 M kit's refs
			// slice F3: the wide overflow takes the next adds
			t.subs << sfp_wide_new(sfw_first_bytes())
		} else {
			t.subs << sfp_sub_new(if t.nkeys / 2 > 65536 { t.nkeys / 2 } else { 65536 })
		}
	}
}

// begin_slot opens a slot for the covered level `name` at `order`; false when
// the table has no slot left (it is then broken)
fn (mut t SfpTable) begin_slot(name string, order u64) bool {
	if name in t.slot_of {
		t.cur = t.slot_of[name]
		return true
	}
	if t.sname.len >= sfp_max_slots {
		t.broken = true
		t.cur = -1
		return false
	}
	t.cur = t.sname.len
	t.slot_of[name] = t.cur
	t.sname << name
	t.sord << order
	t.scount << 0
	return true
}

fn (mut t SfpTable) add(h u64) {
	if t.cur < 0 || t.broken {
		return
	}
	t.scount[t.cur]++
	t.add_slot(h, t.cur)
}

// slots answers the slots whose entries match `h` (each once); false when a
// stored sub-table's bucket could not be read (the caller reads every
// covered level, as for a broken table)
fn (t &SfpTable) slots(h u64, mut out []int) bool {
	// `in` first: a missed option read allocates its error (L1-C)
	if t.hot.len > 0 && h in t.hot {
		out << t.hot[h]
	}
	if t.stored > 0 {
		sfr_note_plan()
	}
	for s in t.subs {
		if s.nbk == 0 {
			continue
		}
		fp := s.fpk(h)
		if s.sf != unsafe { nil } {
			// P25X: a stored sub-table's answer is the thread's kept one when
			// it asked this key before (the append's walk off the lock), else
			// it is read (one read a key) and kept
			mut got := SfmRes{}
			if !sfm_get(s.sf.id, s.foff, h, mut got) {
				if !s.stored_find(h, fp, mut got) || got.over {
					return false
				}
				sfm_put(s.sf.id, s.foff, h, got)
			}
			for i in 0 .. got.n {
				sfp_out(int(got.sl[i]), mut out)
			}
		} else if s.wide {
			s.wide_find(h >> 32, mut out)
		} else {
			b1 := s.b1(h)
			for bb in [b1, s.alt(b1, fp)] {
				at := int(bb) * sfp_bucket
				for j in 0 .. sfp_bucket {
					e := s.ents[at + j]
					if e >> 8 == fp {
						sfp_out(int(e & 0xff), mut out)
					}
				}
			}
		}
		if s.wide {
			continue
		}
		b1 := s.b1(h)
		for x in s.stash {
			e := u16(x & 0xffff)
			bx := x >> 16
			if e >> 8 == fp && (bx == b1 || bx == s.alt(b1, fp)) {
				sfp_out(int(e & 0xff), mut out)
			}
		}
	}
	return true
}

@[inline]
fn sfp_out(sl int, mut out []int) {
	if sl !in out {
		out << sl
	}
}

// stored_find — the slots a stored sub-table's entries give `h`, read from
// its file: a blocked cuckoo sub-table's two buckets in ONE read spanning
// them (P25X), an unblocked one's (CXSFLT02) in two, the wide overflow's
// window(s); false when the file could not be read
fn (s &SfpSub) stored_find(h u64, fp u16, mut got SfmRes) bool {
	if s.wide {
		return s.wide_find_stored(h >> 32, mut got)
	}
	b1 := s.b1(h)
	b2 := s.alt(b1, fp)
	if s.blk {
		lo := if b1 < b2 { b1 } else { b2 }
		hi := if b1 < b2 { b2 } else { b1 }
		mut blkb := [512]u16{}
		if !sfs_span(s.sf, s.foff + i64(lo) * sfp_bucket * 2, int(hi - lo + 1), &blkb[0]) {
			return false
		}
		for q in 0 .. 2 {
			at := int(if q == 0 { b1 - lo } else { b2 - lo }) * sfp_bucket
			for j in 0 .. sfp_bucket {
				e := blkb[at + j]
				if e >> 8 == fp {
					got.add(int(e & 0xff))
				}
			}
		}
		return true
	}
	mut bk := [sfp_bucket]u16{}
	for q in 0 .. 2 {
		bb := if q == 0 { b1 } else { b2 }
		if !sfs_bucket(s.sf, s.foff + i64(bb) * sfp_bucket * 2, &bk[0]) {
			return false
		}
		for j in 0 .. sfp_bucket {
			e := bk[j]
			if e >> 8 == fp {
				got.add(int(e & 0xff))
			}
		}
	}
	return true
}

// wide_find_stored — wide_find's stored half, into a stack answer (P25X)
fn (s &SfpSub) wide_find_stored(h32 u64, mut got SfmRes) bool {
	mut pos := sfw_ideal(h32, s.nbk)
	mut win := [8]u64{}
	for pos < s.wlen {
		m := if s.wlen - pos < 8 { int(s.wlen - pos) } else { 8 }
		stdatomic.add_u64(&g_sfs_preads, 1)
		sfr_note_read(1)
		if cold_pread(s.sf.fd, voidptr(&win[0]), m * 8, s.foff + i64(pos) * 8) != m * 8 {
			return false
		}
		for j in 0 .. m {
			e := win[j]
			if e == 0 {
				return true
			}
			eh := sfw_h32(e)
			if eh > h32 {
				return true
			}
			if eh == h32 {
				got.add(int(e & 0xff))
			}
		}
		pos += u64(m)
	}
	return true
}

// sfp_order — the order of a level newly covered at stack index `i`: the
// midpoint of its nearest covered neighbours already in the table (below and
// above it in the stack), or past the largest order at the top; none when no
// gap is left (the table is then broken until its rebuild).
fn sfp_order(t &SfpTable, names []string, i int) ?u64 {
	mut lo := u64(0)
	mut hi := u64(0)
	mut has_hi := false
	for k := i - 1; k >= 0; k-- {
		if sl := t.slot_of[names[k]] {
			lo = t.sord[sl]
			break
		}
	}
	for k in i + 1 .. names.len {
		if sl := t.slot_of[names[k]] {
			hi = t.sord[sl]
			has_hi = true
			break
		}
	}
	if !has_hi {
		mut top := lo
		for o in t.sord {
			if o > top {
				top = o
			}
		}
		return top + sfp_gap
	}
	if hi <= lo || hi - lo < 2 {
		return none
	}
	return lo + (hi - lo) / 2
}

// sfp_view — a stack's map from the table's slots to its stack indexes; -1
// for a slot whose level left the stack (a merge of capped levels): a key
// that names one reads every covered level (the unfiltered walk). Their keys
// are counted (dead_keys) and past an eighth of the table the doubling job
// rebuilds it from the stack's capped levels.
struct PrecView {
mut:
	idx       []int
	dead_keys int
}

fn sfp_view(t &SfpTable, names []string, cov []bool) PrecView {
	mut v := PrecView{
		idx: []int{len: t.sname.len, init: -1}
	}
	mut at := map[string]int{}
	for k, nm in names {
		if k < cov.len && cov[k] {
			at[nm] = k
		}
	}
	for sl, nm in t.sname {
		if k := at[nm] {
			v.idx[sl] = k
		} else {
			v.dead_keys += t.scount[sl]
		}
	}
	return v
}

// PrecPlan — the covered levels one lookup reads: the stack indexes the
// table names, or every covered level (all: a broken table, a slot this
// stack's view predates, a slot whose level left).
struct PrecPlan {
mut:
	want []int
	all  bool
}

fn sfp_plan(t &SfpTable, v &PrecView, h u64) PrecPlan {
	mut p := PrecPlan{}
	if t.broken {
		p.all = true
		return p
	}
	mut sl := []int{cap: 4}
	if !t.slots(h, mut sl) {
		p.all = true
		return p
	}
	for s in sl {
		if s >= v.idx.len || v.idx[s] < 0 {
			p.all = true
			return p
		}
		p.want << v.idx[s]
	}
	return p
}

@[inline]
fn (p &PrecPlan) reads(i int) bool {
	return p.all || i in p.want
}

// sfp_next_order sets the order the level at stack index `i` takes when it is
// covered (the precise table only); a table with no gap left is broken.
fn sfp_next_order(mut f StackFilter, names []string, i int) {
	if f.pt == unsafe { nil } {
		return
	}
	mut pt := f.pt
	f.ord = sfp_order(pt, names, i) or {
		pt.broken = true
		u64(0)
	}
}

// sfp_rebuild_due — the doubling job rebuilds the table from the capped
// levels when it is broken, when the keys of slots whose level left pass an
// eighth of its keys, when its slots near their 255, or when it has grown
// past sfp_max_subs sub-tables (a table grown level by level, as the lineage
// at open: 7 sub-tables, 5.7 B a key on the 10 M kit, against 2.3 B a key
// built at once).
fn sfp_rebuild_due(t &SfpTable, v PrecView) bool {
	// P18X-REGROW: a stored table gains a sub-table at each image write (no
	// entry can move to another table without its key): its rebuild is in
	// memory, so it waits for more of them (sfs_max_subs; the read takes 64)
	return t.broken || v.dead_keys * 8 > t.nkeys || t.sname.len >= sfp_max_slots - 32 || t.subs.len > (if t.stored > 0 && sfs_switch() {
		sfs_max_subs
	} else {
		sfp_max_subs
	})
}

// sfp_plan_of — the refs stack's plan for `h` (counted as a stack filter probe)
fn (s &ColdStack) sfp_plan_of(h u64) PrecPlan {
	if s.stats != unsafe { nil } {
		mut st := s.stats
		st.sfilt_probes++
	}
	g_sfr_tab = 0
	return sfp_plan(s.sfilt.pt, &s.pv, h)
}

// counted for the CX_COLD_STATS exit line: the covered levels / segments the
// walks read (level-filter probes after the stack filter) and the precise
// tables' bytes
__global (
	g_sfp_count       bool
	g_sfp_level_reads u64
	g_sfp_bytes       u64
	g_fpin_probes     u64 // probes reaching a filter C1 pins (counted)
	g_sfp_key_scans   u64 // keys hashed from a level's records for a stack filter (P18X)
	g_sfp_bytes_max   u64 // the most precise-table bytes owned at once (P18X)
)

// sfp_count_scans — `n` keys read from a level's records to cover it
@[inline]
fn sfp_count_scans(n int) {
	stdatomic.add_u64(&g_sfp_key_scans, n)
}

@[inline]
fn sfp_count_read() {
	if g_sfp_count {
		stdatomic.add_u64(&g_sfp_level_reads, 1)
	}
}

// sfp_open_unpin — at the open's adopt (no stack a reader holds carries these
// images yet) the filters C1 pinned while the open read the levels (the
// lineage load asks each segment for heads) are let go for every level the
// precise table covers: they are never probed again (P8X (2))
fn sfp_open_unpin(ims []&ColdImage, cov []bool) {
	for i, im0 in ims {
		if i < cov.len && cov[i] && im0 != unsafe { nil } && im0.nopin {
			mut im := unsafe { im0 }
			im.fpin_release()
		}
	}
}
