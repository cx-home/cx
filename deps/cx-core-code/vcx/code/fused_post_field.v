@[has_globals]
module code

import cx
import os

// fused_post_field.v — cx-core-code#309 piece 108 (post_field; TPC-H q03's [order-by]): an order
// key that reads one field of a name bound after the group-by to [$map:get M $key] of a record
// map the fused map pass built ([= $o [$map:get $open $key]] … [order-by ($revenue desc,
// $o.o_orderdate)]) is each group's cell of that field, read from the map's list by the row the
// binding's lookup found (fa_post_eval) — no record made and no expression evaluated a group; the
// records are made for the groups the answer keeps (piece 84's fa_post_late).

// g_fa_post_field counts the groupings whose order keys were read from a record map's rows
// (fused_post_field_test.v). fa_post_field_env_off (CX_FUSED_POST_FIELD=0) and
// g_fa_post_field_off (a test's): every group's record made and the key evaluated, as before (a
// measurement reads both).
__global g_fa_post_field = u64(0)
__global g_fa_post_field_off = false

const fa_post_field_env_off = os.getenv('CX_FUSED_POST_FIELD') == '0'

// fa_post_field_of answers post expression `e` (output `oi`) as $X.F — X a name bound after the
// group-by, by an output before `oi`, to a record source (gets), F one plain member step naming a
// field its records hold whose column is a text or an int in every row of the list (no null):
// X's output and F's place in the records; or none (the walker's evaluation a group, as before).
fn fa_post_field_of(e cx.ProgramNode, fp &FaPlan, gets []&FmRec, oi int) ?(int, int) {
	if e !is cx.ProgramBinding {
		return none
	}
	b := e as cx.ProgramBinding
	if b.type_test() != '' || b.is_rest() || b.path().len != 1 {
		return none
	}
	st := b.path()[0]
	if st.kind != .member || st.name == '' || st.computed_name != '' || st.name_kind != ''
		|| st.kind_test != .none || st.predicates.len > 0 {
		return none
	}
	bn := if b.name.starts_with('$') { b.name[1..] } else { b.name }
	xo := fp.lets[bn] or { return none }
	if xo < 0 || xo >= oi || xo >= gets.len || isnil(gets[xo]) || fp.outs[xo].op != .post {
		return none
	}
	z := gets[xo]
	if isnil(z.l) {
		return none
	}
	j := z.keys.index(st.name)
	if j < 0 {
		return none
	}
	for ch in z.l.chunks {
		col := ch.col(j)
		if !col.all_valid() {
			return none
		}
		k := col.kind()
		t := col.scalar_type()
		if !((t == .string_type && (k == .dict || k == .utf8)) || (t == .int_type && k == .integer)) {
			return none
		}
	}
	return xo, j
}

// fa_post_cell answers the cell of list row `r`'s field `vf` — the value the row's record holds
// under that field — or none for a row the list does not hold.
fn fa_post_cell(l &cx.ShapedRecordList, vf int, r int) ?cx.Node {
	if r < 0 || r >= l.len() {
		return none
	}
	// the chunk holding row r: the last start at or below it
	mut lo := 0
	mut hi := l.chunks.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if l.starts[mid] <= r {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	node := l.chunks[lo].col(vf).cell(r - l.starts[lo])
	if !node.is_scalar_node() {
		return none
	}
	return node
}
