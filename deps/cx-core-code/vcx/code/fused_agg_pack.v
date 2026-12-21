module code

import cx

// A tuple key whose parts' codes fit one machine word together — each part's code width read
// from its values (a text part: its interned codes; a dictionary part: the dictionary's length;
// an int part: its least and greatest value), the widths summing to 63 bits or fewer — is keyed
// by ONE packed code (cx-private#1957, H2O q10: six parts, 1e7 groups): the group tables hold one
// i64 a group instead of six, a probe compares one code, and the hash reads one (fa_codes,
// fa_part_fold, FaTable with k = 1). The answers read the keys from each group's first row as
// before, so nothing is unpacked and no answer changes.

// fa_bits is the width of codes 0 .. n-1 (n >= 1).
fn fa_bits(n i64) int {
	mut w := 0
	for (i64(1) << u64(w)) < n {
		w++
	}
	return w
}

// FaIntRange is the least and greatest value of an int part over a range of chunks.
struct FaIntRange {
	lo i64
	hi i64
}

// fa_int_range is the least and greatest value of int field f over chunks [c_lo, c_hi).
fn fa_int_range(l &cx.ShapedRecordList, f int, c_lo int, c_hi int) FaIntRange {
	mut lo := i64(0)
	mut hi := i64(0)
	mut first := true
	for chi in c_lo .. c_hi {
		c := l.chunks[chi].col(f)
		for i in 0 .. l.chunks[chi].rows {
			v := c.int_value(i)
			if first {
				lo = v
				hi = v
				first = false
			} else if v < lo {
				lo = v
			} else if v > hi {
				hi = v
			}
		}
	}
	return FaIntRange{lo, hi}
}

// fa_u32_max is the greatest of codes [lo, hi).
fn fa_u32_max(codes []u32, lo int, hi int) u32 {
	pc := unsafe { &u32(codes.data) }
	mut m := u32(0)
	for i in lo .. hi {
		v := unsafe { pc[i] }
		if v > m {
			m = v
		}
	}
	return m
}

// fa_pack_plan decides whether the key's parts pack into one code (fp.pack) and sets each part's
// shift and base; the text parts are interned already (fa_intern).
fn fa_pack_plan(l &cx.ShapedRecordList, mut fp FaPlan, t int) {
	fa_pack_plan_k(l, mut fp, t, 2)
}

// fa_pack_plan_k is fa_pack_plan for a key of at least `min_k` parts: 1 lets one int part take a
// code (its value less its least value, fused_int_runs_test.v) for the run route.
fn fa_pack_plan_k(l &cx.ShapedRecordList, mut fp FaPlan, t int, min_k int) {
	k := fp.parts.len
	if k < min_k {
		return
	}
	nch := l.chunks.len
	n := l.len()
	mut widths := []int{len: k}
	mut bases := []i64{len: k}
	for x, f in fp.parts {
		if fp.ktext[x] {
			if fp.tcodes[x].len < n {
				return
			}
			mut m := u32(0)
			if t <= 1 || n < 65536 {
				m = fa_u32_max(fp.tcodes[x], 0, n)
			} else {
				mut ms := []u32{len: t}
				tc := fp.tcodes[x]
				fw_run_pass(t, fn [tc, n, t, mut ms] (w int) {
					ms[w] = fa_u32_max(tc, n * w / t, n * (w + 1) / t)
				})
				for v in ms {
					if v > m {
						m = v
					}
				}
			}
			widths[x] = fa_bits(i64(m) + 1)
		} else if fp.kdict[x] {
			// the chunks' dictionaries are prefixes of one another (fa_plan): the longest is the range
			mut m := 0
			for chi in 0 .. nch {
				d := l.chunks[chi].col(f).dictionary() or { return }
				if d.len() > m {
					m = d.len()
				}
			}
			widths[x] = fa_bits(i64(m))
		} else {
			mut lo := i64(0)
			mut hi := i64(0)
			if t <= 1 || nch < 2 {
				r0 := fa_int_range(l, f, 0, nch)
				lo = r0.lo
				hi = r0.hi
			} else {
				tw := if t < nch { t } else { nch }
				mut irs := []FaIntRange{len: tw}
				fw_run_pass(tw, fn [l, f, nch, tw, mut irs] (w int) {
					irs[w] = fa_int_range(l, f, nch * w / tw, nch * (w + 1) / tw)
				})
				mut first := true
				for r in irs {
					a := r.lo
					b := r.hi
					if first {
						lo = a
						hi = b
						first = false
					} else {
						if a < lo {
							lo = a
						}
						if b > hi {
							hi = b
						}
					}
				}
			}
			if hi - lo < 0 || hi - lo > (i64(1) << 62) {
				return
			}
			bases[x] = lo
			widths[x] = fa_bits(hi - lo + 1)
		}
	}
	mut total := 0
	for w in widths {
		total += w
	}
	if total > 63 {
		return
	}
	fp.pack = true
	fp.pbits = total
	fp.pbase = bases
	fp.pshift = []int{len: k}
	mut at := 0
	for x in 0 .. k {
		fp.pshift[x] = at
		at += widths[x]
	}
	if k > 1 {
		g_fa_packed_key_runs++
	}
}

// kk is the codes a key takes in the group tables: one when packed, else one per part.
@[inline]
fn (fp &FaPlan) kk() int {
	return if fp.pack { 1 } else { fp.parts.len }
}

// fa_pack_codes writes chunk `ch`'s packed key codes, one per row, into `codes`.
fn fa_pack_codes(ch &cx.Chunk, fp &FaPlan, row0 int, mut codes []i64) {
	rows := ch.rows
	pc := unsafe { &i64(codes.data) }
	for x, f in fp.parts {
		sh := u64(fp.pshift[x])
		if fp.ktext[x] {
			tc := unsafe { &u32(fp.tcodes[x].data) }
			for i in 0 .. rows {
				v := i64(unsafe { tc[row0 + i] }) << sh
				unsafe {
					pc[i] = if x == 0 { v } else { pc[i] | v }
				}
			}
			continue
		}
		c := ch.col(f)
		if fp.kdict[x] {
			for i in 0 .. rows {
				v := i64(c.dict_index(i)) << sh
				unsafe {
					pc[i] = if x == 0 { v } else { pc[i] | v }
				}
			}
		} else {
			base := fp.pbase[x]
			for i in 0 .. rows {
				v := (c.int_value(i) - base) << sh
				unsafe {
					pc[i] = if x == 0 { v } else { pc[i] | v }
				}
			}
		}
	}
}

// fa_code_hash is a packed code's 32-bit hash: its partition is the hash mod the worker count,
// its slot fa_slot of it (a second mix, so the partition's bits do not fix the slot).
@[inline]
fn fa_code_hash(c i64) u32 {
	mut h := u64(c) * 0xBF58476D1CE4E5B9
	h ^= h >> 31
	h *= 0x94D049BB133111EB
	return u32(h >> 32)
}

// fa_prun_count counts the rows of chunks [c_lo, c_hi) per hash partition of their packed code
// (the packed key's fa_irun_count).
fn fa_prun_count(l &cx.ShapedRecordList, fp &FaPlan, c_lo int, c_hi int, np int) []int {
	mut cnt := []int{len: np}
	pc := unsafe { &int(cnt.data) }
	unp := u32(np)
	mut codes := []i64{len: cx.chunk_rows_max}
	pcd := unsafe { &i64(codes.data) }
	for chi in c_lo .. c_hi {
		ch := l.chunks[chi]
		fa_pack_codes(ch, fp, l.starts[chi], mut codes)
		for i in 0 .. ch.rows {
			unsafe {
				pc[fa_code_hash(pcd[i]) % unp]++
			}
		}
	}
	return cnt
}
