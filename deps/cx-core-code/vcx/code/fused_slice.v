module code

import cx

// fused_slice.v — a text slice as a kernel (cx-core-code#163 lever 10: TPC-H q7, q8, q9 …;
// cx-core-data:spec/02-working/columnar.md §5.2).
//
//   [group-by ($sn, $cn, [$str:slice $l.l_shipdate 1 4])]      [yield-map $o.o_orderkey [$str:slice $o.o_orderdate 1 4]]
//
// A [$str:slice $r.F START END] (cx-stdlib/strings' `slice` through its import alias, not rebound)
// of a text field with no null or absent cell by two int literals is a text column of the chunk:
// each distinct text — a dictionary column's entries once, a plain text column's rows — sliced as
// the walker slices it (str_slice_text, the builtin's own: 1-based, both ends inclusive, by code
// point, the bounds clamped) and held as value indexes, as a text lookup's column is (FlVec.lids), so
// the dictionary fast path groups it. It is a group key item (fl_plan) and a lookup map's
// [yield-map] value (fused_map.v); a bound that is no int literal, a field that is no text, or
// another use answers none and the walker runs the comprehension.

// FlSlice is a slice's two bounds.
@[heap]
struct FlSlice {
	lo int
	hi int
mut:
	// cx-core-code#309 piece 114 (slice_dict, fused_slice_dict.v): the slices of the dictionary
	// the list's first chunk holds the field in, made when the slice is planned — `dmap[x]` entry
	// x's slice index into `texts` / `nodes`; `memo` false: none made
	memo  bool
	dptr  voidptr
	dlen  int
	dmap  []int
	texts []string
	nodes []cx.Node
}

// fl_slice_of answers `e` as a slice kernel over the records `bind` walks, or none.
fn fl_slice_of(e cx.ProgramNode, bind string, keys []string, l &cx.ShapedRecordList, env &MatchEnv) ?FlExpr {
	if isnil(env) {
		return none
	}
	c := sp_call(e, [], 3) or { return none }
	if !sp_is_lib_fn(c.name, 'cx-stdlib/strings', 'slice', env) {
		return none
	}
	f := fl_field_of(c.args()[0], bind, keys)
	if f < 0 || (sf_col_kind(l, f) or { return none }) != .text {
		return none
	}
	lo := fl_int_lit(c.args()[1])?
	hi := fl_int_lit(c.args()[2])?
	mut s := &FlSlice{
		lo: lo
		hi: hi
	}
	fl_slice_memo(mut s, l, f)
	return FlExpr{
		slc:  s
		kids: [FlExpr{
			field: f
		}]
	}
}

// fl_int_lit answers an int literal that an int holds, or none.
fn fl_int_lit(n cx.ProgramNode) ?int {
	if n !is cx.ProgramLiteral {
		return none
	}
	lit := n as cx.ProgramLiteral
	if lit.kind != .int_lit || lit.int_val() < min_i32 || lit.int_val() > max_i32 {
		return none
	}
	return int(lit.int_val())
}

// fl_slice_vec is slice kernel `e` over chunk `ch`: its field's texts sliced, each distinct result
// one value index.
fn fl_slice_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	// cx-core-code#309 piece 114 (slice_dict): the dictionary's slices made when planned
	if v := fl_slice_dict_vec(ch, e) {
		return v
	}
	kv := fl_vec(ch, e.kids[0])?
	if kv.vk != .text || kv.lids.len > 0 {
		return none
	}
	rows := ch.rows
	sl := e.slc
	mut tix := map[string]int{}
	mut texts := []string{}
	mut nodes := []cx.Node{}
	mut ids := []int{len: rows}
	if kv.dnode.len > 0 {
		d := kv.col.dictionary()?
		mut dmap := []int{len: d.len()}
		for x in 0 .. d.len() {
			t := str_slice_text(d.text_at(x), sl.lo, sl.hi)
			mut ti := tix[t] or { -1 }
			if ti < 0 {
				ti = texts.len
				tix[t] = ti
				texts << t
				nodes << s_str(t)
			}
			dmap[x] = ti
		}
		for i in 0 .. rows {
			ids[i] = dmap[kv.col.dict_index(i)]
		}
	} else {
		for i in 0 .. rows {
			t := str_slice_text(kv.col.text_at(i), sl.lo, sl.hi)
			mut ti := tix[t] or { -1 }
			if ti < 0 {
				ti = texts.len
				tix[t] = ti
				texts << t
				nodes << s_str(t)
			}
			ids[i] = ti
		}
	}
	return FlVec{
		vk:    .text
		lids:  ids
		ltxt:  texts
		dnode: nodes
	}
}

// fl_slice_kept is fl_slice_vec for a reader of only the rows kp[0 .. nk): the kept rows' cells
// are sliced, each at its own row, the distinct slices numbered as the kept rows first read them;
// every other row's index is 0, never read. none for a column fl_slice_vec does not answer.
fn fl_slice_kept(ch &cx.Chunk, e FlExpr, kp &int, nk int, scr voidptr) ?FlVec {
	// cx-core-code#309: a dictionary source's nodes are the worker's (fl_scr_text_field)
	kv := fl_scr_text_field(ch, e.kids[0], scr) or { fl_vec(ch, e.kids[0])? }
	if kv.vk != .text || kv.lids.len > 0 {
		return none
	}
	rows := ch.rows
	sl := e.slc
	mut tix := map[string]int{}
	mut texts := []string{}
	mut nodes := []cx.Node{}
	mut ids := fl_scr_int(scr, rows)
	if kv.dnode.len > 0 {
		d := kv.col.dictionary()?
		mut dmap := []int{len: d.len(), init: -1}
		for k in 0 .. nk {
			i := unsafe { kp[k] }
			x := kv.col.dict_index(i)
			mut ti := dmap[x]
			if ti < 0 {
				t := str_slice_text(d.text_at(x), sl.lo, sl.hi)
				ti = tix[t] or { -1 }
				if ti < 0 {
					ti = texts.len
					tix[t] = ti
					texts << t
					nodes << s_str(t)
				}
				dmap[x] = ti
			}
			ids[i] = ti
		}
	} else {
		for k in 0 .. nk {
			i := unsafe { kp[k] }
			t := str_slice_text(kv.col.text_at(i), sl.lo, sl.hi)
			mut ti := tix[t] or { -1 }
			if ti < 0 {
				ti = texts.len
				tix[t] = ti
				texts << t
				nodes << s_str(t)
			}
			ids[i] = ti
		}
	}
	g_fl_kept_vecs++
	return FlVec{
		vk:    .text
		lids:  ids
		ltxt:  texts
		dnode: nodes
	}
}
