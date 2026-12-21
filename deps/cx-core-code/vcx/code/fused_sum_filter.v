@[has_globals]
module code

import cx
import os

// fused_sum_filter.v — [$sum] of a filtered field or product of fields over a shaped record list
// (cx-core-code#163, TPC-H q6; cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [$sum [?for [in $r $x] [where [>= $r.ship "1994-01-01"]] [where [< $r.qty 24]]
//               [yield [* $r.price $r.disc]]]]
//
// is the walker's left fold of the yielded values of the rows every [where] keeps, computed on the
// columns with no frame, no record and no binding per row: each [where] is an ordered comparison
// (<, <=, >, >=) of one field with a literal — a text field with a quoted string (code point
// order: the bytes' order), an int field with an int, a decimal field with an int or a decimal of
// no more digits after the point than the column's — and the yield is an int or decimal field, or
// the product of two decimal fields (the fixed point of the scales' sum, as cx_exact_fix_mul
// answers it). A float field (cx-core-code#272, q6 with its numbers cast :float) compares with a
// float literal or an int literal of at most 2^53 in magnitude (no NaN cell); a float field or the
// product of two is summed as the walker folds floats, from 0.0 left to right in row order: the
// workers find the kept rows' terms, the terms add on one thread in order. A text field's comparison is read once per dictionary entry. The chunks are split
// among the workers in row order; each sums its rows in a checked i64, and the ranges' sums add in
// order — the walker's every prefix while no term is negative; a negative term sums the rows again
// in order, on one thread. Anything else — another clause, another comparison or yield, a float,
// a null or absent cell, chunks of different kinds or scales, a mantissa past the i64, a sum past
// it — answers none and the call takes its own path (eval_sum_column_own), the comprehension then
// evaluated and summed as always.

// SfPred is one [where]: field `f` against a literal by `op` (0 <, 1 <=, 2 >, 3 >=, 4 =, 5 !=; a
// filtered sum's are the first four, sf_ordered_ops) — or, a selection's only, `tree`: an and /
// or / not of such comparisons of the one field `f` (sf_tree_of); or `probe`: a [$present] of a
// lookup map's [$map:get] by field `f`, or its [not …] (sp_probe_of, fused_probe.v).
struct SfPred {
	f     int
	op    int
	text  bool
	s     string    // a text field's literal
	lit   cx.DecFix // a numeric field's literal
	tree  &SfTree  = unsafe { nil }
	probe &SfProbe = unsafe { nil }
	flt   bool // a float field's comparison, its literal `lf` (cx-core-code#272)
	lf    f64
	boolf bool // a bool field read as the [where] itself (op 4: true kept; op 5: [not …], false kept)
	// a selection's [or] of conjunctions over several fields (cx-core-code#272, TPC-H q19's part
	// bands): each conjunction a list of this plan's own [where]s (no [or] of these in it); `f` is the
	// first one's first field (the plan report's), the rows any conjunction keeps are kept (sf_keep_ors)
	ors [][]SfPred
	// a comparison of a float-valued lookup with a float field or a number (fused_lookup_cmp.v,
	// cx-core-code#272 q15 / q17): `f` its key field, read after the fields' own [where]s (sf_keep_ors)
	lkc &SfLkCmp = unsafe { nil }
	// pres (cx-core-code#334, SQL's IS NULL / IS NOT NULL as the store writes them): [$present X]
	// (1: a row whose field `f` is present is kept) or [not [$present X]] (2: an absent one), X the
	// field `$r.F` or its absent-tolerant read [$map-get $r "F"] (sf_pres_of); read per row from the
	// column's presence bits after the fields' own [where]s (sf_keep_ors). A null cell is present.
	pres int
}

// SfTree is a selection's [where] over one field that is not one comparison (cx-core-code#163:
// q12's IN list, q16's !=): kind 0 a comparison of the field by `op` with `s` (text) or `lv` (a
// number's literal at the column's scale, read at plan time), 1 and, 2 or, 3 not of `kids`.
@[heap]
struct SfTree {
	kind int
	op   int
	s    string
	lv   i64
	lf   f64 // a float field's literal (cx-core-code#272)
	s2   string // a text test's second string: B of 'A followed by B' (op 3, cx-core-code#272)
	kids []&SfTree
}

// SfPlan is a filtered sum's plan: its [where]s and its yield's one or two fields.
struct SfPlan {
	preds []SfPred
	ya    int
	yb    int // the product's second field, or -1
}

// SfPart is one worker's sum over its chunks: none (bail) or the sum, the rows summed, and whether
// a term was negative.
struct SfPart {
mut:
	bail bool
	neg  bool
	acc  i64
	n    int
	passes int // the row loops run over the chunks
	terms  []f64 // a float yield's kept terms in row order, added by sum_filter_of (cx-core-code#272)
}

enum SfKind {
	int_
	dec
	text
	flt
}

fn sf_op(name string) int {
	return match name {
		'<' { 0 }
		'<=' { 1 }
		'>' { 2 }
		'=' { 4 }
		'!=' { 5 }
		else { 3 }
	}
}

@[inline]
fn sf_holds(op int, c int) bool {
	return match op {
		0 { c < 0 }
		1 { c <= 0 }
		2 { c > 0 }
		4 { c == 0 }
		5 { c != 0 }
		else { c >= 0 }
	}
}

// sf_elem answers a cx element literal `[NAME A B]` with no attributes, or none.
fn sf_elem(n cx.ProgramNode, names []string) ?cx.ProgramLiteral {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() !in names || l.slots().len != 0 || l.attrs().len != 0
		|| l.data_type() != '' || l.items().len != 2 {
		return none
	}
	return l
}

// sf_col_kind answers the kind of field `f`'s cells when every chunk's column is that kind (one
// decimal scale, at most 18), every cell present and valid; none otherwise.
fn sf_col_kind(l &cx.ShapedRecordList, f int) ?SfKind {
	mut k := SfKind.int_
	mut scale := i32(-1)
	for ci, ch in l.chunks {
		c := ch.col(f)
		if c.absent_count() != 0 || !c.all_valid() {
			return none
		}
		ck := c.kind()
		st := c.scalar_type()
		kk := if ck == .integer && st == .int_type {
			SfKind.int_
		} else if ck == .decimal128 && st == .decimal_type {
			SfKind.dec
		} else if (ck == .dict || ck == .utf8) && st == .string_type {
			SfKind.text
		} else if ck == .float64 && st == .float_type {
			SfKind.flt
		} else {
			return none
		}
		if ci == 0 {
			k = kk
		} else if kk != k {
			return none
		}
		if kk == .dec {
			s := c.decimal_scale()
			if s < 0 || s > 18 || (scale >= 0 && s != scale) {
				return none
			}
			scale = s
		}
	}
	return k
}

// sf_plan answers the plan of `f` over `l`, or none.
fn sf_plan(f cx.ProgramForComp, l &cx.ShapedRecordList, env &MatchEnv) ?SfPlan {
	if f.path.len != 0 || f.clauses.len < 2 || f.outer_form == .map || f.yield_form != .sequence {
		return none
	}
	if _ := f.yield_value {
		return none
	}
	c0 := f.clauses[0]
	if c0.kind != .generator || c0.bind == '' || c0.bind == '_' {
		return none
	}
	if _ := c0.pattern {
		return none
	}
	if _ := c0.expr {
		return none
	}
	if l.chunks.len == 0 || !l.chunks[0].is_records() {
		return none
	}
	keys := l.chunks[0].keys().map(it.key_value.string_value())
	for ch in l.chunks {
		if !ch.is_records() || ch.col_count() != keys.len {
			return none
		}
		ks := ch.keys()
		for i, e in ks {
			if e.key_type != .string_type || e.key_value.string_value() != keys[i] {
				return none
			}
		}
	}
	// env: a rebound not refuses a bool field's [not …] (sf_bool_field_of); probes and trees stay a
	// selection's ('=' not in sf_ordered_ops)
	preds := sf_where_preds(f.clauses[1..], c0.bind, keys, l, sf_ordered_ops, env) or { return none }
	mut ya := fl_field_of(f.yield, c0.bind, keys)
	mut yb := -1
	if ya < 0 {
		m := sf_elem(f.yield, ['*']) or { return none }
		ya = fl_field_of(m.items()[0], c0.bind, keys)
		yb = fl_field_of(m.items()[1], c0.bind, keys)
		if ya < 0 || yb < 0 {
			return none
		}
		ka := sf_col_kind(l, ya) or { return none }
		kb := sf_col_kind(l, yb) or { return none }
		if ka != kb || (ka != .dec && ka != .flt) {
			return none
		}
	} else {
		ky := sf_col_kind(l, ya) or { return none }
		if ky == .text {
			return none
		}
	}
	return SfPlan{
		preds: preds
		ya:    ya
		yb:    yb
	}
}

const sf_pow10 = [i64(1), 10, 100, 1000, 10000, 100000, 1000000, 10000000, 100000000, 1000000000,
	10000000000, 100000000000, 1000000000000, 10000000000000, 100000000000000, 1000000000000000,
	10000000000000000, 100000000000000000, 1000000000000000000]

// sf_dec_at answers row i's decimal mantissa of a decimal128 column's words, or none past the i64.
@[inline]
fn sf_dec_at(w &u64, i int) ?i64 {
	lo := unsafe { w[2 * i] }
	hi := unsafe { w[2 * i + 1] }
	if !((hi == 0 && lo >> 63 == 0) || (hi == ~u64(0) && lo >> 63 == 1 && lo != u64(1) << 63)) {
		return none
	}
	return i64(lo)
}

// sf_lit_at answers literal `d` as a mantissa at `scale`, or none (more digits after the point
// than the column has, or past the i64).
fn sf_lit_at(d cx.DecFix, scale i32) ?i64 {
	if d.scale > scale || d.mant > u64(max_i64) {
		return none
	}
	m := i64(d.mant)
	f := sf_pow10[scale - d.scale]
	if m > max_i64 / f {
		return none
	}
	v := m * f
	return if d.neg { -v } else { v }
}

// sf_cmp_text orders two strings by code point (their UTF-8 bytes' order).
@[inline]
fn sf_cmp_text(a string, b string) int {
	n := if a.len < b.len { a.len } else { b.len }
	r := unsafe { C.memcmp(a.str, b.str, n) }
	if r != 0 {
		return if r < 0 { -1 } else { 1 }
	}
	return if a.len < b.len {
		-1
	} else if a.len > b.len {
		1
	} else {
		0
	}
}

@[inline]
fn sf_cmp_f64(v f64, lv f64) int {
	return if v < lv {
		-1
	} else if v > lv {
		1
	} else {
		0
	}
}

@[inline]
fn sf_cmp_i64(v i64, lv i64) int {
	return if v < lv {
		-1
	} else if v > lv {
		1
	} else {
		0
	}
}

// SfCol is one field's [where]s hoisted for a chunk: its column, the cells' pointer and width,
// the dictionary's per-entry keep (every [where] on the field ANDed), or the literals at the
// column's scale. kind: 0 a dictionary, 1 plain strings, 2 ints, 3 decimals, 4 floats, 5 bools
// (cx-core-code#272: ops 4 keep a true cell, 5 a false one).
struct SfCol {
	col   &cx.Column = unsafe { nil }
	p     voidptr
	width int
mut:
	kind  int
	tab   []bool
	ops   []int
	lvs   []i64
	lfs   []f64 // a float column's literals (kind 4, cx-core-code#272)
	strs  []string
	trees  []&SfTree  // a selection's and / or / not trees over this field, read per row
	probes []&SfProbe // a selection's lookup-map probes by this field, read per row
}

// sf_cols_of answers chunk `ch`'s columns of plan `p`'s [where]s, one per field in first-appearance
// order with that field's comparisons, or none (a literal the column's scale cannot hold, a
// mantissa past the i64).
fn sf_cols_of(ch &cx.Chunk, p &SfPlan) ?[]SfCol {
	mut ts := SfTabs{
		off: true
	}
	return sf_cols_of_t(ch, p, mut ts)
}

// sf_cols_of_t is sf_cols_of on a worker that keeps its dictionaries' keep tables in `ts` — p's
// tables only (fused_dict_tab.v): a dictionary field whose table the worker made at an earlier
// chunk reads that one, and no entry is compared again.
fn sf_cols_of_t(ch &cx.Chunk, p &SfPlan, mut ts SfTabs) ?[]SfCol {
	mut cols := []SfCol{}
	mut at := map[int]int{}
	// per column: its field, and whether its table is one the worker had (then it is only read)
	mut cfs := []int{}
	mut hits := []bool{}
	for pd in p.preds {
		if pd.ors.len > 0 || !isnil(pd.lkc) || pd.pres != 0 {
			continue // an [or] over several fields, a lookup's comparison, a presence test: sf_keep_ors, after the fields' own [where]s
		}
		if pd.f !in at {
			c := ch.col(pd.f)
			mut sc := SfCol{
				col:   c
				p:     c.values_ptr()
				width: c.width()
			}
			mut hit := false
			if pd.boolf {
				sc.kind = 5
			} else if pd.text {
				if c.kind() == .dict {
					d := c.dictionary() or { return none }
					sc.kind = 0
					ti := ts.find(pd.f, d)
					if ti >= 0 {
						sc.tab = ts.tabs[ti]
						hit = true
						g_sf_tab_reuses++
					} else {
						sc.tab = []bool{len: d.len(), init: true}
					}
				} else {
					sc.kind = 1
				}
			} else if c.kind() == .integer {
				sc.kind = 2
			} else if c.kind() == .float64 {
				sc.kind = 4
			} else {
				sc.kind = 3
			}
			at[pd.f] = cols.len
			cols << sc
			cfs << pd.f
			hits << hit
		}
		k := at[pd.f]
		if cols[k].kind == 4 && (!isnil(pd.probe) || (isnil(pd.tree) && !pd.flt)) {
			return none // a float field's probe, or a comparison planned for another kind
		}
		if (cols[k].kind == 5) != pd.boolf || (pd.boolf && cols[k].col.kind() != .boolean) {
			return none // a bool field's [where] beside another use of the field, or no bool column here
		}
		if !isnil(pd.probe) {
			// a lookup map's probe: a dictionary's entries probed once each, any other column's
			// cells per row (sf_keep_col)
			if cols[k].kind == 0 {
				if hits[k] {
					continue
				}
				d := cols[k].col.dictionary() or { return none }
				for e in 0 .. d.len() {
					if cols[k].tab[e] && !sp_has_text(pd.probe, d.text_at(e)) {
						cols[k].tab[e] = false
					}
				}
			} else {
				cols[k].probes << pd.probe
			}
			continue
		}
		if !isnil(pd.tree) {
			// a selection's and / or / not tree: a dictionary's entries read once each, any other
			// column's cells per row (sf_keep_col)
			if cols[k].kind == 0 {
				if hits[k] {
					continue
				}
				d := cols[k].col.dictionary() or { return none }
				for e in 0 .. d.len() {
					if cols[k].tab[e] && !sf_tree_text(pd.tree, d.text_at(e)) {
						cols[k].tab[e] = false
					}
				}
			} else {
				cols[k].trees << pd.tree
			}
			continue
		}
		match cols[k].kind {
			0 {
				if hits[k] {
					continue
				}
				d := cols[k].col.dictionary() or { return none }
				for e in 0 .. d.len() {
					if cols[k].tab[e] && !sf_holds(pd.op, sf_cmp_text(d.text_at(e), pd.s)) {
						cols[k].tab[e] = false
					}
				}
			}
			1 {
				cols[k].ops << pd.op
				cols[k].strs << pd.s
			}
			2 {
				cols[k].ops << pd.op
				cols[k].lvs << sf_lit_at(pd.lit, 0)?
			}
			4 {
				cols[k].ops << pd.op
				cols[k].lfs << pd.lf
			}
			5 {
				cols[k].ops << pd.op
			}
			else {
				cols[k].ops << pd.op
				cols[k].lvs << sf_lit_at(pd.lit, cols[k].col.decimal_scale())?
			}
		}
	}
	// a table made at this chunk is the worker's for its later chunks of the same dictionary
	for k in 0 .. cols.len {
		if cols[k].kind == 0 && !hits[k] {
			d := cols[k].col.dictionary() or { continue }
			ts.put(cfs[k], d, cols[k].tab)
		}
	}
	return cols
}

// sf_keep_dense is sf_keep_col for an int field read by one probe with a direct table
// (SfProbe.dense) and no other [where]: each cell read at the column's width, its state by its
// offset from the table's least key (unsigned, so a key below it falls past the end), the keep
// read from a three-state table — no hash, no call per row.
@[direct_array_access]
fn sf_keep_dense(c &SfCol, ps &int, n int, all bool) int {
	pb := c.probes[0]
	d := unsafe { &u8(pb.dense.data) }
	dl := u64(pb.dense.len)
	lo := u64(pb.dmin)
	out := int(pb.neg)
	// the keep of a state: 0 no key (the probe's miss), 1 a present value, 2 an absent one
	kt := [out, 1 - out, out]!
	mut m := 0
	match c.width {
		1 {
			pi := unsafe { &i8(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < dl { kt[unsafe { d[off] }] } else { out }
			}
		}
		2 {
			pi := unsafe { &i16(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < dl { kt[unsafe { d[off] }] } else { out }
			}
		}
		4 {
			pi := unsafe { &i32(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < dl { kt[unsafe { d[off] }] } else { out }
			}
		}
		else {
			pi := unsafe { &i64(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(unsafe { pi[i] }) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < dl { kt[unsafe { d[off] }] } else { out }
			}
		}
	}
	return m
}

// sf_keep_bits is sf_keep_col for an int field read by one probe with a bit table (SfProbe.bits,
// piece 109) and no other [where]: each cell read at the column's width, its bit by its offset
// from the table's least key (unsigned, so a key below it falls past the end) — no hash, no slot
// walk and no call per row.
@[direct_array_access]
fn sf_keep_bits(c &SfCol, ps &int, n int, all bool) int {
	pb := c.probes[0]
	w := unsafe { &u64(pb.bits.data) }
	bl := pb.bspan
	lo := u64(pb.bmin)
	out := int(pb.neg)
	mut m := 0
	match c.width {
		1 {
			pi := unsafe { &i8(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < bl { int((unsafe { w[off >> 6] } >> (off & 63)) & 1) ^ out } else { out }
			}
		}
		2 {
			pi := unsafe { &i16(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < bl { int((unsafe { w[off >> 6] } >> (off & 63)) & 1) ^ out } else { out }
			}
		}
		4 {
			pi := unsafe { &i32(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < bl { int((unsafe { w[off >> 6] } >> (off & 63)) & 1) ^ out } else { out }
			}
		}
		else {
			pi := unsafe { &i64(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				off := u64(i64(unsafe { pi[i] })) - lo
				unsafe {
					ps[m] = i
				}
				m += if off < bl { int((unsafe { w[off >> 6] } >> (off & 63)) & 1) ^ out } else { out }
			}
		}
	}
	return m
}

// sf_keep_col narrows the selection `ps[0..n]` (row indexes in order; `all` = every row 0..n in
// place of it) to the rows field `c`'s [where]s keep, writing them back in place, and answers how
// many — no branch on a row's outcome: the index is written and the count moves by the keep. A
// decimal past the i64 sets `bad`.
@[direct_array_access]
fn sf_keep_col(c &SfCol, ps &int, n int, all bool, mut bad &int) int {
	mut m := 0
	match c.kind {
		0 {
			pt := unsafe { &bool(c.tab.data) }
			match c.width {
				1 {
					pi := unsafe { &u8(c.p) }
					for k in 0 .. n {
						i := if all { k } else { unsafe { ps[k] } }
						unsafe {
							ps[m] = i
						}
						m += int(unsafe { pt[pi[i]] })
					}
				}
				2 {
					pi := unsafe { &u16(c.p) }
					for k in 0 .. n {
						i := if all { k } else { unsafe { ps[k] } }
						unsafe {
							ps[m] = i
						}
						m += int(unsafe { pt[pi[i]] })
					}
				}
				else {
					pi := unsafe { &u32(c.p) }
					for k in 0 .. n {
						i := if all { k } else { unsafe { ps[k] } }
						unsafe {
							ps[m] = i
						}
						m += int(unsafe { pt[pi[i]] })
					}
				}
			}
		}
		1 {
			// cx-core-code#309 piece 88: a utf8 column's one text test (q13's), one sweep of its bytes
			if c.ops.len == 0 && c.probes.len == 0 && c.trees.len == 1 && !sf_find_off
				&& !g_sf_find_off && !sf_find_sweep_env_off && !g_sf_find_sweep_off
				&& c.col.kind() == .utf8 && !isnil(c.p) && sf_sweep_tree(c.trees[0]) {
				return sf_find_sweep(c.trees[0], unsafe { &i32(c.p) }, unsafe { &u8(c.col.bytes_ptr()) },
					ps, n, all)
			}
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				s := c.col.text_at(i)
				mut keep := 1
				for x in 0 .. c.ops.len {
					keep &= int(sf_holds(c.ops[x], sf_cmp_text(s, c.strs[x])))
				}
				for t in c.trees {
					keep &= int(sf_tree_text(t, s))
				}
				for pb in c.probes {
					keep &= int(sp_has_text(pb, s))
				}
				unsafe {
					ps[m] = i
				}
				m += keep
			}
		}
		2 {
			// cx-core-code#272: one probe with a direct table and nothing else (q11's German
			// suppliers) reads the cells by their width and the table by offset
			if c.ops.len == 0 && c.trees.len == 0 && c.probes.len == 1
				&& c.probes[0].dense.len > 0 && c.width in [1, 2, 4, 8] {
				return sf_keep_dense(c, ps, n, all)
			}
			// cx-core-code#309 piece 109: one probe with a bit table and nothing else (q09's green
			// parts) reads the cells by their width and a bit by offset
			if c.ops.len == 0 && c.trees.len == 0 && c.probes.len == 1
				&& c.probes[0].bits.len > 0 && c.width in [1, 2, 4, 8] {
				return sf_keep_bits(c, ps, n, all)
			}
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				v := c.col.int_value(i)
				mut keep := 1
				for x in 0 .. c.ops.len {
					keep &= int(sf_holds(c.ops[x], sf_cmp_i64(v, c.lvs[x])))
				}
				for t in c.trees {
					keep &= int(sf_tree_num(t, v))
				}
				for pb in c.probes {
					keep &= int(sp_has_int(pb, v))
				}
				unsafe {
					ps[m] = i
				}
				m += keep
			}
		}
		5 {
			// a bool column (cx-core-code#272): one bit per row, low bit first
			bp := unsafe { &u8(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				v := int((unsafe { bp[i >> 3] } >> u8(i & 7)) & 1)
				mut keep := 1
				for x in 0 .. c.ops.len {
					keep &= if c.ops[x] == 4 { v } else { 1 - v }
				}
				unsafe {
					ps[m] = i
				}
				m += keep
			}
		}
		4 {
			// a float column (cx-core-code#272): a NaN cell sets `bad` (the walker orders it)
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				v := c.col.float_value(i)
				bad += int(v != v)
				mut keep := 1
				for x in 0 .. c.ops.len {
					keep &= int(sf_holds(c.ops[x], sf_cmp_f64(v, c.lfs[x])))
				}
				for t in c.trees {
					keep &= int(sf_tree_flt(t, v))
				}
				unsafe {
					ps[m] = i
				}
				m += keep
			}
		}
		else {
			w := unsafe { &u64(c.p) }
			for k in 0 .. n {
				i := if all { k } else { unsafe { ps[k] } }
				lo := unsafe { w[2 * i] }
				hi := unsafe { w[2 * i + 1] }
				ok := (hi == 0 && lo >> 63 == 0)
					|| (hi == ~u64(0) && lo >> 63 == 1 && lo != u64(1) << 63)
				bad += int(!ok)
				v := i64(lo)
				mut keep := 1
				for x in 0 .. c.ops.len {
					keep &= int(sf_holds(c.ops[x], sf_cmp_i64(v, c.lvs[x])))
				}
				for t in c.trees {
					keep &= int(sf_tree_num(t, v))
				}
				unsafe {
					ps[m] = i
				}
				m += keep
			}
		}
	}
	return m
}

// sf_range sums the kept rows' yields of chunks [c_lo, c_hi): one loop over each chunk's rows for
// the first field's [where]s — a text field's by its dictionary's per-entry keep — writing the
// kept rows' indexes; each later field reads its cells at the rows still kept and narrows them; the
// yield reads the rows that remain. No branch decides on a row (sf_keep_col), so the rows' order
// in the data costs nothing.
fn sf_range(l &cx.ShapedRecordList, p &SfPlan, c_lo int, c_hi int) SfPart {
	mut part := SfPart{}
	mut sel := []int{}
	// a dictionary's keep table is made once for the range (fused_dict_tab.v)
	mut sftabs := sf_tabs_of()
	for ci in c_lo .. c_hi {
		ch := l.chunks[ci]
		rows := ch.rows
		cols := sf_cols_of_t(ch, p, mut sftabs) or {
			part.bail = true
			return part
		}
		if sel.len < rows {
			sel = []int{len: rows}
		}
		ps := unsafe { &int(sel.data) }
		mut bad := 0
		mut n := rows
		part.passes++
		for k in 0 .. cols.len {
			n = sf_keep_col(unsafe { &cols[k] }, ps, n, k == 0, mut &bad)
		}
		if bad != 0 {
			part.bail = true
			return part
		}
		n = sf_keep_ors(ch, p, ps, n, cols.len == 0) or {
			part.bail = true
			return part
		}
		ca := ch.col(p.ya)
		ykind := if ca.kind() == .float64 {
			if p.yb >= 0 { 3 } else { 4 }
		} else if p.yb >= 0 {
			0
		} else if ca.kind() == .integer {
			1
		} else {
			2
		}
		if ykind >= 3 {
			// a float yield (cx-core-code#272): the kept rows' terms, in row order
			cb := if p.yb >= 0 { ch.col(p.yb) } else { ca }
			for k in 0 .. n {
				i := unsafe { ps[k] }
				t := if ykind == 3 { ca.float_value(i) * cb.float_value(i) } else { ca.float_value(i) }
				part.terms << t
				part.n++
			}
			continue
		}
		wa := unsafe { &u64(ca.values_ptr()) }
		wb := if p.yb >= 0 { unsafe { &u64(ch.col(p.yb).values_ptr()) } } else { wa }
		for k in 0 .. n {
			i := unsafe { ps[k] }
			mut t := i64(0)
			match ykind {
				0 {
					a := sf_dec_at(wa, i) or {
						part.bail = true
						return part
					}
					b := sf_dec_at(wb, i) or {
						part.bail = true
						return part
					}
					t = checked_mul_i64(a, b) or {
						part.bail = true
						return part
					}
				}
				1 {
					t = ca.int_value(i)
				}
				else {
					t = sf_dec_at(wa, i) or {
						part.bail = true
						return part
					}
				}
			}
			if t < 0 {
				part.neg = true
			}
			part.acc = checked_add_i64(part.acc, t) or {
				part.bail = true
				return part
			}
			part.n++
		}
	}
	return part
}

// sum_filter_of answers the filtered sum of `l` by plan `p`, or none.
fn sum_filter_of(l &cx.ShapedRecordList, p &SfPlan) ?cx.Node {
	nch := l.chunks.len
	t := fused_workers(nch)
	mut parts := []SfPart{}
	if t == 1 {
		parts << sf_range(l, p, 0, nch)
	} else {
		// piece 78 (pool): the kept workers (fused_pool.v)
		parts = []SfPart{len: t}
		spp := unsafe { &SfPart(parts.data) }
		fw_run(t, fn [l, p, nch, t, spp] (w int) {
			unsafe {
				spp[w] = sf_range(l, p, nch * w / t, nch * (w + 1) / t)
			}
		})
	}
	mut acc := i64(0)
	mut n := 0
	mut neg := false
	for pt in parts {
		if pt.bail {
			return none
		}
		neg = neg || pt.neg
		g_fused_sum_filter_passes += u64(pt.passes)
		acc = checked_add_i64(acc, pt.acc)?
		n += pt.n
	}
	if l.chunks[0].col(p.ya).kind() == .float64 {
		// the walker's float lane: 0.0 plus each term, left to right in row order (the parts are
		// the chunk ranges in order)
		if n == 0 {
			return cx.mk_int(0)
		}
		// RULING SUM-270 (a): the kept terms in fixed blocks of 65,536, their sums in order
		mut tf := FBlockSum{}
		mut ti := 0
		for pt in parts {
			for x in pt.terms {
				tf.add(ti, x)
				ti++
			}
		}
		return cx.mk_float(tf.sum())
	}
	if neg && t > 1 {
		// a negative term: the walker's prefixes are the rows' in order, summed on one thread
		one := sf_range(l, p, 0, nch)
		if one.bail {
			return none
		}
		g_fused_sum_filter_passes += u64(one.passes)
		acc = one.acc
	}
	if n == 0 {
		return cx.mk_int(0)
	}
	if l.chunks[0].col(p.ya).kind() == .integer {
		return cx.mk_int(acc)
	}
	mut scale := l.chunks[0].col(p.ya).decimal_scale()
	if p.yb >= 0 {
		scale += l.chunks[0].col(p.yb).decimal_scale()
		if scale > 18 {
			return none
		}
	}
	return fl_dec_node(acc, scale)
}

// sum_filter_fuses reports whether eval_call's call `c` is `[$sum C]` with C a filtered
// comprehension sf_plan takes, written in place, and `sum` the builtin. It reads no value but the
// list's columns.
fn sum_filter_fuses(c &cx.ProgramCall, mut env MatchEnv) bool {
	if c.name != 'sum' || c.args().len != 1 || c.path().len != 0 || c.must_succeed()
		|| c.arg_labels().any(it != '') || c.args()[0] !is cx.ProgramForComp
		|| fused_name_rebound('sum', &env) || fused_off
		|| g_fused_force_off || !isnil(env.eval_budget)
		|| (!isnil(env.state) && env.state.strict) {
		return false
	}
	f := c.args()[0] as cx.ProgramForComp
	if f.path.len != 0 || f.clauses.len < 2 {
		return false
	}
	src := f.clauses[0].source or { return false }
	if src !is cx.ProgramBinding {
		return false
	}
	sb := src as cx.ProgramBinding
	if sb.path().len > 0 || sb.type_test() != '' {
		return false
	}
	sv := env.bind_get(sb.name) or { return false }
	l := sv.shaped_record_list() or { return false }
	if l.len() == 0 {
		return false
	}
	_ := sf_plan(f, l, &env) or {
		// cx-core-code#272 (q19): a selection whose [where]s read the comprehension's bindings
		_ := ss_plan(f, l, &env) or { return false }
		return true
	}
	return true
}

// eval_sum_filter answers a call sum_filter_fuses takes. Its own frame, reached by a bare return
// (eval_sum_column's note: eval_call's frame is the wasm build's recursion depth).
@[noinline]
fn eval_sum_filter(c &cx.ProgramCall, mut env MatchEnv) !cx.Node {
	f := c.args()[0] as cx.ProgramForComp
	sb := (f.clauses[0].source or { return eval_sum_column_own(c, mut env) }) as cx.ProgramBinding
	sv := env.bind_get(sb.name) or { return eval_sum_column_own(c, mut env) }
	l := sv.shaped_record_list() or { return eval_sum_column_own(c, mut env) }
	p := sf_plan(f, l, &env) or { return eval_sum_select(c, f, l, mut env) }
	r := sum_filter_of(l, &p) or { return eval_sum_column_own(c, mut env) }
	source, srcv := plan_source_of(f, mut env)
	if source != '' {
		mut pr := plan_run_begin(&cx.ProgramForComp{
			...f
		}, source, srcv)
		pr.fused = true
		pr.set(0, 'kernel', 'scan')
		pr.set(1, 'kernel', 'filter')
		keys := l.chunks[0].keys()
		mut cols := p.preds.map(keys[it.f].key_value.string_value())
		cols << keys[p.ya].key_value.string_value()
		if p.yb >= 0 {
			cols << keys[p.yb].key_value.string_value()
		}
		pr.columns = cols
		plan_record(mut pr, cx.mk_null())
	}
	g_fused_sum_filter_runs++
	g_fused_runs++
	return r
}

// sf_ordered_ops are the comparisons a filtered sum's [where] may make; sf_select_ops add the
// equality a selection's may (fused_select.v).
const sf_ordered_ops = ['<', '<=', '>', '>=']
const sf_select_ops = ['<', '<=', '>', '>=', '=', '!=']

// sf_tree_names are the boolean operators a selection's [where] tree may use (sf_tree_of).
const sf_tree_names = ['and', 'or', 'not']

// sf_where_preds is the plan of the [where]s `clauses` (every one a filter) over the records `bind`
// walks of list `l`, whose fields are `keys`: each a comparison named in `ops` of one field with a
// literal — a text field with a quoted string, an int field with an int, a decimal field with an
// int or a decimal of no more digits after the point than the column's — or none. A selection's
// (`ops` holding '=') may also be an and / or / not of such comparisons of one field (sf_tree_of),
// or — given the comprehension's `env` — a probe of a lookup map bound there (sp_probe_of).
fn sf_where_preds(clauses []cx.ProgramForClause, bind string, keys []string, l &cx.ShapedRecordList, ops []string, env &MatchEnv) ?[]SfPred {
	return sf_where_preds_x(clauses, bind, keys, l, ops, env, false)
}

// sf_where_preds_x is sf_where_preds that also plans a presence test (SfPred.pres, sf_pres_of) when
// `pres_ok` — for a caller whose every keep reads the plan through sf_keep_ors (fs_keep_chunk, the
// grouped scan's selection, fl_plan's): a pass that reads only sf_cols_of would keep every row.
fn sf_where_preds_x(clauses []cx.ProgramForClause, bind string, keys []string, l &cx.ShapedRecordList, ops []string, env &MatchEnv, pres_ok bool) ?[]SfPred {
	mut preds := []SfPred{}
	for c in clauses {
		if c.kind != .filter {
			return none
		}
		if _ := c.pattern {
			return none
		}
		e := c.expr or { return none }
		// cx-core-code#272: a bool field as the [where] (q14's [where $r.promo]), or its not
		if bf, want := sf_bool_field_of(e, bind, keys, l, env) {
			preds << SfPred{
				f:     bf
				op:    if want { 4 } else { 5 }
				boolf: true
			}
			continue
		}
		if pres_ok {
			if pf, keep := sf_pres_of(e, bind, keys, l, env) {
				preds << SfPred{
					f:    pf
					pres: keep
				}
				continue
			}
		}
		if '=' in ops {
			if pb, pf := sp_probe_of(e, bind, keys, l, env) {
				preds << SfPred{
					f:     pf
					text:  pb.text
					probe: pb
				}
				continue
			}
		}
		cmp := sf_elem(e, ops) or {
			if '=' !in ops {
				return none
			}
			if t, fi := sf_tree_of(e, bind, keys, l, -1, env) {
				preds << SfPred{
					f:    fi
					text: (sf_col_kind(l, fi)?) == .text
					tree: t
				}
				continue
			}
			ors := sf_ors_of(e, bind, keys, l, ops, env)?
			preds << SfPred{
				f:   ors[0][0].f
				ors: ors
			}
			continue
		}
		if lk := sf_lkcmp_of(cmp, bind, keys, l, env) {
			preds << SfPred{
				f:   lk.kf
				lkc: lk
			}
			continue
		}
		fi := fl_field_of(cmp.items()[0], bind, keys)
		if fi >= 0 && cmp.items()[1] is cx.ProgramBinding {
			// cx-core-code#272 (q22's [where [> $c.c_acctbal $mean]]): a float field against a name
			// the comprehension does not bind, holding a number — read once here, as a literal
			preds << SfPred{
				f:   fi
				op:  sf_op(cmp.name())
				flt: true
				lf:  sf_flt_bound(cmp.items()[1] as cx.ProgramBinding, bind, l, fi, env)?
			}
			continue
		}
		if fi < 0 || cmp.items()[1] !is cx.ProgramLiteral {
			return none
		}
		lit := cmp.items()[1] as cx.ProgramLiteral
		k0 := sf_col_kind(l, fi) or { return none }
		if k0 == .text {
			if lit.kind != .string_lit {
				return none
			}
			preds << SfPred{
				f:    fi
				op:   sf_op(cmp.name())
				text: true
				s:    lit.str_val()
			}
			continue
		}
		if k0 == .flt {
			preds << SfPred{
				f:   fi
				op:  sf_op(cmp.name())
				flt: true
				lf:  sf_flt_lit(lit)?
			}
			continue
		}
		mut d := cx.DecFix{}
		if lit.kind == .int_lit {
			if lit.int_val() == min_i64 {
				return none
			}
			d = cx.DecFix{
				neg:  lit.int_val() < 0
				mant: if lit.int_val() < 0 { u64(-lit.int_val()) } else { u64(lit.int_val()) }
			}
		} else if lit.kind == .decimal_lit && k0 == .dec {
			d = cx.cx_exact_fix_of_image(lit.str_val()) or { return none }
		} else {
			return none
		}
		preds << SfPred{
			f:   fi
			op:  sf_op(cmp.name())
			lit: d
		}
	}
	return preds
}

// sf_ors_of answers a selection's [where] `e` that is an [or] of conjunctions over several fields
// (cx-core-code#272, TPC-H q19: [or [and [= $p.p_brand "Brand#12"] [$present [$map:get $sm
// $p.p_container]] [>= $p.p_size 1] [<= $p.p_size 5]] …]) as each kid's [where]s — an [and]'s
// items, or the kid itself — planned as sf_where_preds plans a comprehension's, or none (a kid any
// of whose parts is no selection [where], or is itself such an [or]). Every part is a comparison,
// a text test or a lookup probe, none of which can fail or bind, so reading every kid of every row
// answers what the walker's short-circuit [or] / [and] answer.
fn sf_ors_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, ops []string, env &MatchEnv) ?[][]SfPred {
	b := sf_elem_bool(e, ['or'], 2)?
	mut ors := [][]SfPred{cap: b.items().len}
	for it in b.items() {
		parts := if a := sf_elem_bool(it, ['and'], 2) { a.items() } else { [it] }
		mut cls := []cx.ProgramForClause{cap: parts.len}
		for pt in parts {
			cls << cx.ProgramForClause{
				kind: .filter
				expr: pt
			}
		}
		ps := sf_where_preds(cls, bind, keys, l, ops, env)?
		if ps.len == 0 || ps.any(it.ors.len > 0) {
			return none
		}
		ors << ps
	}
	return ors
}

// sf_pred_fields answers the fields [where] `pd` reads: its own, or every conjunction's of an [or].
fn sf_pred_fields(pd SfPred) []int {
	if !isnil(pd.lkc) {
		return if pd.lkc.ff >= 0 && pd.lkc.ff != pd.f { [pd.f, pd.lkc.ff] } else { [pd.f] }
	}
	if pd.ors.len == 0 {
		return [pd.f]
	}
	mut fs := []int{}
	for conj in pd.ors {
		for q in conj {
			if q.f !in fs {
				fs << q.f
			}
		}
	}
	return fs
}

// sf_keep_ors narrows the selection `ps[0..n]` (`all`: every row of chunk `ch`, ps not yet
// written) by plan `p`'s [or]s over several fields (sf_ors_of): for each, every conjunction's
// [where]s narrow a copy of the selection by the fields' kernels (sf_cols_of / sf_keep_col), a row
// any conjunction keeps is marked, and the selection keeps its marked rows in order. Answers the
// rows kept (n itself when the plan has no such [or]); a lookup's comparison (SfPred.lkc,
// fused_lookup_cmp.v) narrows them the same way, row by row. None — a cell a kernel cannot read (a
// decimal past the i64, a NaN), which bails the chunk as the fields' own [where]s do.
@[direct_array_access]
fn sf_keep_ors(ch &cx.Chunk, p &SfPlan, ps &int, n int, all bool) ?int {
	mut m := n
	mut first := all
	for pd in p.preds {
		if pd.pres != 0 {
			// a presence test (cx-core-code#334): the field's presence bit, row by row
			c := ch.col(pd.f)
			want := pd.pres == 1
			mut w := 0
			cnt := if first { ch.rows } else { m }
			for k in 0 .. cnt {
				i := if first { k } else { unsafe { ps[k] } }
				unsafe {
					ps[w] = i
				}
				w += int(c.present_at(i) == want)
			}
			m = w
			first = false
			continue
		}
		if !isnil(pd.lkc) {
			// a lookup's comparison (fused_lookup_cmp.v): read per row, an undecided row bails
			mut w := 0
			cnt := if first { ch.rows } else { m }
			for k in 0 .. cnt {
				i := if first { k } else { unsafe { ps[k] } }
				r := sf_lkcmp_row(pd.lkc, ch, i)
				if r == 2 {
					return none
				}
				unsafe {
					ps[w] = i
				}
				w += r
			}
			m = w
			first = false
			continue
		}
		if pd.ors.len == 0 {
			continue
		}
		mut mark := []bool{len: ch.rows}
		mut tmp := []int{len: ch.rows}
		tp := unsafe { &int(tmp.data) }
		for conj in pd.ors {
			sub := SfPlan{
				preds: conj
				ya:    -1
				yb:    -1
			}
			cols := sf_cols_of(ch, &sub)?
			if !first {
				unsafe { vmemcpy(tp, ps, m * int(sizeof(int))) }
			}
			mut k2 := m
			mut bad := 0
			for k in 0 .. cols.len {
				k2 = sf_keep_col(unsafe { &cols[k] }, tp, k2, first && k == 0, mut &bad)
			}
			if bad != 0 {
				return none
			}
			// cx-core-code#272 (q19's [= $b "Brand#12"] of a text lookup): a lookup's comparison in
			// the conjunction narrows the rows its fields keep, row by row; an undecided row bails
			mut filled := !(first && cols.len == 0)
			for q in conj {
				if isnil(q.lkc) {
					continue
				}
				if !filled {
					for i in 0 .. ch.rows {
						unsafe {
							tp[i] = i
						}
					}
					k2 = ch.rows
					filled = true
				}
				mut w := 0
				for k in 0 .. k2 {
					i := unsafe { tp[k] }
					r := sf_lkcmp_row(q.lkc, ch, i)
					if r == 2 {
						return none
					}
					unsafe {
						tp[w] = i
					}
					w += r
				}
				k2 = w
			}
			for k in 0 .. k2 {
				mark[unsafe { tp[k] }] = true
			}
		}
		mut w := 0
		if first {
			for i in 0 .. ch.rows {
				unsafe {
					ps[w] = i
				}
				w += int(mark[i])
			}
		} else {
			for k in 0 .. m {
				i := unsafe { ps[k] }
				unsafe {
					ps[w] = i
				}
				w += int(mark[i])
			}
		}
		m = w
		first = false
	}
	return m
}

// sf_elem_bool answers a cx element literal `[NAME …]` named in `names` with no attributes and at
// least `min` items, or none.
fn sf_elem_bool(n cx.ProgramNode, names []string, min int) ?cx.ProgramLiteral {
	if n !is cx.ProgramLiteral {
		return none
	}
	l := n as cx.ProgramLiteral
	if l.kind != .cx_element || l.name() !in names || l.slots().len != 0 || l.attrs().len != 0
		|| l.data_type() != '' || l.items().len < min {
		return none
	}
	return l
}

// sf_pres_of answers a [where] that tests a field of the records `bind` walks for presence —
// [$present X] (1) or [not [$present X]] (2), X `$bind.F` or [$map-get $bind "F"]
// (fl_tolerant_field_of) — as the field and that kind (SfPred.pres), or none (cx-core-code#334: the
// store's IS NULL / IS NOT NULL). [$present] answers false for the absence only: a null cell, ""
// and every other value are present (invoke_builtin_arm_present), so the column's presence bit is
// the answer. `$bind.F` over a record without F refuses ('no member'), so that form is planned only
// when no chunk's column has an absent cell (then every row is present); the tolerant read
// answers the absence there, never an error.
fn sf_pres_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(int, int) {
	mut x := e
	mut keep := 1
	if nt := sf_elem_bool(e, ['not'], 1) {
		if nt.items().len != 1 || sp_rebound('not', env) {
			return none
		}
		x = nt.items()[0]
		keep = 2
	}
	pc := sp_call(x, ['present', '\$present'], 1) or { return none }
	if sp_rebound('present', env) {
		return none
	}
	mut f := fl_field_of(pc.args()[0], bind, keys)
	if f >= 0 {
		for ch in l.chunks {
			if f >= ch.col_count() || ch.col(f).absent_count() != 0 {
				return none
			}
		}
		return f, keep
	}
	f = fl_tolerant_field_of(pc.args()[0], bind, keys, env)
	if f < 0 {
		return none
	}
	for ch in l.chunks {
		if f >= ch.col_count() {
			return none
		}
	}
	return f, keep
}

// sf_tree_of answers a selection's [where] `e` as an and / or / not of comparisons (sf_select_ops)
// of ONE field of the records `bind` walks with literals, and that field (`field` is the one the
// tree has read so far, -1 for none) — a text field's literals quoted strings, a number's ints or (a decimal field's)
// decimals its scale holds, read at the column's scale here — or none (another shape, a second
// field, a literal of another kind). Given the comprehension's `env`, a leaf may also be a text
// test of a text field by a quoted string (sf_text_test_of, cx-core-code#272).
fn sf_tree_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, field int, env &MatchEnv) ?(&SfTree, int) {
	if tt, tf := sf_text_test_of(e, bind, keys, l, env) {
		if field >= 0 && tf != field {
			return none
		}
		return tt, tf
	}
	if cmp := sf_elem(e, sf_select_ops) {
		fi := fl_field_of(cmp.items()[0], bind, keys)
		if fi < 0 || (field >= 0 && fi != field) || cmp.items()[1] !is cx.ProgramLiteral {
			return none
		}
		lit := cmp.items()[1] as cx.ProgramLiteral
		k0 := sf_col_kind(l, fi)?
		if k0 == .text {
			if lit.kind != .string_lit {
				return none
			}
			return &SfTree{
				op: sf_op(cmp.name())
				s:  lit.str_val()
			}, fi
		}
		if k0 == .flt {
			return &SfTree{
				op: sf_op(cmp.name())
				lf: sf_flt_lit(lit)?
			}, fi
		}
		mut d := cx.DecFix{}
		if lit.kind == .int_lit {
			if lit.int_val() == min_i64 {
				return none
			}
			d = cx.DecFix{
				neg:  lit.int_val() < 0
				mant: if lit.int_val() < 0 { u64(-lit.int_val()) } else { u64(lit.int_val()) }
			}
		} else if lit.kind == .decimal_lit && k0 == .dec {
			d = cx.cx_exact_fix_of_image(lit.str_val())?
		} else {
			return none
		}
		scale := if k0 == .dec { l.chunks[0].col(fi).decimal_scale() } else { i32(0) }
		return &SfTree{
			op: sf_op(cmp.name())
			lv: sf_lit_at(d, scale)?
		}, fi
	}
	if b := sf_elem_bool(e, ['and', 'or'], 2) {
		mut kids := []&SfTree{cap: b.items().len}
		mut f := field
		for it in b.items() {
			k, kf := sf_tree_of(it, bind, keys, l, f, env)?
			kids << k
			f = kf
		}
		return &SfTree{
			kind: if b.name() == 'and' { 1 } else { 2 }
			kids: kids
		}, f
	}
	if b := sf_elem_bool(e, ['not'], 1) {
		if b.items().len != 1 {
			return none
		}
		k, kf := sf_tree_of(b.items()[0], bind, keys, l, field, env)?
		return &SfTree{
			kind: 3
			kids: [k]
		}, kf
	}
	return none
}

// sf_tree_text answers whether text `s` meets tree `t`.
fn sf_tree_text(t &SfTree, s string) bool {
	return match t.kind {
		0 { sf_holds(t.op, sf_cmp_text(s, t.s)) }
		1 { t.kids.all(sf_tree_text(it, s)) }
		2 { t.kids.any(sf_tree_text(it, s)) }
		3 { !sf_tree_text(t.kids[0], s) }
		else { if t.op == 3 { sf_text_then(s, t.s, t.s2) } else { sf_text_test(t.op, s, t.s) } }
	}
}

// sf_text_tests are the text tests a selection's [where] may make of a text field by a quoted
// string (SfTree kind 4, its op the index here): the builtin [$contains], and cx-stdlib/strings'
// starts-with and ends-with through the import alias — each a byte test, as the walker's
// (invoke_builtin's contains, str-starts-with, str-ends-with: s.contains / starts_with / ends_with).
const sf_text_tests = ['contains', 'starts-with', 'ends-with']

// sf_text_test answers text test `op` (sf_text_tests) of text `s` by `lit`.
@[inline]
fn sf_text_test(op int, s string, lit string) bool {
	return match op {
		0 {
			if sf_find_off || g_sf_find_off {
				s.contains(lit)
			} else {
				// string.contains: an empty literal is held by every text
				lit.len == 0 || sf_find(s.str, s.len, lit) >= 0
			}
		}
		1 { s.starts_with(lit) }
		else { s.ends_with(lit) }
	}
}

// g_sf_find_off (a test's) and sf_find_off (CX_FUSED_TEXT_FIND=0): the text tests search through
// string.index / string.contains, as before (cx-core-code#309, fused_text_find_test.v; a
// measurement reads both).
__global g_sf_find_off = false

const sf_find_off = os.getenv('CX_FUSED_TEXT_FIND') == '0'

// sf_find answers the byte index of the first occurrence of `p` in the `n` bytes at `s` —
// string.index's answer — or -1: none, an empty `p`, a `p` longer than the text. The literal's
// first byte is located by memchr and the rest compared in place (cx-core-code#309: string.index
// prepares a prefix table for every text it searches and steps a byte at a time — half of TPC-H
// q13's scan at SF1, 1.5 million comments searched for "special").
//
// cx-core-code#309: the byte memchr locates is the literal's rarest (sf_find_pivot), at its offset
// k: each stop is a candidate start (the stop less k), in increasing order, so the first whose
// bytes match is the first occurrence (q13's "special" by its 'p': its 's' is among the commonest
// bytes of TPC-H's comments, and memchr stopped at most of a comment's words — 40 of the selection
// workers' 66 ms at SF1, cell box-p-cea29, W/sym29).
@[direct_array_access]
fn sf_find(s &u8, n int, p string) int {
	m := p.len
	if m == 0 || m > n || isnil(s) {
		return -1
	}
	last := n - m
	k := sf_find_pivot(p)
	unsafe {
		c := p.str[k]
		mut i := 0
		for i <= last {
			q := C.memchr(s + i + k, c, usize(last - i + 1))
			if isnil(q) {
				return -1
			}
			i = int(u64(q) - u64(s)) - k
			if m == 1 || C.memcmp(s + i, p.str, usize(m)) == 0 {
				return i
			}
			i++
		}
	}
	return -1
}

// g_sf_find_rare_off (a test's) and sf_find_rare_off (CX_FUSED_FIND_RARE=0): sf_find locates a
// literal by its first byte, as before (cx-core-code#309, fused_find_rare_test.v; a measurement
// reads both).
__global g_sf_find_rare_off = false

const sf_find_rare_off = os.getenv('CX_FUSED_FIND_RARE') == '0'

// sf_byte_common lists the bytes of English text commonest first; sf_byte_rank is each byte's
// commonness by it (the space 27 .. 'z' 1; a byte not listed 0, the rarest).
const sf_byte_common = ' etaoinsrhldcumfpgwybvkxjqz'

const sf_byte_rank = sf_byte_rank_make()

fn sf_byte_rank_make() []u8 {
	mut r := []u8{len: 256}
	for i in 0 .. sf_byte_common.len {
		r[sf_byte_common[i]] = u8(sf_byte_common.len - i)
	}
	return r
}

// sf_find_pivot answers the offset in `p` (not empty) of the byte sf_find locates: the rarest by
// sf_byte_rank, the first of equal ranks; 0 with the switch off.
@[direct_array_access; inline]
fn sf_find_pivot(p string) int {
	if sf_find_rare_off || g_sf_find_rare_off || p.len < 2 {
		return 0
	}
	mut k := 0
	mut best := sf_byte_rank[p[0]]
	for j in 1 .. p.len {
		r := sf_byte_rank[p[j]]
		if r < best {
			best = r
			k = j
		}
	}
	return k
}

// sf_text_then answers whether text `s` holds `a` (not empty) and, after a's first occurrence,
// `b` — what q13's and q16's [?let [= $ps [$str:split-limit F A 1]] [and [= [$count $ps] 2]
// [$contains [$nth $ps 2] B]]] answers: str_split_limit's one split at the first A gives two
// segments exactly when A occurs (an empty text gives ['']), the second the text after it.
@[inline]
fn sf_text_then(s string, a string, b string) bool {
	if sf_find_off || g_sf_find_off {
		i := s.index(a) or { return false }
		return s[i + a.len..].contains(b)
	}
	// the text after A's first occurrence, searched where it lies (no copy of it)
	i := sf_find(s.str, s.len, a)
	if i < 0 {
		return false
	}
	return b.len == 0 || unsafe { sf_find(s.str + i + a.len, s.len - i - a.len, b) } >= 0
}

// g_sf_find_sweeps counts the selections whose one text test sf_find_sweep answered (piece 88,
// fused_find_sweep_test.v). sf_find_sweep_env_off (CX_FUSED_FIND_SWEEP=0) and g_sf_find_sweep_off
// (a test's): a row at a time (sf_tree_text), as before (cx-core-code#309; a measurement reads both).
__global g_sf_find_sweeps = u64(0)
__global g_sf_find_sweep_off = false

const sf_find_sweep_env_off = os.getenv('CX_FUSED_FIND_SWEEP') == '0'

// sf_sweep_tree reports whether tree `t` is one text test sf_find_sweep answers — [$contains F A]
// (op 0) or 'A, then B after it' (op 3) — or the [not] of one.
fn sf_sweep_tree(t &SfTree) bool {
	x := if t.kind == 3 && t.kids.len == 1 { t.kids[0] } else { t }
	return x.kind == 4 && (x.op == 0 || x.op == 3)
}

// sf_sweep_pivot answers the offset in `a` (not empty) of the byte sf_sweep_next locates: the
// rarest of a's bytes in the first 4,096 of the `n` bytes at `p` (the texts swept), sf_find_pivot's
// byte among equals. Any byte finds the same occurrences; a rare one stops memchr least.
@[direct_array_access]
fn sf_sweep_pivot(a string, p &u8, n int) int {
	mut k := sf_find_pivot(a)
	if a.len < 2 || n <= 0 {
		return k
	}
	mut cnt := [256]u32{}
	w := if n < 4096 { n } else { 4096 }
	for j in 0 .. w {
		cnt[unsafe { p[j] }]++
	}
	mut best := cnt[a[k]]
	for j in 0 .. a.len {
		if cnt[a[j]] < best {
			best = cnt[a[j]]
			k = j
		}
	}
	return k
}

// sf_sweep_next answers the first i in [from, end - a.len] where the bytes at `b` + i are `a` (not
// empty), or -1: sf_find's search, its pivot a's byte at offset k, over the buffer rather than a text.
@[direct_array_access]
fn sf_sweep_next(b &u8, from int, end int, a string, k int) int {
	m := a.len
	last := end - m
	mut i := from
	unsafe {
		c := a.str[k]
		for i <= last {
			q := C.memchr(b + i + k, c, usize(last - i + 1))
			if isnil(q) {
				return -1
			}
			i = int(u64(q) - u64(b)) - k
			if m == 1 || C.memcmp(b + i, a.str, usize(m)) == 0 {
				return i
			}
			i++
		}
	}
	return -1
}

// sf_find_sweep narrows the selection `ps[0..n]` (row indexes in order; `all` = every row 0..n) of a
// utf8 column — its texts end to end in `bytes`, row i's between offs[i] and offs[i + 1] — to the
// rows text test tree `t` (sf_sweep_tree) keeps, as sf_keep_col does, and answers how many. One
// sweep of the selection's bytes: the next occurrence of A at or after a row's start, found once
// and kept until a row passes it (a row before it holds none); an occurrence that runs past its
// row's end is none of that row's (every later start in the row runs past too), and a row's first
// occurrence is the first in it — sf_find's answer for the row's text (cx-core-code#309 piece 88:
// q13 searched each of 1.5 million comments alone, a memchr call for each pivot byte and one more
// to the text's end). B after A is searched in the row, as sf_text_then does.
@[direct_array_access]
fn sf_find_sweep(t &SfTree, offs &i32, bytes &u8, ps &int, n int, all bool) int {
	g_sf_find_sweeps++
	if n <= 0 {
		return 0
	}
	neg := t.kind == 3
	leaf := if neg { t.kids[0] } else { t }
	a := leaf.s
	b := leaf.s2
	then := leaf.op == 3
	m := a.len
	first := if all { 0 } else { unsafe { ps[0] } }
	lastr := if all { n - 1 } else { unsafe { ps[n - 1] } }
	slo := int(unsafe { offs[first] })
	shi := int(unsafe { offs[lastr + 1] })
	k := if m > 0 { sf_sweep_pivot(a, unsafe { bytes + slo }, shi - slo) } else { 0 }
	mut hit := -1
	mut from := -1 // the start `hit` was searched from; -1: not yet
	mut out := 0
	for j in 0 .. n {
		i := if all { j } else { unsafe { ps[j] } }
		lo := int(unsafe { offs[i] })
		hi := int(unsafe { offs[i + 1] })
		mut leafv := false
		if m == 0 {
			// sf_text_test: an empty literal is held by every text; sf_text_then: sf_find finds none
			leafv = !then
		} else {
			if from < 0 || (hit >= 0 && hit < lo) {
				hit = sf_sweep_next(bytes, lo, shi, a, k)
				from = lo
			}
			if hit >= 0 && hit + m <= hi {
				leafv = if then {
					b.len == 0 || unsafe { sf_find(bytes + hit + m, hi - hit - m, b) } >= 0
				} else {
					true
				}
			}
		}
		unsafe {
			ps[out] = i
		}
		out += int(leafv != neg)
	}
	return out
}

// sf_text_test_of answers [where] leaf `e` as a text test (sf_text_tests) of a text field of the
// records `bind` walks by a quoted string — [$contains $p.p_name "green"] (TPC-H q9),
// [$str:starts-with $p.p_name "forest"] (q20), [$str:ends-with $p.p_type "BRASS"] (q2) — and that
// field, or none: no `env`, another call, a rebound name, an alias that is not cx-stdlib/strings, an
// argument that is no field of a text column with every cell present, a literal that is no string.
fn sf_text_test_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(&SfTree, int) {
	if isnil(env) {
		return none
	}
	if e is cx.ProgramDirective {
		return sf_text_then_of(e, bind, keys, l, env)
	}
	c := sp_call(e, [], 2) or { return none }
	mut op := -1
	if c.name in ['contains', '\$contains'] {
		if sp_rebound('contains', env) {
			return none
		}
		op = 0
	} else if sp_is_lib_fn(c.name, 'cx-stdlib/strings', 'starts-with', env) {
		op = 1
	} else if sp_is_lib_fn(c.name, 'cx-stdlib/strings', 'ends-with', env) {
		op = 2
	} else {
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
	return &SfTree{
		kind: 4
		op:   op
		s:    lit.str_val()
	}, f
}

// sf_tree_num answers whether value `v` (an int, or a decimal's mantissa at the column's scale)
// meets tree `t`.
fn sf_tree_num(t &SfTree, v i64) bool {
	return match t.kind {
		0 { sf_holds(t.op, sf_cmp_i64(v, t.lv)) }
		1 { t.kids.all(sf_tree_num(it, v)) }
		2 { t.kids.any(sf_tree_num(it, v)) }
		3 { !sf_tree_num(t.kids[0], v) }
		else { false } // a text test (kind 4) is planned on text fields only
	}
}

// sf_flt_lit answers the literal a float field compares with (cx-core-code#272): a float literal,
// or an int literal of at most 2^53 in magnitude (exact in an f64, as the walker widens it); none
// for another (a decimal: no ruled bridge between the lanes).
fn sf_flt_lit(lit cx.ProgramLiteral) ?f64 {
	if lit.kind == .float_lit && lit.data_type() == '' {
		return lit.flt_val()
	}
	if lit.kind == .int_lit && lit.int_val() >= -(i64(1) << 53) && lit.int_val() <= (i64(1) << 53) {
		return f64(lit.int_val())
	}
	return none
}

// sf_flt_bound answers the number name `b` holds in `env` as a float field `fi`'s literal
// (cx-core-code#272, q22's [> $c.c_acctbal $mean]): a float that is no NaN, or an int of at most
// 2^53 in magnitude (as sf_flt_lit takes an int literal), when field `fi` is a float column and `b`
// is a plain name other than the records' own; none otherwise (another kind of value or field, a
// path, a type test). The comprehension's [where]s planned here bind nothing, and a [where] that
// reads a grouped pass's own binding never reaches sf_where_preds, so the name holds one value for
// the whole pass.
fn sf_flt_bound(b cx.ProgramBinding, bind string, l &cx.ShapedRecordList, fi int, env &MatchEnv) ?f64 {
	if isnil(env) || b.name == bind || b.path().len > 0 || b.type_test() != '' || b.is_rest() {
		return none
	}
	if (sf_col_kind(l, fi)?) != .flt {
		return none
	}
	v := env.bind_get(b.name)?
	if v.is_float() {
		x := v.float_value()
		if x != x {
			return none
		}
		return x
	}
	if v.is_int() {
		i := v.int_value()
		if i >= -(i64(1) << 53) && i <= (i64(1) << 53) {
			return f64(i)
		}
	}
	return none
}

// sf_tree_flt answers whether float `v` meets tree `t` (cx-core-code#272).
fn sf_tree_flt(t &SfTree, v f64) bool {
	return match t.kind {
		0 { sf_holds(t.op, sf_cmp_f64(v, t.lf)) }
		1 { t.kids.all(sf_tree_flt(it, v)) }
		2 { t.kids.any(sf_tree_flt(it, v)) }
		3 { !sf_tree_flt(t.kids[0], v) }
		else { false } // a text test (kind 4) is planned on text fields only
	}
}

// sf_text_then_of answers [where] leaf `d` as TPC-H q13's / q16's 'A followed by B' text test of a
// text field by quoted strings as the colbars kit writes it (SfTree kind 4, op 3),
//
//   [?let [= $ps [$str:split-limit $o.F "A" 1]] [and [= [$count $ps] 2] [$contains [$nth $ps 2] "B"]]]
//
// and that field, or none: another shape (a step on the let, a second binding, another limit,
// count or index, an empty A, a needle that is no quoted string), a rebound count, nth, contains or
// and, an alias that is not cx-stdlib/strings, a field that is no text column with every cell
// present.
fn sf_text_then_of(d cx.ProgramDirective, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(&SfTree, int) {
	if d.name != 'let' || d.path().len > 0 || d.slots().len != 2 || d.slots().any(it.kind != .positional) {
		return none
	}
	for nm in ['count', 'nth', 'contains', 'and'] {
		if sp_rebound(nm, env) {
			return none
		}
	}
	name, v := binding_clause(d.slots()[0].value) or { return none }
	if name == bind {
		return none
	}
	sc := sp_call(v, [], 3) or { return none }
	if !sp_is_lib_fn(sc.name, 'cx-stdlib/strings', 'split-limit', env) {
		return none
	}
	f := fl_field_of(sc.args()[0], bind, keys)
	if f < 0 || (sf_col_kind(l, f) or { return none }) != .text {
		return none
	}
	a := sf_str_lit(sc.args()[1])?
	if a.len == 0 || (sf_int_lit(sc.args()[2])?) != 1 {
		return none
	}
	body := sf_elem_bool(d.slots()[1].value, ['and'], 2)?
	if body.items().len != 2 {
		return none
	}
	eq := sf_elem(body.items()[0], ['='])?
	cc := sp_call(eq.items()[0], ['count', '\$count'], 1)?
	if !sf_is_bare(cc.args()[0], name) || (sf_int_lit(eq.items()[1])?) != 2 {
		return none
	}
	hc := sp_call(body.items()[1], ['contains', '\$contains'], 2)?
	nc := sp_call(hc.args()[0], ['nth', '\$nth'], 2)?
	if !sf_is_bare(nc.args()[0], name) || (sf_int_lit(nc.args()[1])?) != 2 {
		return none
	}
	b := sf_str_lit(hc.args()[1])?
	return &SfTree{
		kind: 4
		op:   3
		s:    a
		s2:   b
	}, f
}

// sf_str_lit answers a quoted string literal's text, or none.
fn sf_str_lit(n cx.ProgramNode) ?string {
	if n is cx.ProgramLiteral && n.kind == .string_lit {
		return n.str_val()
	}
	return none
}

// sf_int_lit answers an int literal's value, or none.
fn sf_int_lit(n cx.ProgramNode) ?i64 {
	if n is cx.ProgramLiteral && n.kind == .int_lit && n.data_type() == '' {
		return n.int_val()
	}
	return none
}

// sf_is_bare reports whether `n` is the bare binding `name` (no path, no type test).
fn sf_is_bare(n cx.ProgramNode, name string) bool {
	if n is cx.ProgramBinding {
		return n.name == name && n.path().len == 0 && n.type_test() == '' && !n.is_rest()
	}
	return false
}

// sf_bool_field_of answers [where] `e` as a bool field of the records `bind` walks — q14's
// [where $r.promo] — and true, or its [not …] and false; none for another shape, a rebound not, or
// a field whose column is not bool with every cell present and valid in every chunk.
fn sf_bool_field_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?(int, bool) {
	mut x := e
	mut want := true
	if nt := sf_elem_bool(e, ['not'], 1) {
		if nt.items().len != 1 || isnil(env) || sp_rebound('not', env) {
			return none
		}
		x = nt.items()[0]
		want = false
	}
	if x !is cx.ProgramBinding {
		return none
	}
	f := fl_field_of(x, bind, keys)
	if f < 0 {
		return none
	}
	for ch in l.chunks {
		c := ch.col(f)
		if c.kind() != .boolean || c.scalar_type() != .bool_type || c.absent_count() != 0
			|| !c.all_valid() {
			return none
		}
	}
	return f, want
}
