@[has_globals]
module code

import os
import cx

// cx-core-code#309 piece 115 (direct_first): a join's direct table (FjDirect) made from the right
// side's key column itself when its integer keys are each held by one row and dense — no pair
// scattered, no partition's hash table built (its slots zero-filled), no walk of the slots. TPC-H
// q14's 200,000 part keys: the scatter, the partition builds and fj_direct's walks were 45 of the
// caller's 116 samples of q14 x20 (box-1-cea59, box-1 arm64), the probe they serve 11.
//
// A key's entry is (its row + 1) << 8 | 0: build 0, a uniq table (FjTab.uniq), whose slot's second
// word is the key's one row + 1 — the entry fj_direct writes for a uniq partition, so the probe
// answers every row the match it answered, in the same order.
//
// g_fj_direct_first counts the tables made so (fused_join_direct_first_test.v);
// fj_direct_first_env_off (CX_FUSED_JOIN_DIRECT_FIRST=0) and g_fj_direct_first_off (a test's): the
// partitions built and walked, as before (a measurement reads both).
__global g_fj_direct_first = u64(0)
__global g_fj_direct_first_off = false

const fj_direct_first_env_off = os.getenv('CX_FUSED_JOIN_DIRECT_FIRST') == '0'

// cx-core-code#270 (H2O j5, direct_first_big): fj_direct_first's bound is its entry's 24 bits (a
// row + 1 under 2^24), not fj_direct_max_keys — that bound sizes fj_direct's walk of the
// partitions' slots, which this table skips. j5's right side (1e7 rows of id3, each key held once)
// was over it: its pairs scattered, every partition's table built (16 bytes a slot, zero-filled:
// FjTab_grow_int's fill 1,759 of fj_build_int's 3,714 worker samples) and every probe key hashed
// (fj_probe 2,212 of 8,708; x86-pc270sp, box-d3). The table is at most four slots a key, four
// bytes a slot — less than the partitions' slots it replaces. The held entries are counted on the
// workers, a range of the table each, when the fill ran on them.
// fj_direct_first_big_env_off (CX_FUSED_JOIN_DIRECT_FIRST_BIG=0) and g_fj_direct_first_big_off (a
// test's): fj_direct_max_keys bounds it, as before (a measurement reads both).
__global g_fj_direct_first_big_off = false

const fj_direct_first_big_env_off = os.getenv('CX_FUSED_JOIN_DIRECT_FIRST_BIG') == '0'

// fj_first_held answers the entries of tab[lo .. hi) that are not 0.
@[direct_array_access]
fn fj_first_held(pt &u32, lo int, hi int) int {
	mut held := 0
	for i in lo .. hi {
		if unsafe { pt[i] } != 0 {
			held++
		}
	}
	return held
}

// fj_first_range answers the least and greatest key of chunks c_lo .. c_hi of the right side.
@[direct_array_access]
fn fj_first_range(lb &cx.ShapedRecordList, fb int, c_lo int, c_hi int) FjDirRange {
	mut r := FjDirRange{}
	mut lo := i64(max_i64)
	mut hi := i64(min_i64)
	for chi in c_lo .. c_hi {
		ch := lb.chunks[chi]
		c := ch.col(fb)
		nr := ch.rows
		if c.width() == 8 {
			p := &i64(c.values_ptr())
			for i in 0 .. nr {
				k := unsafe { p[i] }
				lo = if k < lo { k } else { lo }
				hi = if k > hi { k } else { hi }
			}
		} else if c.width() == 4 {
			p := &i32(c.values_ptr())
			for i in 0 .. nr {
				k := i64(unsafe { p[i] })
				lo = if k < lo { k } else { lo }
				hi = if k > hi { k } else { hi }
			}
		} else {
			for i in 0 .. nr {
				k := c.int_value(i)
				lo = if k < lo { k } else { lo }
				hi = if k > hi { k } else { hi }
			}
		}
	}
	r.lo = lo
	r.hi = hi
	return r
}

// fj_first_fill writes the entry of every row of chunks c_lo .. c_hi (row0 the first one's row):
// (row + 1) << 8 at its key's place. Two rows of one key write one entry (whichever lands is
// dropped: fj_direct_first then counts fewer entries than rows and builds the partitions).
@[direct_array_access]
fn fj_first_fill(lb &cx.ShapedRecordList, fb int, c_lo int, c_hi int, row0 int, lo i64, pt &u32) {
	mut row := row0
	for chi in c_lo .. c_hi {
		ch := lb.chunks[chi]
		c := ch.col(fb)
		nr := ch.rows
		if c.width() == 8 {
			p := &i64(c.values_ptr())
			for i in 0 .. nr {
				unsafe {
					pt[int(u64(p[i]) - u64(lo))] = u32(row + i + 1) << 8
				}
			}
		} else if c.width() == 4 {
			p := &i32(c.values_ptr())
			for i in 0 .. nr {
				unsafe {
					pt[int(u64(i64(p[i])) - u64(lo))] = u32(row + i + 1) << 8
				}
			}
		} else {
			for i in 0 .. nr {
				unsafe {
					pt[int(u64(c.int_value(i)) - u64(lo))] = u32(row + i + 1) << 8
				}
			}
		}
		row += nr
	}
}

// fj_direct_first answers the direct table of the right side's key column (build 0, uniq), or an
// empty one (n 0) when it is off, the keys are many, spread over more than four slots a key (as
// fj_direct), or a key is held by two rows.
fn fj_direct_first(lb &cx.ShapedRecordList, fb int) FjDirect {
	if fj_direct_off || fj_direct_first_env_off || g_fj_direct_first_off {
		return FjDirect{}
	}
	nk := lb.len()
	big := !fj_direct_first_big_env_off && !g_fj_direct_first_big_off
	if nk == 0 || (!big && nk > fj_direct_max_keys) || nk >= (1 << 24) - 1 {
		return FjDirect{}
	}
	nc := lb.chunks.len
	// many keys: the range and the fill on the workers, a run of chunks each (piece 112's floor;
	// g_fj_direct_par_min a test's)
	pmin := if g_fj_direct_par_min > 0 { g_fj_direct_par_min } else { fj_direct_par_min_keys }
	t := if nk < pmin { 1 } else { fused_workers(nc) }
	mut c0 := []int{cap: t + 1}
	mut r0 := []int{cap: t + 1}
	mut row := 0
	mut ci := 0
	for w in 0 .. t + 1 {
		hi := nc * w / t
		for ci < hi {
			row += lb.chunks[ci].rows
			ci++
		}
		c0 << hi
		r0 << row
	}
	mut lo := i64(max_i64)
	mut hi := i64(min_i64)
	if t > 1 {
		mut rs := []FjDirRange{len: t}
		pr := unsafe { &FjDirRange(rs.data) }
		fw_run(t, fn [lb, fb, c0, pr] (w int) {
			unsafe {
				pr[w] = fj_first_range(lb, fb, c0[w], c0[w + 1])
			}
		})
		for r in rs {
			lo = if r.lo < lo { r.lo } else { lo }
			hi = if r.hi > hi { r.hi } else { hi }
		}
	} else {
		r := fj_first_range(lb, fb, 0, nc)
		lo = r.lo
		hi = r.hi
	}
	span := u64(hi) - u64(lo)
	if span >= u64(4 * nk + 64) {
		return FjDirect{}
	}
	n := int(span) + 1
	mut tab := []u32{len: n}
	pt := unsafe { &u32(tab.data) }
	if t > 1 {
		fw_run(t, fn [lb, fb, c0, r0, lo, pt] (w int) {
			fj_first_fill(lb, fb, c0[w], c0[w + 1], r0[w], lo, pt)
		})
	} else {
		fj_first_fill(lb, fb, 0, nc, 0, lo, pt)
	}
	// every key held by one row: as many entries as rows (a key held twice wrote one entry twice)
	mut held := 0
	if t > 1 {
		mut hs := []int{len: t}
		ph := unsafe { &int(hs.data) }
		fw_run(t, fn [pt, n, t, ph] (w int) {
			unsafe {
				ph[w] = fj_first_held(pt, int(i64(n) * w / t), int(i64(n) * (w + 1) / t))
			}
		})
		for h in hs {
			held += h
		}
	} else {
		held = fj_first_held(pt, 0, n)
	}
	if held != nk {
		return FjDirect{}
	}
	return FjDirect{
		lo:  lo
		n:   n
		tab: tab
	}
}
