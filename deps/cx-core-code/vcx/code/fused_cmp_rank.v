@[has_globals]
module code

import cx
import os

// fused_cmp_rank.v — cx-core-code#309: a selection's comparison of two text fields of the row,
// each a dictionary column (TPC-H q04's and q21's [where [< $l.l_commitdate $l.l_receiptdate]]),
// judged on the dictionaries' entries read once as fixed keys: an entry of at most sixteen bytes
// is its bytes as two big-endian words (zero-filled) and its length, and two such keys order as
// sf_cmp_text orders the texts — the first differing byte decides, a text that is the other's
// start comes first. A row is then its two indices and one comparison of keys — fl_cmp_keeps read
// both texts through the dictionaries and compared their bytes a row, and fl_vec made every
// dictionary entry's node a chunk for a comparison that reads none (q04 at SF1 on box-p: 57 + 25
// of the workers' 138 ms). (The first cut ordered the entries into ranks with a sort a chunk:
// 1.5 ms a comparison and chunk, q12 13.5 -> 30.4 ms in cell box-p-cea22 — no sort is made now.)

// g_fcr_chunks counts the chunk comparisons judged by key (fused_cmp_rank_test.v). fcr_env_off
// (CX_FUSED_CMP_RANK=0) and g_fcr_off (a test's): every comparison is fl_cmp_keeps's, as before (a
// measurement reads both).
__global g_fcr_chunks = u64(0)
__global g_fcr_off = false

const fcr_env_off = os.getenv('CX_FUSED_CMP_RANK') == '0'

// g_fcr_ranked counts the chunk comparisons judged on the entries' joint ranks (fcr_rank_fill;
// fused_cmp_ranks_test.v). fcr_rank_env_off (CX_FUSED_CMP_RANKS=0) and g_fcr_rank_off (a test's):
// on the keys, a comparison of two keys a row, as before (cx-core-code#309; a measurement reads both).
__global g_fcr_ranked = u64(0)
__global g_fcr_rank_off = false

const fcr_rank_env_off = os.getenv('CX_FUSED_CMP_RANKS') == '0'

// FcrKey is one dictionary entry as a key: its first eight bytes and its next eight, each a
// big-endian word zero-filled past the text's end, and its length.
struct FcrKey {
	hi u64
	lo u64
	n  int
}

// FcrRank is one comparison's keys in a worker: `ka[x]` entry x of dictionary `da` (the first
// operand's column's), `kb` of `db` — kept from chunk to chunk while the chunks' columns share
// their dictionaries (a loaded list's do). `long`: an entry is past sixteen bytes (no keys).
@[heap]
struct FcrRank {
mut:
	da   voidptr
	db   voidptr
	ka   []FcrKey
	kb   []FcrKey
	long bool
	// ra[x] / rb[y]: entry x of `da` / y of `db` as its rank among both dictionaries' entries in
	// fcr_order (equal texts one rank), made once (fcr_rank_fill) — a row's order is its two ranks'
	ra     []u32
	rb     []u32
	ranked bool
}

// FcrKx is one dictionary entry's key with its index and its side (0: `da`, 1: `db`), sorted by key.
struct FcrKx {
	k    FcrKey
	ix   int
	side int
}

fn fcr_kx_cmp(a &FcrKx, b &FcrKx) int {
	return fcr_order(&a.k, &b.k)
}

// fcr_rank_fill ranks `rk`'s entries in the two dictionaries' joint order: their keys sorted
// together (one sort of both dictionaries' entries, a few thousand for TPC-H's dates), a rank
// that rises at each key that differs from the one before it — so two entries' ranks order as
// fcr_order orders their keys, and equal texts share one rank.
fn fcr_rank_fill(mut rk FcrRank) {
	same := rk.da == rk.db
	mut all := []FcrKx{cap: rk.ka.len + if same { 0 } else { rk.kb.len }}
	for x, k in rk.ka {
		all << FcrKx{
			k:  k
			ix: x
		}
	}
	if !same {
		for y, k in rk.kb {
			all << FcrKx{
				k:    k
				ix:   y
				side: 1
			}
		}
	}
	all.sort_with_compare(fcr_kx_cmp)
	rk.ra = []u32{len: rk.ka.len}
	rk.rb = if same { rk.ra } else { []u32{len: rk.kb.len} }
	mut r := u32(0)
	for j, e in all {
		if j > 0 && fcr_order(&all[j - 1].k, &e.k) != 0 {
			r++
		}
		if e.side == 0 {
			rk.ra[e.ix] = r
		} else {
			rk.rb[e.ix] = r
		}
	}
	if same {
		rk.rb = rk.ra
	}
	rk.ranked = true
}

// fcr_lead answers how many of the first comparisons of `cmps` compare two plain fields of the
// row — the ones fcr_keep may judge, in their written order, before the others see the rows they
// keep (a later comparison never reads a row an earlier one dropped, as the row loop's break) —
// or 0 with the switch off.
fn fcr_lead(cmps []FlCmp) int {
	if fcr_env_off || g_fcr_off {
		return 0
	}
	mut n := 0
	for c in cmps {
		if c.pres || c.a.is_c || c.b.is_c || !c.a.e.is_field() || !c.b.e.is_field() {
			break
		}
		n++
	}
	return n
}

// fcr_dict answers column `c`'s dictionary when the column is one fl_vec reads as a text through
// a dictionary with every cell a value (valid, present), or none.
@[inline]
fn fcr_dict(c &cx.Column) ?&cx.Column {
	if c.kind() != .dict || c.scalar_type() != .string_type || !c.all_valid()
		|| c.absent_count() != 0 || isnil(c.values_ptr()) {
		return none
	}
	return c.dictionary()
}

// fcr_keys answers the keys of dictionary `d`'s entries, or none when one is past sixteen bytes.
fn fcr_keys(d &cx.Column) ?[]FcrKey {
	n := d.len()
	mut ks := []FcrKey{cap: n}
	for x in 0 .. n {
		s := d.text_at(x)
		if s.len > 16 {
			return none
		}
		mut hi := u64(0)
		mut lo := u64(0)
		for j in 0 .. 8 {
			mut b := u64(0)
			if j < s.len {
				b = u64(unsafe { s.str[j] })
			}
			hi = (hi << 8) | b
		}
		for j in 8 .. 16 {
			mut b := u64(0)
			if j < s.len {
				b = u64(unsafe { s.str[j] })
			}
			lo = (lo << 8) | b
		}
		ks << FcrKey{
			hi: hi
			lo: lo
			n:  s.len
		}
	}
	return ks
}

// fcr_fill fills `rk` for dictionaries `da` and `db`.
fn fcr_fill(mut rk FcrRank, da &cx.Column, db &cx.Column) {
	rk.da = voidptr(da)
	rk.db = voidptr(db)
	rk.long = false
	rk.ranked = false
	rk.ka = fcr_keys(da) or {
		rk.long = true
		[]FcrKey{}
	}
	if rk.long {
		rk.kb = []FcrKey{}
		return
	}
	if voidptr(da) == voidptr(db) {
		rk.kb = rk.ka
		return
	}
	rk.kb = fcr_keys(db) or {
		rk.long = true
		[]FcrKey{}
	}
}

// fcr_code is row i's dictionary index in the values `p` of width `w` (cx.Column.dict_index).
@[inline]
fn fcr_code(p voidptr, w int, i int) int {
	return match w {
		1 { int(unsafe { &u8(p)[i] }) }
		2 { int(unsafe { &u16(p)[i] }) }
		else { int(unsafe { &u32(p)[i] }) }
	}
}

// fcr_order is sf_cmp_text of the two keys' texts: -1, 0 or 1.
@[inline]
fn fcr_order(a &FcrKey, b &FcrKey) int {
	if a.hi != b.hi {
		return if a.hi < b.hi { -1 } else { 1 }
	}
	if a.lo != b.lo {
		return if a.lo < b.lo { -1 } else { 1 }
	}
	return int(a.n > b.n) - int(a.n < b.n)
}

// fcr_keep narrows the rows ps[0 .. n) of chunk `ch` to those comparison `c` keeps (two plain
// fields, fcr_lead) and answers their count — or -1, nothing written, when a column is not a
// dictionary's texts or an entry is past sixteen bytes (fl_cmp_keeps judges the chunk then).
// Every row is decided: both cells are texts.
fn fcr_keep(ch &cx.Chunk, c &FlCmp, rkp &FcrRank, ps &int, n int) int {
	ca := ch.col(c.a.e.field)
	cb := ch.col(c.b.e.field)
	da := fcr_dict(ca) or { return -1 }
	db := fcr_dict(cb) or { return -1 }
	mut rk := unsafe { rkp }
	if rk.da != voidptr(da) || rk.db != voidptr(db)
		|| (!rk.long && (rk.ka.len != da.len() || rk.kb.len != db.len())) {
		fcr_fill(mut rk, da, db)
	}
	if rk.long {
		return -1
	}
	// the kept mark of each order: the first text below, equal, above the second
	mut k3 := [3]int{}
	for r in 0 .. 3 {
		k3[r] = if sf_holds(c.op, r - 1) != c.neg { 1 } else { 0 }
	}
	pa := ca.values_ptr()
	pb := cb.values_ptr()
	wa := ca.width()
	wb := cb.width()
	ka := unsafe { &FcrKey(rk.ka.data) }
	kb := unsafe { &FcrKey(rk.kb.data) }
	mut w := 0
	// cx-core-code#309: each side's entry as its joint rank (fcr_rank_fill), the order the ranks'
	// difference's sign — no branch a row. The ranks are made once while the chunks share their
	// dictionaries, and only when their sort is small beside the rows this chunk judges (the first
	// cut's sort a chunk read q12 13.5 -> 30.4 ms; a list whose chunks hold dictionaries of their
	// own keeps the keys' comparison)
	if !fcr_rank_env_off && !g_fcr_rank_off && (rk.ranked || (rk.ka.len + rk.kb.len) * 4 <= n) {
		if !rk.ranked {
			fcr_rank_fill(mut rk)
		}
		ra := unsafe { &u32(rk.ra.data) }
		rb := unsafe { &u32(rk.rb.data) }
		if wa == 2 && wb == 2 {
			xa := unsafe { &u16(pa) }
			xb := unsafe { &u16(pb) }
			for t in 0 .. n {
				unsafe {
					i := ps[t]
					ps[w] = i
					x := ra[xa[i]]
					y := rb[xb[i]]
					w += k3[1 + int(x > y) - int(x < y)]
				}
			}
		} else {
			for t in 0 .. n {
				unsafe {
					i := ps[t]
					ps[w] = i
					x := ra[fcr_code(pa, wa, i)]
					y := rb[fcr_code(pb, wb, i)]
					w += k3[1 + int(x > y) - int(x < y)]
				}
			}
		}
		g_fcr_ranked++
		g_fcr_chunks++
		return w
	}
	if wa == 2 && wb == 2 {
		xa := unsafe { &u16(pa) }
		xb := unsafe { &u16(pb) }
		for t in 0 .. n {
			unsafe {
				i := ps[t]
				ps[w] = i
				w += k3[1 + fcr_order(&ka[xa[i]], &kb[xb[i]])]
			}
		}
	} else {
		for t in 0 .. n {
			unsafe {
				i := ps[t]
				ps[w] = i
				w += k3[1 + fcr_order(&ka[fcr_code(pa, wa, i)], &kb[fcr_code(pb, wb, i)])]
			}
		}
	}
	g_fcr_chunks++
	return w
}
