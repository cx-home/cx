@[has_globals]
module code

import cx
import os

// fused_lookup_nested.v — cx-core-code#309: a lookup of a lookup, [$map:get $M [$map:get $N $r.F]],
// read for the rows a grouped pass's [where]s keep. fl_vec_kept reads a lookup of a plain int field
// for the kept rows alone (fl_lookup_kept); a lookup whose key is itself a lookup went to fl_vec:
// the inner lookup for every row of the chunk, then the outer — a row at a time through the
// general probe whenever the inner misses for some row (its key vector carries missing marks, so
// fl_lookup_vec's lane does not take it). TPC-H q05's key is one ([$map:get $nat [$map:get $supn
// $l.l_suppkey]]) under two probes that keep fewer than one line in a hundred: 56 of its scan
// workers' 124 ms at SF1 on box-p (cell box-p-cea28).
//
// fl_lookup_nested_kept reads the inner lookup at the kept rows (fl_lookup_kept: an int value a
// row, a missing mark for a key its table does not hold), then probes the outer table with those
// values a block at a time (fl_lookup_lane) and writes each row's value at its own row — the cells
// fl_lookup_vec writes for those rows: a row whose inner value is missing is missing; a key the
// outer table does not hold is missing, or the [?else] default's. Every other row's cell is 0 and
// not missing, never read (fl_vec_kept's contract).

// g_fl_nested_kept counts the chunks' nested lookups read for the kept rows alone
// (fused_lookup_nested_test.v). fl_nested_env_off (CX_FUSED_LOOKUP_NESTED=0) and g_fl_nested_off (a
// test's): every row's, as before (a measurement reads both).
__global g_fl_nested_kept = u64(0)
__global g_fl_nested_off = false

const fl_nested_env_off = os.getenv('CX_FUSED_LOOKUP_NESTED') == '0'

// fl_lookup_nested_kept is fl_lookup_vec(ch, e) for a reader of only the rows kp[0 .. nk), when e's
// one key is a lookup of a plain int field with int values (fl_lookup_kept's case) and e's table
// holds one-int keys in its own slots; none otherwise (fl_vec answers). `scr`: the worker's own
// arrays, as fl_lookup_kept.
@[direct_array_access]
fn fl_lookup_nested_kept(ch &cx.Chunk, e FlExpr, kp &int, nk int, scr voidptr) ?FlVec {
	lk := e.lk
	if fl_nested_env_off || g_fl_nested_off || fl_lookup_direct_off || fl_lookup_lanes_off
		|| isnil(kp) || e.kids.len != 1 || lk.nk != 1 || !isnil(lk.jk) || lk.slot.len == 0
		|| lk.pres || ch.rows == 0 {
		return none
	}
	// a default beside a text or float value is fl_lookup_vec's alone
	if lk.dflt && (lk.text || lk.flt || lk.dec) {
		return none
	}
	k0 := e.kids[0]
	if isnil(k0.lk) {
		return none
	}
	ik := k0.lk
	if ik.text || ik.flt || ik.dec || ik.pres || !isnil(ik.jk) {
		return none
	}
	// the inner lookup's int values at the kept rows
	inner := fl_lookup_kept(ch, k0, kp, nk, scr)?
	if inner.vk != .int_ || inner.ints.len != ch.rows {
		return none
	}
	rows := ch.rows
	pin := unsafe { &i64(inner.ints.data) }
	imiss := inner.miss.len == rows
	pim := unsafe { &bool(inner.miss.data) }
	mut kb := [fl_lookup_lane_rows]i64{}
	mut ib := [fl_lookup_lane_rows]int{}
	mut rb := [fl_lookup_lane_rows]int{}
	mut miss := []bool{}
	mut ids := []int{}
	mut f := []f64{}
	mut v := []i64{}
	if lk.text {
		ids = fl_scr_int(scr, rows)
	} else if lk.flt {
		f = []f64{len: rows}
	} else {
		v = fl_scr_i64(scr, rows)
	}
	mut lo := 0
	for lo < nk {
		// a block of the kept rows whose inner value is present: their keys and rows
		mut n := 0
		unsafe {
			for lo < nk && n < fl_lookup_lane_rows {
				r := kp[lo]
				lo++
				if imiss && pim[r] {
					if miss.len == 0 {
						miss = fl_scr_bool(scr, rows)
					}
					miss[r] = true
					continue
				}
				kb[n] = pin[r]
				rb[n] = r
				n++
			}
			if n == 0 {
				continue
			}
			nm := fl_lookup_lane(lk, &kb[0], n, &ib[0])
			if lk.text {
				for j in 0 .. n {
					x := ib[j]
					ids[rb[j]] = if x < 0 { 0 } else { x }
				}
			} else if lk.flt {
				for j in 0 .. n {
					x := ib[j]
					if x >= 0 {
						f[rb[j]] = lk.flts[x]
					}
				}
			} else {
				for j in 0 .. n {
					x := ib[j]
					if x >= 0 {
						v[rb[j]] = lk.ints[x]
					} else if lk.dflt {
						v[rb[j]] = lk.dv // the [?else] default (dflt)
					}
				}
			}
			// a key the outer table does not hold is missing unless the default answers it
			if nm > 0 && !lk.dflt {
				if miss.len == 0 {
					miss = fl_scr_bool(scr, rows)
				}
				for j in 0 .. n {
					if ib[j] < 0 {
						miss[rb[j]] = true
					}
				}
			}
		}
	}
	g_fl_nested_kept++
	if lk.text {
		return FlVec{
			vk:    .text
			lids:  ids
			ltxt:  lk.texts
			dnode: lk.nodes
			miss:  miss
		}
	}
	if lk.flt {
		return FlVec{
			vk:   .float_
			flts: f
			miss: miss
		}
	}
	if lk.dec {
		return FlVec{
			vk:    .dec
			ints:  v
			scale: lk.scale
			miss:  miss
		}
	}
	return FlVec{
		vk:   .int_
		ints: v
		miss: miss
	}
}
