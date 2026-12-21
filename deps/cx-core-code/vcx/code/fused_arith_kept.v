@[has_globals]
module code

import cx
import os

// fused_arith_kept.v — cx-core-code#309 piece 129 (arith_kept): a grouped scan's float binding
// folded for the rows its [where]s kept only.
//
// fl_scan reads the keys, lookups and slices of a chunk whose [where]s keep few rows for those rows
// alone (fl_vec_kept), but a summed binding of arithmetic — TPC-H's [= $vol [* $l.l_extendedprice
// [- 1 $l.l_discount]]] — was folded over every row (fl_arith_vec): q05 keeps about 3 % of 6 M
// lineitem rows, q07 under 1 %, and fl_flt_step was the busiest working frame of q05 (box-1 arm64,
// prof-cea70: 209 worker samples, 176 in q07). Here such a fold reads its operands at the kept rows
// (in row order), runs fl_arith_flt's steps on those values — the same IEEE operation in the same
// order on the same operands, so each kept row's value is the walker's bit for bit — and writes
// each value at its own row of a chunk-long lane. No reader reads another row's cell: the grouped
// pass reads the lane at the kept rows only (FlRun.sel, FlCol.push of kp's rows).

// g_fl_arith_kept counts the chunks whose float binding was folded for the kept rows only
// (fused_arith_kept_test.v). fl_arith_kept_env_off (CX_FUSED_ARITH_KEPT=0) and g_fl_arith_kept_off
// (a test's): every row's fold, as before (a measurement reads both).
__global g_fl_arith_kept = u64(0)
__global g_fl_arith_kept_off = false

const fl_arith_kept_env_off = os.getenv('CX_FUSED_ARITH_KEPT') == '0'

// cx-core-code#309 piece 148 (kept_lane): a fold whose reader reads it at the kept rows by their
// place (a summed-only float column of the grouped pass: FlRun reads its lane through sel) answers
// the kept rows' values compact, t-th for kp[t] (FlVec.kc), where it wrote each at its own row of a
// fresh chunk-long lane — TPC-H q07's $vol lanes were ~48 MB of fresh pages for under 1 % of the
// rows, each first written one fault at a time (box-1 prof-cea77: fl_arith_kept 226 of the workers'
// 1,881 samples, 101 its own, ~110 in the heap's large-span lock). g_fl_kept_lane counts the chunks
// whose run kept such values (fl_scan); fl_kept_lane_env_off (CX_FUSED_KEPT_LANE=0) and
// g_fl_kept_lane_off (a test's): the chunk-long lane, as before.
__global g_fl_kept_lane = u64(0)
__global g_fl_kept_lane_off = false

const fl_kept_lane_env_off = os.getenv('CX_FUSED_KEPT_LANE') == '0'

// fl_kept_lane_on — piece 148's switch
@[inline]
fn fl_kept_lane_on() bool {
	return !fl_kept_lane_env_off && !g_fl_kept_lane_off
}

// fl_arith_kept answers float fold `e` over chunk `ch` for the kept rows kp[0 .. nk) (row order),
// each value at its own row of a chunk-long lane (the worker's arena `ar`; nil: an array) — or none
// when it is not a float fold of plain int / float fields and literals this pass folds (a lookup,
// a slice, a conditional, a cast, a decimal, a nullable column, or a float product written as an
// operand of + / -, which fuses into its step: fl_arith_fused). fl_arith_flt's fold then answers.
// `compact` (piece 148): the reader reads the kept rows by their place — the nk values themselves,
// FlVec.kc set, no chunk-long lane.
fn fl_arith_kept(ch &cx.Chunk, e FlExpr, kp &int, nk int, ar voidptr, compact bool) ?FlVec {
	if fl_arith_kept_env_off || g_fl_arith_kept_off || fl_kept_off || isnil(kp) || nk <= 0
		|| i64(nk) * fl_kept_ratio > ch.rows {
		return none
	}
	r := fl_kflt(ch, e, kp, nk, ar)?
	if !r.is_f {
		return none
	}
	if compact && fl_kept_lane_on() {
		// the fold's own values (an array this fold made: a gathered operand or a step's answer)
		mut kv := []f64{}
		if r.is_c {
			kv = fl_arena_f64(ar, nk)
			for t in 0 .. nk {
				kv[t] = r.cf
			}
		} else if r.own && r.vf.len >= nk {
			kv = unsafe { r.vf }
		} else {
			kv = fl_arena_f64(ar, nk)
			for t in 0 .. nk {
				kv[t] = r.vf[t]
			}
		}
		g_fl_arith_kept++
		return FlVec{
			vk:   .float_
			flts: kv
			kc:   true
		}
	}
	rows := ch.rows
	mut out := fl_arena_f64(ar, rows)
	po := unsafe { &f64(out.data) }
	if r.is_c {
		for t in 0 .. nk {
			unsafe {
				po[kp[t]] = r.cf
			}
		}
	} else {
		pv := unsafe { &f64(r.vf.data) }
		for t in 0 .. nk {
			unsafe {
				po[kp[t]] = pv[t]
			}
		}
	}
	g_fl_arith_kept++
	return FlVec{
		vk:   .float_
		flts: out
	}
}

// fl_kop is operand `k` of a kept-row fold: its values at the kept rows, t-th at kp[t] (an int or
// float literal: one value; a plain int or float field with no null: gathered; a nested fold: the
// int fold when no operand is a float by its kind — fl_arith_num's — else the float fold); none for
// anything else.
fn fl_kop(ch &cx.Chunk, k FlExpr, kp &int, nk int, ar voidptr) ?FlF {
	if k.lit_flt {
		return FlF{
			is_f: true
			is_c: true
			cf:   k.lit_f
		}
	}
	if k.lit {
		if k.lit_dec {
			return none
		}
		return FlF{
			is_c: true
			c:    k.lit_m
		}
	}
	if k.op != 0 {
		if !fl_num_declines(ch, k) {
			return fl_kint(ch, k, kp, nk, ar)
		}
		return fl_kflt(ch, k, kp, nk, ar)
	}
	if !isnil(k.lk) {
		// piece 151: a lookup looked up at the kept rows alone (fused_cmp_narrow.v)
		return fl_klookup(ch, k, kp, nk)
	}
	if !k.is_field() || !isnil(k.slc) || !isnil(k.iff) || k.cast_int || k.cast_flt {
		return none
	}
	c := ch.col(k.field)
	p := c.values_ptr()
	if !c.all_valid() || isnil(p) {
		return none
	}
	if c.kind() == .float64 && c.scalar_type() == .float_type {
		mut v := fl_arena_f64(ar, nk)
		pv := unsafe { &f64(v.data) }
		pc := unsafe { &f64(p) }
		for t in 0 .. nk {
			unsafe {
				pv[t] = pc[kp[t]]
			}
		}
		return FlF{
			is_f: true
			vf:   v
			own:  true
		}
	}
	if c.kind() == .integer && c.scalar_type() == .int_type {
		w := c.width()
		mut v := []i64{len: nk}
		unsafe {
			match w {
				8 {
					for t in 0 .. nk {
						v[t] = (&i64(p))[kp[t]]
					}
				}
				4 {
					for t in 0 .. nk {
						v[t] = i64((&i32(p))[kp[t]])
					}
				}
				2 {
					for t in 0 .. nk {
						v[t] = i64((&i16(p))[kp[t]])
					}
				}
				1 {
					for t in 0 .. nk {
						v[t] = i64((&i8(p))[kp[t]])
					}
				}
				else {
					return none
				}
			}
		}
		return FlF{
			v: v
		}
	}
	return none
}

// fl_kint is fl_arith_num's int fold of `e` at the kept rows: every operand an int, each step
// checked against the i64 (none past it, as fl_arith_num); none for an operand that is not an int.
fn fl_kint(ch &cx.Chunk, e FlExpr, kp &int, nk int, ar voidptr) ?FlF {
	mut ops := []FlF{cap: e.kids.len}
	for k in e.kids {
		o := fl_kop(ch, k, kp, nk, ar)?
		if o.is_f {
			return none
		}
		ops << o
	}
	mut acc := ops[0]
	for t in 1 .. ops.len {
		b := ops[t]
		if acc.is_c && b.is_c {
			acc = FlF{
				is_c: true
				c:    fl_arith_step(e.op, acc.c, b.c)?
			}
			continue
		}
		mut out := []i64{len: nk}
		for i in 0 .. nk {
			out[i] = fl_arith_step(e.op, acc.iat(i), b.iat(i))?
		}
		acc = FlF{
			v: out
		}
	}
	return acc
}

// fl_kflt is fl_arith_flt's fold of `e` at the kept rows (nk values a lane): the steps before the
// first float operand on the ints, checked; every step from it on one IEEE operation a row in f64
// (fl_flt_step), an int operand widened. none when no operand is a float, or for a float product
// written as an operand of + / - (fl_arith_fused's FMA, not this pass's).
fn fl_kflt(ch &cx.Chunk, e FlExpr, kp &int, nk int, ar voidptr) ?FlF {
	if e.op == 0 || (e.op != `*` && e.kids.any(it.wprod)) {
		return none
	}
	mut ops := []FlF{cap: e.kids.len}
	for k in e.kids {
		ops << fl_kop(ch, k, kp, nk, ar)?
	}
	if !ops.any(it.is_f) {
		return none
	}
	mut acc := ops[0]
	for t in 1 .. ops.len {
		b := ops[t]
		if !acc.is_f && !b.is_f {
			if acc.is_c && b.is_c {
				acc = FlF{
					is_c: true
					c:    fl_arith_step(e.op, acc.c, b.c)?
				}
				continue
			}
			mut out := []i64{len: nk}
			for i in 0 .. nk {
				out[i] = fl_arith_step(e.op, acc.iat(i), b.iat(i))?
			}
			acc = FlF{
				v: out
			}
			continue
		}
		mut out := []f64{}
		if acc.own && acc.is_f && !acc.is_c && acc.vf.len == nk {
			out = unsafe { acc.vf }
		} else if b.own && b.is_f && !b.is_c && b.vf.len == nk {
			out = unsafe { b.vf }
		} else {
			out = fl_arena_f64(ar, nk)
		}
		mut ta := []f64{}
		mut tb := []f64{}
		pa, ca := fl_flt_lane(&acc, nk, mut ta)
		pb, cb := fl_flt_lane(&b, nk, mut tb)
		fl_flt_step(e.op, pa, ca, pb, cb, unsafe { &f64(out.data) }, nk)
		acc = FlF{
			is_f: true
			vf:   out
			own:  true
		}
	}
	return acc
}
