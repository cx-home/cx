@[has_globals]
module code

import cx
import os

// fused_cmp_narrow.v — cx-core-code#273 piece 151 (cmp_narrow; TPC-H q20, cx build --native): a
// [where [$present …]] narrows the rows the [where]s after it read.
//
// fl_scan's kept-row loop reads a row's comparisons in their order and stops at the first that
// drops it (fl_cmp_keeps 0), so a comparison is only ever read at the rows every comparison before
// it kept. fl_cmp_vecs_kept_scr read every comparison's operands at the rows the selection kept:
// q20's $holders reads [> $x.ps_availqty [* 0.5e0 [$map:get $shipped (pk, sk)]]] after the presence
// of the same tuple, which keeps ~2 % of the partsupp rows, and the value was still looked up and
// multiplied for each row of the chunk (box-1 arm64 q20 x20, prof-ce273b, core 9de808eb:
// fl_lookup_vec < fl_vec < fl_vec_view < fl_flt_operand — fl_lookup_tuple_lane 182, array_set 115,
// memmove 65 of the query's 1,273 self samples). Here a presence comparison (it never answers -1:
// held or not) narrows the rows the later comparisons' operands are read at, and a float fold
// operand is read at the kept rows only (fl_arith_kept, piece 129's fold — the same IEEE steps on
// the same operands, so each value is the walker's bit for bit), its lookup operand looked up at
// those rows alone (fl_klookup). A row outside the narrowed rows is never read by a later
// comparison: its cell is whatever the lane holds there.

// g_fl_cmp_narrow counts the comparisons whose float fold was read at the kept rows only
// (fused_cmp_narrow_test.v). fl_cmp_narrow_env_off (CX_FUSED_CMP_NARROW=0) and g_fl_cmp_narrow_off
// (a test's): every comparison read at the rows the selection kept, as before (a measurement reads
// both).
__global g_fl_cmp_narrow = u64(0)
__global g_fl_cmp_narrow_off = false

const fl_cmp_narrow_env_off = os.getenv('CX_FUSED_CMP_NARROW') == '0'

// fl_cmp_narrow_on — piece 151's switch
@[inline]
fn fl_cmp_narrow_on() bool {
	return !fl_cmp_narrow_env_off && !g_fl_cmp_narrow_off
}

// fl_cmp_narrowed answers the rows of kp[0 .. nk) (kp nil: every row of the chunk) that presence
// comparison `cv` keeps, in row order, in the worker's arrays (`scr`; nil: a fresh array).
fn fl_cmp_narrowed(ch &cx.Chunk, cv &FlCmpVec, kp &int, nk int, scr voidptr) (&int, int) {
	cnt := if isnil(kp) { ch.rows } else { nk }
	mut sel := fl_scr_int(scr, cnt)
	ps := unsafe { &int(sel.data) }
	mut w := 0
	for t in 0 .. cnt {
		i := if isnil(kp) { t } else { unsafe { kp[t] } }
		if fl_cmp_keeps(cv, i) == 1 {
			unsafe {
				ps[w] = i
			}
			w++
		}
	}
	return ps, w
}

// fl_cmp_operand is a comparison operand's vector for the rows kp[0 .. nk): a float fold read at
// those rows only (fl_arith_kept; each value at its own row of a chunk-long lane) when they are few,
// else fl_vec_kept_scr's.
fn fl_cmp_operand(ch &cx.Chunk, e FlExpr, kp &int, nk int, scr voidptr) ?FlVec {
	// cx-core-code#309 piece P19 stmt-scratch-tmp: an operand's lanes are read by the comparison
	// and dropped with the chunk — the arena's on a statement's thread (g_st_cmp, fused_stmt_tmp.v)
	if !st_on() {
		return fl_cmp_operand_x(ch, e, kp, nk, scr)
	}
	g_st_cmp++
	v := fl_cmp_operand_x(ch, e, kp, nk, scr) or {
		g_st_cmp--
		return none
	}
	g_st_cmp--
	return v
}

// fl_cmp_operand_x is fl_cmp_operand's read, the arena's hint aside.
fn fl_cmp_operand_x(ch &cx.Chunk, e FlExpr, kp &int, nk int, scr voidptr) ?FlVec {
	if e.op != 0 && !isnil(kp) && fl_cmp_narrow_on() {
		if v := fl_arith_kept(ch, e, kp, nk, unsafe { nil }, false) {
			g_fl_cmp_narrow++
			return v
		}
	}
	return fl_vec_kept_scr(ch, e, kp, nk, scr)
}

// fl_klookup is lookup operand `k` of a kept-row fold (fl_kop): its values at the kept rows, t-th
// at kp[t] — an int table's ints or a float table's floats, each key part a plain int field with no
// null — or none: a text, decimal or presence table, a joined record's field, another key, or a kept
// row the table does not hold (its missing mark is the full read's, fl_lookup_vec).
fn fl_klookup(ch &cx.Chunk, k FlExpr, kp &int, nk int) ?FlF {
	if !fl_cmp_narrow_on() || isnil(kp) || nk <= 0 {
		return none
	}
	lk := k.lk
	if isnil(lk) || lk.text || lk.dec || lk.pres || !isnil(lk.jk) || lk.slot.len == 0
		|| k.kids.len != lk.nk || fl_lookup_lanes_off {
		return none
	}
	mut kvs := []FlVec{cap: k.kids.len}
	for kid in k.kids {
		if !kid.is_field() {
			return none
		}
		c := ch.col(kid.field)
		w := c.width()
		p := c.values_ptr()
		if !c.all_valid() || c.kind() != .integer || c.scalar_type() != .int_type
			|| w !in [1, 2, 4, 8] || isnil(p) {
			return none
		}
		mut v := []i64{len: nk}
		unsafe {
			if w == 8 {
				for t in 0 .. nk {
					v[t] = (&i64(p))[kp[t]]
				}
			} else if w == 4 {
				for t in 0 .. nk {
					v[t] = i64((&i32(p))[kp[t]])
				}
			} else if w == 2 {
				for t in 0 .. nk {
					v[t] = i64((&i16(p))[kp[t]])
				}
			} else {
				for t in 0 .. nk {
					v[t] = i64((&i8(p))[kp[t]])
				}
			}
		}
		kvs << FlVec{
			vk:   .int_
			ints: v
		}
	}
	mut ids := []int{len: nk}
	pid := unsafe { &int(ids.data) }
	mut nm := 0
	if lk.nk == 1 {
		if fl_lookup_direct_off {
			return none
		}
		mut lo := 0
		for lo < nk {
			n := if nk - lo < fl_lookup_lane_rows { nk - lo } else { fl_lookup_lane_rows }
			nm += fl_lookup_lane(lk, unsafe { &i64(kvs[0].ints.data) + lo }, n, unsafe { pid + lo })
			lo += n
		}
	} else {
		if !fl_tuple_lane_ok(lk, kvs, nk) {
			return none
		}
		nm = fl_lookup_tuple_lane(lk, kvs, nk, pid)
	}
	if lk.flt {
		if nm > 0 {
			return none
		}
		mut f := []f64{len: nk}
		for t in 0 .. nk {
			f[t] = lk.flts[ids[t]]
		}
		return FlF{
			is_f: true
			vf:   f
			own:  true
		}
	}
	if nm > 0 && !lk.dflt {
		return none
	}
	mut v := []i64{len: nk}
	for t in 0 .. nk {
		x := ids[t]
		v[t] = if x >= 0 { lk.ints[x] } else { lk.dv }
	}
	return FlF{
		v: v
	}
}

// cx-core-code#273 piece 152 (narrow_rows): fl_scan reads the rows its leading presence comparisons
// kept. Piece 151 narrowed the rows the later comparisons read, but fl_scan's kept-row loop walked
// every row the selection kept and asked each presence comparison again (box-1 arm64 q20 x20,
// prof-ce273g, core 892cbe715: fl_cmp_keeps 88 of the query's 646 self samples, the first). A
// presence never answers -1, so taking the rows it kept moves no bail: the loop starts at the first
// comparison after the leading presence ones (FlCmpNarrow.pre). g_fl_narrow_rows counts the chunks
// that did; fl_narrow_rows_env_off (CX_FUSED_NARROW_ROWS=0) and g_fl_narrow_rows_off (a test's):
// every row the selection kept, as piece 151 left it (a measurement reads both).
__global g_fl_narrow_rows = u64(0)
__global g_fl_narrow_rows_off = false

const fl_narrow_rows_env_off = os.getenv('CX_FUSED_NARROW_ROWS') == '0'

// fl_narrow_rows_on — piece 152's switch (piece 151's too: its narrowed rows are what it reads)
@[inline]
fn fl_narrow_rows_on() bool {
	return !fl_narrow_rows_env_off && !g_fl_narrow_rows_off && fl_cmp_narrow_on()
}

// FlCmpNarrow is fl_cmp_vecs_narrow's answer: the comparisons' vectors, and the rows kp[0 .. nk)
// (in row order) that the first `pre` comparisons — each a presence — kept; pre 0: kp, nk are the
// rows the comparisons were asked for.
struct FlCmpNarrow {
	cvs []FlCmpVec
	kp  &int = unsafe { nil }
	nk  int
	pre int
}
