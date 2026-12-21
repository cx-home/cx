@[has_globals]
module code

import cx
import os

// fused_join_sums.v — cx-core-code#270 (H2O join j1 / j2): the count of a join's matches and each kept
// float field's sum over them, answered from the probe with no match pairs and no gathered column.
// The phase split of j1 (perf-core270/fj-phases, box-d3: 56.6 ms = probe 21.5 + gather 26.6 +
// readers ~8) put the time in making the 9.1 million matches' pairs and columns its readers only
// count and sum.
//
// fj_probe_sums takes a join on integer keys whose right side's keys are unique and fit a direct
// table (FjDirect, every partition uniq), a left key column of integers (1, 2, 4 or 8 bytes, read in place), and one to
// four float fields (FjOut, left or right) whose every cell is valid. Pass 1 counts each left chunk's
// matches on the workers; pass 2 adds the fields' cells block by block — the matches in their order
// cut at every 65,536th (RULING SUM-270 (a), sum_blocks.v), each block from 0.0 on one worker (its
// first match found from the chunks' counts), the blocks' sums then added in order from 0.0: what
// sum_column_of answers over the gathered list, whose chunks are those blocks. Anything else: none.
//
// A text key (H2O j4, cx-core-code#270 design slice 3) takes the same path when the left side's key
// column reads one dictionary: fj_sums_dict_direct resolves each dictionary entry against the build
// side once into a direct table by the entry's index, and the probe reads each row's index in place.

// FjProbeSums is fj_probe_sums' answer: the matches and each field's sum, in the order of the outs.
struct FjProbeSums {
	n    int
	sums []f64
}

const fj_sums_fields_max = 4

// fj_sums_step: pass 1 counts each left chunk's matches by steps of this many rows, so pass 2's block
// starts reading at the step that holds its first match, not at its chunk's start.
const fj_sums_step = 4096

// g_fj_sums_skip_max: the most left rows any block of the last fj_probe_sums read before its first
// match (a test's read; at most fj_sums_step).
__global g_fj_sums_skip_max = 0

// g_fj_sums_dict counts the joins fj_probe_sums_of answered on a text key whose left side reads one
// dictionary (cx-core-code#270 design slice 3; fused_join_sums_dict_test.v).
__global g_fj_sums_dict = u64(0)

// J1 one-pass (cx-core-code#339 P10, design-core339b LEVERS): at one worker pass 1 (the counts) and
// pass 2 (the blocks' sums) are one walk of the left rows — count and add, a block cut at every
// 65,536th match: the same blocks, from 0.0, in the same order, so the same bits. g_fj_onepass counts
// the joins summed so; CX_FJ_ONEPASS=0 or g_fj_onepass_off (a test's): the two passes, as before.
const fj_onepass_env = os.getenv('CX_FJ_ONEPASS') != '0'

__global g_fj_onepass = u64(0)
__global g_fj_onepass_off = false

fn fj_probe_sums(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int, outs []FjOut) ?FjProbeSums {
	return fj_probe_sums_of(la, fa, lb, fb, kind, outs, false)
}

// fj_probe_sums_of is fj_probe_sums; with `left` (a :left join: sj_sum_probe) the answer is every left
// row — the matches in left order, then the rows with none (similar.md §5.1) — so n is the left side's
// rows (its keys' one match each at most: the build is uniq), a right field's sum is the matches' (its
// unmatched cells absent), and a left field's sum adds the matches, then the unmatched rows, in the
// blocks of that one order: the block the matches end in goes on with the first unmatched rows
// (pass 3, fj_sums_lone_block).
fn fj_probe_sums_of(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int, kind int, outs []FjOut, left bool) ?FjProbeSums {
	if (kind != 1 && kind != 2) || outs.len == 0 || outs.len > fj_sums_fields_max || la.chunks.len == 0
		|| lb.chunks.len == 0 {
		return none
	}
	for o in outs {
		l := if o.side == 0 { la } else { lb }
		for ch in l.chunks {
			c := ch.col(o.field)
			if c.kind() != .float64 || !c.all_valid() || isnil(c.values_ptr()) {
				return none
			}
		}
	}
	mut dir := FjDirect{}
	if kind == 2 {
		dir = fj_sums_dict_direct(la, fa, lb, fb) or { return none }
	} else {
		for ch in la.chunks {
			kc := ch.col(fa)
			w := kc.width()
			if kc.kind() != .integer || (w != 1 && w != 2 && w != 4 && w != 8)
				|| (ch.rows > 0 && isnil(kc.values_ptr())) {
				return none
			}
		}
		builds, d1 := fj_builds_of(lb, fb, kind)
		if d1.n == 0 {
			return none
		}
		for b in builds {
			if !b.uniq {
				return none
			}
		}
		dir = d1
	}
	// the right side's fields flat by row (the direct table's entry is the right row)
	nr := lb.len()
	mut rflat := [][]f64{len: outs.len}
	for f, o in outs {
		if o.side != 1 {
			continue
		}
		mut v := []f64{cap: nr}
		for ch in lb.chunks {
			pv := unsafe { &f64(ch.col(o.field).values_ptr()) }
			for i in 0 .. ch.rows {
				v << unsafe { pv[i] }
			}
		}
		rflat[f] = v
	}
	// pass 1: each left chunk's matches, by steps of fj_sums_step rows (chunk k's steps at sc[sp[k]..])
	nch := la.chunks.len
	mut cnt := []int{len: nch}
	mut sp := []int{len: nch + 1}
	for k in 0 .. nch {
		sp[k + 1] = sp[k] + (la.chunks[k].rows + fj_sums_step - 1) / fj_sums_step
	}
	mut sc := []int{len: sp[nch]}
	pc := unsafe { &int(cnt.data) }
	psc := unsafe { &int(sc.data) }
	dp := &dir
	t1 := fused_workers(nch)
	nf := outs.len
	// J1: one worker (fused_workers of any count is 1) — the counts and the blocks' sums in one walk
	one := t1 == 1 && fused_workers(max_i32) == 1 && fj_onepass_env && !g_fj_onepass_off
	mut bs := []f64{}
	if one {
		bs = fj_sums_onepass(la, fa, dp, sp, pc, psc, outs, rflat)
		g_fj_onepass++
	} else {
		fw_run(t1, fn [la, fa, nch, t1, pc, psc, sp, dp] (w int) {
			for k := w; k < nch; k += t1 {
				ch := la.chunks[k]
				unsafe {
					pc[k] = fj_sums_count(ch.col(fa), ch.rows, dp, &psc[sp[k]])
				}
			}
		})
	}
	mut pre := []int{len: nch + 1}
	for k in 0 .. nch {
		pre[k + 1] = pre[k] + cnt[k]
	}
	n := pre[nch]
	if n == 0 {
		return FjProbeSums{
			n:    0
			sums: []f64{len: nf}
		}
	}
	// pass 2: each block's sums, field by field (bs[b * nf + f])
	nblk := (n + sum_block_rows - 1) / sum_block_rows
	if one {
		// the one walk cut its blocks itself: no block searched for its first match
		g_fj_sums_skip_max = 0
	} else {
		bs = []f64{len: nblk * nf}
		pbs := unsafe { &f64(bs.data) }
		mut skr := []int{len: nblk}
		pskr := unsafe { &int(skr.data) }
		t2 := fused_workers(nblk)
		fw_run(t2, fn [la, fa, dp, pre, sp, sc, n, nblk, t2, outs, rflat, pbs, pskr] (w int) {
			for b := w; b < nblk; b += t2 {
				unsafe {
					pskr[b] = fj_sums_block(la, fa, dp, pre, sp, sc, n, b, outs, rflat, pbs)
				}
			}
		})
		mut skm := 0
		for r in skr {
			if r > skm {
				skm = r
			}
		}
		g_fj_sums_skip_max = skm
	}
	nl := la.len()
	mut ub := []f64{}
	mut fu := nblk
	if left && nl > n && outs.any(it.side == 0) {
		// pass 3: the unmatched rows' left fields, item n onward of the answer's order — block fu
		// (the matches' last when they end inside it) starts from the matches' partial sum
		fu = n / sum_block_rows
		nbl := (nl + sum_block_rows - 1) / sum_block_rows
		ub = []f64{len: nbl * nf}
		for f in 0 .. nf {
			if fu < nblk {
				ub[fu * nf + f] = bs[fu * nf + f]
			}
		}
		// ups[j]: the rows with no match before global step j (chunk k's steps sp[k] .. sp[k + 1])
		mut ups := []int{len: sp[nch] + 1}
		for k in 0 .. nch {
			rows := la.chunks[k].rows
			for j in sp[k] .. sp[k + 1] {
				r0 := (j - sp[k]) * fj_sums_step
				r1 := if r0 + fj_sums_step < rows { r0 + fj_sums_step } else { rows }
				ups[j + 1] = ups[j] + (r1 - r0) - sc[j]
			}
		}
		pu := unsafe { &f64(ub.data) }
		t3 := fused_workers(nbl - fu)
		fw_run(t3, fn [la, fa, dp, sp, ups, n, nl, fu, nbl, t3, outs, pu] (w int) {
			for b := fu + w; b < nbl; b += t3 {
				fj_sums_lone_block(la, fa, dp, sp, ups, n, nl, b, outs, pu)
			}
		})
	}
	mut sums := []f64{len: nf}
	for f in 0 .. nf {
		mut total := 0.0
		if outs[f].side == 0 && ub.len > 0 {
			for b in 0 .. fu {
				total += bs[b * nf + f]
			}
			for b in fu .. ub.len / nf {
				total += ub[b * nf + f]
			}
		} else {
			for b in 0 .. nblk {
				total += bs[b * nf + f]
			}
		}
		sums[f] = total
	}
	if kind == 2 {
		g_fj_sums_dict++
	}
	return FjProbeSums{
		n:    if left { nl } else { n }
		sums: sums
	}
}

// fj_sums_dict_direct is a text key's direct table for fj_probe_sums_of (cx-core-code#270 design
// slice 3, H2O j4): when every left chunk's key column is a dict column of one dictionary (each
// chunk's view a prefix of the longest, every cell valid, indices of 1, 2 or 4 bytes), each dictionary entry is resolved
// against the build side once — the right row holding that text, or none — into a table by the
// entry's index (lo 0, n the dictionary's length, an entry the right row + 1 above 8 bits as
// FjDirect's), so the probe reads each row's index where it lies (fj_key_at at the negated width)
// as the integer path reads a key. None when the left side reads no single dictionary, a right key
// is held by more than one row, or the right side's rows do not fit an entry.
fn fj_sums_dict_direct(la &cx.ShapedRecordList, fa int, lb &cx.ShapedRecordList, fb int) ?FjDirect {
	// each sealed chunk reads a view of its list's dictionary (its first entries as they stood at the
	// seal; a grow moves the builder to a new buffer): the longest view is the dictionary, and every
	// other view must be a prefix of it — checked entry by entry once per buffer
	mut views := []&cx.Column{}
	mut dict := &cx.Column(unsafe { nil })
	for ch in la.chunks {
		kc := ch.col(fa)
		w := kc.width()
		if kc.kind() != .dict || (w != 1 && w != 2 && w != 4) || !kc.all_valid()
			|| kc.absent_count() != 0 || (ch.rows > 0 && isnil(kc.values_ptr())) {
			return none
		}
		d := kc.dictionary() or { return none }
		if isnil(dict) || d.len() > dict.len() {
			dict = d
		}
		if !views.any(it.values_ptr() == d.values_ptr() && it.len() >= d.len()) {
			views << d
		}
	}
	if isnil(dict) || dict.len() == 0 || lb.len() >= (1 << 24) - 1 {
		return none
	}
	for v in views {
		if v.values_ptr() == dict.values_ptr() {
			continue
		}
		for ix in 0 .. v.len() {
			if v.text_at(ix) != dict.text_at(ix) {
				return none
			}
		}
	}
	builds, _ := fj_builds_of(lb, fb, 2)
	for b in builds {
		for x in 0 .. b.off.len - 1 {
			if b.off[x + 1] - b.off[x] != 1 {
				return none
			}
		}
	}
	np := builds.len
	nd := dict.len()
	mut tab := []u32{len: nd}
	for ix in 0 .. nd {
		k := dict.text_at(ix)
		pw := if np > 1 { fj_part_text(k, np) } else { 0 }
		fx := builds[pw].find_text(k)
		if fx >= 0 {
			tab[ix] = u32(builds[pw].rows[builds[pw].off[fx]] + 1) << 8
		}
	}
	return FjDirect{
		lo:  0
		n:   nd
		tab: tab
	}
}

// fj_sums_lone_block adds the left fields of block b's unmatched rows (answer items b * 65,536 .. up
// to nl, the unmatched rows being items n onward, in left order) into pu[b * outs.len + f], from
// what it holds (the matches' partial sum in the block they end in, else 0.0): its first unmatched
// row found from the steps' unmatched prefix `ups`.
@[direct_array_access]
fn fj_sums_lone_block(la &cx.ShapedRecordList, fa int, dir &FjDirect, sp []int, ups []int, n int, nl int, b int, outs []FjOut, pu &f64) {
	g0 := if b * sum_block_rows > n { b * sum_block_rows } else { n }
	g1 := if (b + 1) * sum_block_rows < nl { (b + 1) * sum_block_rows } else { nl }
	u0 := g0 - n
	mut need := g1 - g0
	if need <= 0 {
		return
	}
	// the step holding unmatched row u0: the last j with ups[j] <= u0 (then u0 < ups[j + 1])
	mut lo := 0
	mut hi := ups.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if ups[mid] <= u0 {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	j := lo
	mut c := 0
	for sp[c + 1] <= j {
		c++
	}
	mut i0 := (j - sp[c]) * fj_sums_step
	mut skip := u0 - ups[j]
	nf := outs.len
	lo_k := u64(dir.lo)
	dn := u64(dir.n)
	mut acc := [fj_sums_fields_max]f64{}
	for f in 0 .. nf {
		acc[f] = unsafe { pu[b * nf + f] }
	}
	mut lp := unsafe { [fj_sums_fields_max]voidptr{} }
	unsafe {
		tab := &u32(dir.tab.data)
		for need > 0 && c < la.chunks.len {
			ch := la.chunks[c]
			kc := ch.col(fa)
			for f in 0 .. nf {
				if outs[f].side == 0 {
					lp[f] = ch.col(outs[f].field).values_ptr()
				}
			}
			kw := fj_key_width(kc)
			kp := kc.values_ptr()
			for i in i0 .. ch.rows {
				dk := u64(fj_key_at(kp, kw, i)) - lo_k
				if dk < dn && tab[dk] != 0 {
					continue
				}
				if skip > 0 {
					skip--
					continue
				}
				for f in 0 .. nf {
					if outs[f].side == 0 {
						acc[f] += (&f64(lp[f]))[i]
					}
				}
				need--
				if need == 0 {
					break
				}
			}
			c++
			i0 = 0
		}
		for f in 0 .. nf {
			pu[b * nf + f] = acc[f]
		}
	}
}

// fj_key_at reads row i of an integer column's values `p` of width `w` (1, 2, 4 or 8 bytes, signed:
// cx.Column's int_at, read in place); a negative width -1, -2 or -4 reads a dict column's index of
// that many bytes, unsigned (cx.Column's idx_at) — fj_key_width.
@[inline]
fn fj_key_at(p voidptr, w int, i int) i64 {
	return unsafe {
		match w {
			8 { (&i64(p))[i] }
			4 { i64((&i32(p))[i]) }
			2 { i64((&i16(p))[i]) }
			-1 { i64((&u8(p))[i]) }
			-2 { i64((&u16(p))[i]) }
			-4 { i64((&u32(p))[i]) }
			else { i64((&i8(p))[i]) }
		}
	}
}

// fj_key_width is the width fj_key_at reads a left key column at: an integer's, or a dict column's
// index width negated.
@[inline]
fn fj_key_width(c &cx.Column) int {
	return if c.kind() == .dict { -c.width() } else { c.width() }
}

// fj_sums_count counts a left chunk's rows whose key the direct table holds (the keys read in place
// at their width, as int_value reads them), each step of fj_sums_step rows' count into steps[j].
@[direct_array_access]
fn fj_sums_count(c &cx.Column, rows int, dir &FjDirect, steps &int) int {
	lo := u64(dir.lo)
	dn := u64(dir.n)
	w := fj_key_width(c)
	p := c.values_ptr()
	mut n := 0
	unsafe {
		tab := &u32(dir.tab.data)
		mut j := 0
		for i0 := 0; i0 < rows; i0 += fj_sums_step {
			i1 := if i0 + fj_sums_step < rows { i0 + fj_sums_step } else { rows }
			mut m := 0
			if w == 8 {
				pv := &i64(p)
				for i in i0 .. i1 {
					dk := u64(pv[i]) - lo
					if dk < dn && tab[dk] != 0 {
						m++
					}
				}
			} else {
				for i in i0 .. i1 {
					dk := u64(fj_key_at(p, w, i)) - lo
					if dk < dn && tab[dk] != 0 {
						m++
					}
				}
			}
			steps[j] = m
			j++
			n += m
		}
	}
	return n
}

// fj_sums_onepass is passes 1 and 2 of fj_probe_sums_of in one walk at one worker (cx-core-code#339
// J1): each left chunk's matches into pc[k] and its steps' into psc[sp[k]..] (as fj_sums_count), and
// each match's fields added in match order into the open block, cut at every 65,536th match — each
// block from 0.0, as fj_sums_block adds it. It answers the blocks' sums, bs[b * outs.len + f].
@[direct_array_access]
fn fj_sums_onepass(la &cx.ShapedRecordList, fa int, dir &FjDirect, sp []int, pc &int, psc &int, outs []FjOut, rflat [][]f64) []f64 {
	nf := outs.len
	lo := u64(dir.lo)
	dn := u64(dir.n)
	mut bs := []f64{}
	mut acc := [fj_sums_fields_max]f64{}
	mut side := [fj_sums_fields_max]int{}
	mut rp := unsafe { [fj_sums_fields_max]voidptr{} }
	for f in 0 .. nf {
		side[f] = outs[f].side
		if outs[f].side == 1 {
			rp[f] = voidptr(rflat[f].data)
		}
	}
	mut lp := unsafe { [fj_sums_fields_max]voidptr{} }
	// room: the block's matches left before its cut
	mut room := sum_block_rows
	unsafe {
		tab := &u32(dir.tab.data)
		for c in 0 .. la.chunks.len {
			ch := la.chunks[c]
			kc := ch.col(fa)
			for f in 0 .. nf {
				if side[f] == 0 {
					lp[f] = ch.col(outs[f].field).values_ptr()
				}
			}
			kw := fj_key_width(kc)
			kp := kc.values_ptr()
			rows := ch.rows
			mut nc := 0
			mut j := sp[c]
			for i0 := 0; i0 < rows; i0 += fj_sums_step {
				i1 := if i0 + fj_sums_step < rows { i0 + fj_sums_step } else { rows }
				mut m := 0
				for i in i0 .. i1 {
					dk := u64(fj_key_at(kp, kw, i)) - lo
					if dk >= dn {
						continue
					}
					e := tab[dk]
					if e == 0 {
						continue
					}
					x := int(e >> 8) - 1
					for f in 0 .. nf {
						acc[f] += if side[f] == 0 { (&f64(lp[f]))[i] } else { (&f64(rp[f]))[x] }
					}
					m++
					room--
					if room == 0 {
						for f in 0 .. nf {
							bs << acc[f]
							acc[f] = 0.0
						}
						room = sum_block_rows
					}
				}
				psc[j] = m
				j++
				nc += m
			}
			pc[c] = nc
		}
	}
	if room < sum_block_rows {
		for f in 0 .. nf {
			bs << acc[f]
		}
	}
	return bs
}

// fj_sums_block adds block b's matches (b * 65,536 .. up to n) field by field from 0.0 into
// pbs[b * outs.len + f]: its first match found in the left chunk the counts' prefix `pre` names, from
// the step of that chunk its steps' counts (sc[sp[c]..]) name. It answers the rows it read before
// that match (at most fj_sums_step).
@[direct_array_access]
fn fj_sums_block(la &cx.ShapedRecordList, fa int, dir &FjDirect, pre []int, sp []int, sc []int, n int, b int, outs []FjOut, rflat [][]f64, pbs &f64) int {
	g0 := b * sum_block_rows
	g1 := if g0 + sum_block_rows < n { g0 + sum_block_rows } else { n }
	mut c := 0
	for pre[c + 1] <= g0 {
		c++
	}
	mut skip := g0 - pre[c]
	mut i0 := 0
	for j := sp[c]; j < sp[c + 1] && skip >= sc[j]; j++ {
		skip -= sc[j]
		i0 += fj_sums_step
	}
	mut skipped := 0
	mut need := g1 - g0
	nf := outs.len
	lo := u64(dir.lo)
	dn := u64(dir.n)
	mut acc := [fj_sums_fields_max]f64{}
	mut side := [fj_sums_fields_max]int{}
	mut rp := unsafe { [fj_sums_fields_max]voidptr{} }
	for f in 0 .. nf {
		side[f] = outs[f].side
		if outs[f].side == 1 {
			rp[f] = voidptr(rflat[f].data)
		}
	}
	mut lp := unsafe { [fj_sums_fields_max]voidptr{} }
	unsafe {
		tab := &u32(dir.tab.data)
		for need > 0 && c < la.chunks.len {
			ch := la.chunks[c]
			kc := ch.col(fa)
			for f in 0 .. nf {
				if side[f] == 0 {
					lp[f] = ch.col(outs[f].field).values_ptr()
				}
			}
			kw := fj_key_width(kc)
			kp := kc.values_ptr()
			for i in i0 .. ch.rows {
				k := fj_key_at(kp, kw, i)
				dk := u64(k) - lo
				if dk >= dn {
					continue
				}
				e := tab[dk]
				if e == 0 {
					continue
				}
				if skip > 0 {
					skip--
					if skip == 0 {
						skipped = i + 1 - i0
					}
					continue
				}
				x := int(e >> 8) - 1
				for f in 0 .. nf {
					acc[f] += if side[f] == 0 { (&f64(lp[f]))[i] } else { (&f64(rp[f]))[x] }
				}
				need--
				if need == 0 {
					break
				}
			}
			c++
			i0 = 0
		}
		for f in 0 .. nf {
			pbs[b * nf + f] = acc[f]
		}
	}
	return skipped
}
