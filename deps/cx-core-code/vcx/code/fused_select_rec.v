@[has_globals]
module code

import cx
import os

// fused_select_rec.v — a selection whose yield is a record of kernel terms is a shaped record list
// (cx-core-code#163 lever 13: TPC-H q14's $sep; cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [?for [in $r $j] [where [>= $r.d "1995-09-01"]] [where [< $r.d "1995-10-01"]]
//         [yield {rev: [* $r.price [- 1 $r.disc]], promo: [$str:starts-with $r.type "PROMO"]}]]
//
// answers what the walker answers — for each record of $j every [where] keeps, in order, the map of
// the yield's keys to its values — as a shaped record list over the yield's keys: the rows are kept
// as a selection keeps them (fs_kept_rows) and their records' fields gathered a chunk at a time
// (fj_gather_on); then each of the yield's values is written whole into its column over the
// gathered chunk —
//
//   - a field of the record: the gathered column itself;
//   - a kernel term (fl_term_of: an int or decimal field's cast, int or decimal arithmetic of fields
//     and literals, a conditional of those): its kernel column (fl_vec), the cells the walker's
//     arithmetic answers, written as ints, floats or decimals at the term's scale;
//   - a [$str:starts-with] of a text field by a quoted string (cx-stdlib/strings' starts-with
//     through its alias, not rebound): the walker's byte-prefix truth, read once per dictionary
//     entry of a dictionary column and per row of a plain one, written as bools.
//
// A yield key that is no plain name, two of one name, a value of another shape (a literal, a
// lookup, a call of another function, a prefix that is no literal), a term whose column does not
// compute (a value past the i64, a missing value) or a field that does not gather leaves the
// comprehension to the walker; the planning ones before anything is evaluated.

// FsRecOut is one value of a record yield: a field of the record (`field`, gathered), a kernel term
// (`term`), or a starts-with of text field `field` by `pre`.
struct FsRecOut {
	name    string
	field   int = -1
	is_term bool
	term    FlExpr
	is_pre  bool
	pre     string
	is_lk   bool // a lookup's values (term is its FlExpr; cx-core-code#272)
	// is_trow: a lookup of a text value map that keeps its keys' rows (FlLookup.trow, piece 87) by
	// int field `field` — read from the row table for the kept rows (piece 102, fs_rec_trow_col)
	is_trow bool
	trow    &FlLookup = unsafe { nil }
	// is_frow: a text field (`rfield`, place `rvf`) of a record map (FmRec) by int field `field` —
	// read from the map's rows for the kept rows (piece 107, fs_rec_frow_col)
	is_frow bool
	frow    &FmRec = unsafe { nil }
	rfield  string
	rvf     int
}

// cx-core-code#309 piece 102 (rec_text_rows; TPC-H q18's c_name): g_fs_rec_trows counts the
// record yields' columns read from a text value map's row table (fused_rec_text_rows_test.v).
// fs_rec_trow_env_off (CX_FUSED_REC_TEXT_ROWS=0) and g_fs_rec_trow_off (a test's): the lookup is
// planned as a kernel column (fl_lookup_of: the text table made), as before (a measurement reads
// both). fs_rec_trow_share — the kept rows are read from the row table while they are at most
// one in this many of the map's rows; more, and the text table is made and read.
__global g_fs_rec_trows = u64(0)
__global g_fs_rec_trow_off = false

const fs_rec_trow_env_off = os.getenv('CX_FUSED_REC_TEXT_ROWS') == '0'
const fs_rec_trow_share = 4

// fs_trow_of answers `e` as [$map:get $M $bind.K] of a text value map that keeps its keys' rows
// (no text table made yet) by int field K: the map's table and K, or none. It reads the table
// with no kernel's hit (fl_pre_peek), so the rows stay.
fn fs_trow_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(&FlLookup, int) {
	if isnil(env) || fs_rec_trow_env_off || g_fs_rec_trow_off {
		return none
	}
	gc, field := fl_get_call(e)?
	if field != '' || !sp_is_map_get(gc.name, env) {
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
	lk := fl_pre_peek(mv)?
	if isnil(lk.trow) {
		return none
	}
	kf := fl_field_of(gc.args()[1], bind, keys)
	if kf < 0 || fj_key_kind(l, kf) != 1 {
		return none
	}
	return lk, kf
}

// fs_rec_trow_col answers the texts of table `lk` (a text value map's, by int key) for the keys in
// column `kc` of a chunk of `rows` kept rows, `few` of them beside the map: each key's row in the
// row table and that row's text cell; with more kept rows, or once the text table is made, the
// key's text in the text table (fl_text_rows_fill, fl_lookup_find). none at a key the map does
// not hold (the walker's answer) or a key column that is not ints.
fn fs_rec_trow_col(lk &FlLookup, kc &cx.Column, rows int, few bool) ?&cx.Column {
	if kc.kind() != .integer || kc.scalar_type() != .int_type || !kc.all_valid() {
		return none
	}
	mut tc := cx.new_text_columns(1)
	mut parts := []i64{len: 1}
	tz := lk.trow
	if few && !isnil(tz) {
		for r in 0 .. rows {
			row := fm_rec_row(tz, kc.int_value(r), mut parts)
			if row < 0 {
				return none
			}
			node := fm_text_row_cell(tz.l, lk.tvf, row)?
			t := node.string_value()
			tc.push(0, t.str, t.len)
		}
		g_fs_rec_trows++
		return tc.sealed_end(0)
	}
	// many kept rows: the text table, as a kernel column reads it
	if !fl_text_rows_fill(lk) || !lk.text || lk.nk != 1 || !isnil(lk.jk) || lk.slot.len == 0 {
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

// fs_rec_outs answers yield `y` as a record of kernel values over the records `bind` walks of list
// `l`, whose fields are `keys`, or none.
fn fs_rec_outs(y cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?[]FsRecOut {
	if y !is cx.ProgramLiteral {
		return none
	}
	yl := y as cx.ProgramLiteral
	if yl.kind != .map_lit || yl.items().len == 0 || isnil(yl.x()) || yl.x().keys.len != yl.items().len
		|| !yl.x().decl_kinds.all(it == '') {
		return none
	}
	// an operator the program rebinds is its own function, never the kernel
	mut shadowed := false
	for op in fl_arith_ops {
		if fused_name_rebound(op, env) {
			shadowed = true
		}
	}
	mut outs := []FsRecOut{cap: yl.items().len}
	mut names := []string{cap: yl.items().len}
	for i, key in yl.x().keys {
		kk := if i < yl.x().key_kinds.len { yl.x().key_kinds[i] } else { '' }
		if (kk != '' && kk != 'string') || key == '' || key in names || !fj_name_key(key) {
			return none
		}
		names << key
		e := yl.items()[i]
		fi := fl_field_of(e, bind, keys)
		if fi >= 0 {
			outs << FsRecOut{
				name:  key
				field: fi
			}
			continue
		}
		if px := fs_prefix_of(e, bind, keys, l, env) {
			outs << FsRecOut{
				name:   key
				field:  px.field
				is_pre: true
				pre:    px.pre
			}
			continue
		}
		// cx-core-code#272 (q15's total_revenue, q18's c_name and sum_qty): a lookup of a map of
		// int, float or text values by an int field (fl_lookup_of), its column read per chunk; a
		// kept row the map misses leaves the comprehension to the walker (fs_rec_list)
		// piece 102: a text value map that keeps its keys' rows — read for the kept rows alone
		// piece 107: a text field of a record map — read for the kept rows alone
		if rz, rvf, rkf := fs_rfrow_of(e, bind, keys, l, env) {
			_, rfield := fl_get_call(e) or { return none }
			outs << FsRecOut{
				name:    key
				field:   rkf
				is_frow: true
				frow:    rz
				rfield:  rfield
				rvf:     rvf
			}
			continue
		}
		if tlk, tkf := fs_trow_of(e, bind, keys, l, env) {
			outs << FsRecOut{
				name:    key
				field:   tkf
				is_trow: true
				trow:    tlk
			}
			continue
		}
		if _, _ := fl_get_call(e) {
			if lx := fl_lookup_of(e, bind, keys, l, []string{}, []FlExpr{}, env) {
				outs << FsRecOut{
					name:    key
					is_term: true
					is_lk:   true
					term:    lx
				}
				continue
			}
		}
		t := fl_term_of(e, bind, keys, []string{}, []FlExpr{}, shadowed, l, env) or { return none }
		if t.lit || fl_has_ext(t) {
			return none
		}
		outs << FsRecOut{
			name:    key
			is_term: true
			term:    t
		}
	}
	return outs
}

// FsPrefix is a starts-with's text field and prefix.
struct FsPrefix {
	field int
	pre   string
}

// fs_prefix_of answers `e` as a [$str:starts-with $r.F "PRE"] of a text field: the field and the
// prefix; or none.
fn fs_prefix_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?FsPrefix {
	if isnil(env) {
		return none
	}
	c := sp_call(e, [], 2) or { return none }
	if !sp_is_lib_fn(c.name, 'cx-stdlib/strings', 'starts-with', env) {
		return none
	}
	f := fl_field_of(c.args()[0], bind, keys)
	if f < 0 || (sf_col_kind(l, f) or { return none }) != .text {
		return none
	}
	if c.args()[1] !is cx.ProgramLiteral {
		return none
	}
	lit := c.args()[1] as cx.ProgramLiteral
	if lit.kind != .string_lit {
		return none
	}
	return FsPrefix{
		field: f
		pre:   lit.str_val()
	}
}

// fs_rec_list answers the record list of `outs` over gathered list `g` (the kept rows' records, a
// chunk at a time), or none when a column does not compute.
fn fs_rec_list(g &cx.ShapedRecordList, outs []FsRecOut) ?&cx.ShapedRecordList {
	names := outs.map(it.name)
	mut chunks := []&cx.Chunk{cap: g.chunks.len}
	for ch in g.chunks {
		mut cols := []&cx.Column{cap: outs.len}
		for o in outs {
			if o.is_frow {
				// piece 107: the kept rows' texts from the record map's rows while they are few
				// beside the map's rows
				few := i64(g.len()) * fs_rec_trow_share <= i64(o.frow.l.len())
				cols << fs_rec_frow_col(o.frow, o.rfield, o.rvf, ch.col(o.field), ch.rows, few)?
				continue
			}
			if o.is_trow {
				// piece 102: the kept rows' texts from the map's row table while they are few
				// beside the map's rows
				tz := o.trow.trow
				few := !isnil(tz) && i64(g.len()) * fs_rec_trow_share <= i64(tz.l.len())
				cols << fs_rec_trow_col(o.trow, ch.col(o.field), ch.rows, few)?
				continue
			}
			if o.is_term {
				v := fl_vec(ch, o.term)?
				if v.miss.len > 0 && (!o.is_lk || v.miss.any(it)) {
					return none
				}
				if o.is_lk && v.vk == .text {
					if v.lids.len != ch.rows {
						return none
					}
					mut tc := cx.new_text_columns(1)
					for r in 0 .. ch.rows {
						t := v.ltxt[v.lids[r]]
						tc.push(0, t.str, t.len)
					}
					cols << tc.sealed_end(0)
					continue
				}
				if v.vk == .float_ {
					if v.flts.len != ch.rows {
						return none
					}
					cols << cx.column_of_floats(v.flts)
				} else if v.vk == .int_ || v.vk == .dec {
					if v.ints.len != ch.rows {
						return none
					}
					cols << if v.vk == .int_ {
						cx.column_of_ints(v.ints)
					} else {
						cx.column_of_decimals(v.ints, v.scale)
					}
				} else {
					return none
				}
			} else if o.is_pre {
				cols << cx.column_of_bools(fs_prefix_bools(ch.col(o.field), o.pre, ch.rows)?)
			} else {
				cols << ch.col(o.field)
			}
		}
		chunks << cx.chunk_over(names, cols, ch.rows) or { return none }
	}
	return cx.list_of_chunks(chunks)
}

// fs_prefix_bools answers, for each of the `n` rows of text column `c`, whether its text starts
// with `pre` (the walker's str-starts-with: a byte prefix): a dictionary's entries tested once each.
@[direct_array_access]
fn fs_prefix_bools(c &cx.Column, pre string, n int) ?[]bool {
	mut out := []bool{len: n}
	if c.kind() == .dict {
		d := c.dictionary() or { return none }
		mut tab := []bool{len: d.len()}
		for e in 0 .. d.len() {
			tab[e] = d.text_at(e).starts_with(pre)
		}
		p := c.values_ptr()
		match c.width() {
			1 {
				pi := unsafe { &u8(p) }
				for i in 0 .. n {
					out[i] = tab[unsafe { pi[i] }]
				}
			}
			2 {
				pi := unsafe { &u16(p) }
				for i in 0 .. n {
					out[i] = tab[unsafe { pi[i] }]
				}
			}
			else {
				pi := unsafe { &u32(p) }
				for i in 0 .. n {
					out[i] = tab[unsafe { pi[i] }]
				}
			}
		}
		return out
	}
	if c.kind() != .utf8 {
		return none
	}
	for i in 0 .. n {
		out[i] = c.text_at(i).starts_with(pre)
	}
	return out
}
