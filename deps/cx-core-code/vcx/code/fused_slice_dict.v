@[has_globals]
module code

import os
import sync.stdatomic
import cx

// fused_slice_dict.v — cx-core-code#309 piece 114 (slice_dict; TPC-H q09's $oyear): a text slice
// of a field the list's chunks hold as one dictionary is made once, when the slice is planned
// (fl_slice_memo: each dictionary entry sliced as fl_slice_vec slices it, numbered in entry order
// through one map of the slices), and a chunk that holds the field in that dictionary with no null
// or absent cell reads each row's entry's slice index (fl_slice_dict_vec) — no vector of the field,
// no node an entry, no slicing a chunk. Another dictionary, a cell missing, a plain text column:
// fl_slice_vec's own walk, as before. The slices, their numbering and their nodes are the ones that
// walk makes for such a chunk, so every row reads the value it read.

// g_fl_slice_dict counts the chunks whose slices were read from the planned dictionary's
// (fused_slice_dict_test.v; the workers add to it). fl_slice_dict_env_off (CX_FUSED_SLICE_DICT=0)
// and g_fl_slice_dict_off (a test's): a chunk at a time, as before (a measurement reads both).
__global g_fl_slice_dict = u64(0)
__global g_fl_slice_dict_off = false

const fl_slice_dict_env_off = os.getenv('CX_FUSED_SLICE_DICT') == '0'

// fl_slice_dict_col answers chunk column `c` as a dictionary of texts with every cell present and
// valid, or none.
fn fl_slice_dict_col(c &cx.Column) ?&cx.Column {
	if c.kind() != .dict || c.scalar_type() != .string_type || !c.all_valid() {
		return none
	}
	return c.dictionary()
}

// fl_slice_memo gives slice `s` of field `f` the slices of the dictionary the first chunk with
// rows holds the field in; any other first column: none made.
fn fl_slice_memo(mut s FlSlice, l &cx.ShapedRecordList, f int) {
	if fl_slice_dict_env_off || g_fl_slice_dict_off || isnil(l) {
		return
	}
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		d := fl_slice_dict_col(ch.col(f)) or { return }
		n := d.len()
		mut tix := map[string]int{}
		mut dmap := []int{len: n}
		for x in 0 .. n {
			t := str_slice_text(d.text_at(x), s.lo, s.hi).clone()
			mut ti := tix[t] or { -1 }
			if ti < 0 {
				ti = s.texts.len
				tix[t] = ti
				s.texts << t
				s.nodes << s_str(t)
			}
			dmap[x] = ti
		}
		s.dmap = dmap
		s.dptr = voidptr(d)
		s.dlen = n
		s.memo = true
		return
	}
}

// fl_slice_dict_vec is slice kernel `e` over chunk `ch` read from its planned dictionary's slices,
// or none: no slices planned, the switch off, or the chunk's column not that dictionary whole.
@[direct_array_access]
fn fl_slice_dict_vec(ch &cx.Chunk, e FlExpr) ?FlVec {
	s := e.slc
	if isnil(s) || !s.memo || fl_slice_dict_env_off || g_fl_slice_dict_off || e.kids.len != 1
		|| !e.kids[0].is_field() {
		return none
	}
	c := ch.col(e.kids[0].field)
	d := fl_slice_dict_col(c)?
	if voidptr(d) != s.dptr || d.len() != s.dlen {
		return none
	}
	rows := ch.rows
	mut ids := []int{len: rows}
	for i in 0 .. rows {
		ids[i] = s.dmap[c.dict_index(i)]
	}
	stdatomic.add_u64(&g_fl_slice_dict, 1)
	return FlVec{
		vk:    .text
		lids:  ids
		ltxt:  s.texts
		dnode: s.nodes
	}
}
