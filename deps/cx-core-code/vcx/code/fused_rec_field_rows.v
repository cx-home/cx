@[has_globals]
module code

import cx
import os

// fused_rec_field_rows.v — cx-core-code#309 piece 107 (rec_field_rows; TPC-H q02's yield): a
// record yield's text field of a record map the fused map pass built ([= $s [$map:get $M $o.K]]
// … n: $s.F, FmRec) is read from the map's rows for the kept rows while they are few beside the
// map's rows — each key's row (fm_rec_row) and that row's text cell — with no field table made
// (fm_rec_make: every kept row's text and a map of the distinct texts, a field at a time). More
// kept rows: the field's table, made and read as a kernel column reads it.

// g_fs_rec_frows counts the record yields' columns read from a record map's rows
// (fused_rec_field_rows_test.v). fs_rec_frow_env_off (CX_FUSED_REC_FIELD_ROWS=0) and
// g_fs_rec_frow_off (a test's): the lookup is planned as a kernel column (fl_lookup_of), as before
// (a measurement reads both).
__global g_fs_rec_frows = u64(0)
__global g_fs_rec_frow_off = false

const fs_rec_frow_env_off = os.getenv('CX_FUSED_REC_FIELD_ROWS') == '0'

// fs_rfrow_of answers `e` as [$map:get $M $bind.K].F of a record map the fused map pass built
// (FmRec) whose field F is a text in every row of its list (no null, a dictionary or plain text
// column), by int field K, while F's table is not made yet: the map's source, F's place in its
// records and K; or none.
fn fs_rfrow_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(&FmRec, int, int) {
	if isnil(env) || fs_rec_frow_env_off || g_fs_rec_frow_off {
		return none
	}
	gc, field := fl_get_call(e)?
	if field == '' || !sp_is_map_get(gc.name, env) {
		return none
	}
	mb := gc.args()[0]
	if mb !is cx.ProgramBinding {
		return none
	}
	b := mb as cx.ProgramBinding
	if b.name == bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		return none
	}
	mv := env.bind_get(b.name) or { return none }
	if !mv.is_map_node() {
		return none
	}
	z := fl_pre_rec_find(mv)?
	if isnil(z.l) {
		return none
	}
	j := z.keys.index(field)
	if j < 0 {
		return none
	}
	{
		mut zm := unsafe { z }
		zm.mu.lock()
		made := field in zm.tabs
		zm.mu.unlock()
		if made {
			return none
		}
	}
	for ch in z.l.chunks {
		col := ch.col(j)
		if !col.all_valid() || col.scalar_type() != .string_type
			|| !(col.kind() == .dict || col.kind() == .utf8) {
			return none
		}
	}
	kf := fl_field_of(gc.args()[1], bind, keys)
	if kf < 0 || fj_key_kind(l, kf) != 1 {
		return none
	}
	return z, j, kf
}

// fs_rec_frow_col answers field `field` (place `vf`) of the records record map source `z` holds
// under the keys in column `kc` of a chunk of `rows` kept rows: with `few`, each key's row and
// that row's text cell; else the field's table (fm_rec_table) read by key. none at a key the map
// does not hold (the walker's answer) or a key column that is not ints.
fn fs_rec_frow_col(z &FmRec, field string, vf int, kc &cx.Column, rows int, few bool) ?&cx.Column {
	if kc.kind() != .integer || kc.scalar_type() != .int_type || !kc.all_valid() {
		return none
	}
	mut zm := unsafe { z }
	mut tc := cx.new_text_columns(1)
	mut parts := []i64{len: 1}
	if few {
		zm.mu.lock()
		placed := fm_rec_place(mut zm)
		zm.mu.unlock()
		if !placed || z.n == 0 {
			return none
		}
		for r in 0 .. rows {
			row := fm_rec_row(z, kc.int_value(r), mut parts)
			if row < 0 {
				return none
			}
			node := fm_text_row_cell(z.l, vf, row)?
			t := node.string_value()
			tc.push(0, t.str, t.len)
		}
		g_fs_rec_frows++
		return tc.sealed_end(0)
	}
	lk := fm_rec_table(mut zm, field)?
	if !lk.text || lk.nk != 1 || lk.slot.len == 0 {
		return none
	}
	for r in 0 .. rows {
		parts[0] = kc.int_value(r)
		x := fl_lookup_find(lk, parts)
		if x < 0 || x >= lk.texts.len {
			return none
		}
		t := lk.texts[x]
		tc.push(0, t.str, t.len)
	}
	return tc.sealed_end(0)
}
