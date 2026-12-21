@[has_globals]
module code

import cx
import os

// fused_key_dict.v — cx-core-code#309: a filtered grouping's key part that is a text lookup
// (fl_agg_filtered; TPC-H q09's nation name by supplier) as a dictionary column made from the
// lookup's own answer. The lookup's vector holds each row's index among the lookup's texts
// (FlVec.lids into FlLookup.texts), so the column is those indices, renumbered once a chunk, over
// one dictionary of the distinct texts made once a grouping — every chunk reads the same
// dictionary (fa_plan's dict key). The texts were pushed a row at a time into a column builder
// on the caller's thread, each hashed and compared (q09 at SF1 on box-p: 9 of the caller's 36 ms).

// g_fl_kdict_cols counts the key columns made so (fused_key_dict_test.v). fl_kdict_env_off
// (CX_FUSED_KEY_DICT=0) and g_fl_kdict_off (a test's): every kept row's text pushed, as before
// (a measurement reads both).
__global g_fl_kdict_cols = u64(0)
__global g_fl_kdict_off = false

const fl_kdict_env_off = os.getenv('CX_FUSED_KEY_DICT') == '0'

// FlKeyDict is one key part's dictionary: `dict` the distinct texts' column, `remap` a lookup
// text's index to its entry there, `src` / `n` the lookup's texts it was made from. `tried` once
// the key part was read (ok false: the builder's column, a row at a time).
struct FlKeyDict {
mut:
	tried bool
	ok    bool
	dict  &cx.Column = unsafe { nil }
	remap []int
	src   voidptr
	n     int
}

// fl_key_dict_of makes key part `e`'s dictionary for a grouping of `total` kept rows: `e` a
// lookup with texts, at most a text a kept row (a dictionary past the rows it serves is the
// builder's, which holds only the texts met).
fn fl_key_dict_of(e FlExpr, total int) FlKeyDict {
	mut kd := FlKeyDict{
		tried: true
	}
	if fl_kdict_env_off || g_fl_kdict_off || isnil(e.lk) {
		return kd
	}
	texts := e.lk.texts
	if texts.len == 0 || texts.len > total {
		return kd
	}
	// the distinct texts in their first places, pushed once: the builder seals them as its
	// dictionary's entries or, when a dictionary would not pay for so few rows, as the texts
	// themselves — either is the dictionary here
	mut ix := map[string]int{}
	mut remap := []int{len: texts.len}
	mut tc := cx.new_text_columns(1)
	mut nd := 0
	for i, s in texts {
		mut x := ix[s] or { -1 }
		if x < 0 {
			x = nd
			nd++
			ix[s] = x
			tc.push(0, s.str, s.len)
		}
		remap[i] = x
	}
	c := tc.sealed_end(0)
	if c.len() != nd {
		return kd
	}
	if c.kind() == .utf8 {
		kd.dict = c
	} else if c.kind() == .dict {
		d := c.dictionary() or { return kd }
		if d.len() != nd {
			return kd
		}
		// the builder's own numbering of the distinct texts
		mut dn := []int{len: nd}
		for j in 0 .. nd {
			dn[j] = c.dict_index(j)
		}
		for i in 0 .. remap.len {
			remap[i] = dn[remap[i]]
		}
		kd.dict = d
	} else {
		return kd
	}
	kd.remap = remap
	kd.src = texts.data
	kd.n = texts.len
	kd.ok = true
	return kd
}

// fl_key_dict_col is the key part's column for a chunk of `rows` rows whose lookup vector is `v`:
// each row's index renumbered into the dictionary. none for a vector of other texts or an index
// outside them (the caller leaves the grouping to the grouped pass).
@[direct_array_access]
fn fl_key_dict_col(kd FlKeyDict, v FlVec, rows int) ?&cx.Column {
	n := kd.n
	if v.ltxt.len != n || v.ltxt.data != kd.src || v.lids.len != rows {
		return none
	}
	mut codes := []u32{len: rows}
	for r in 0 .. rows {
		x := v.lids[r]
		if x < 0 || x >= n {
			return none
		}
		codes[r] = u32(kd.remap[x])
	}
	g_fl_kdict_cols++
	return cx.column_over(cx.ColumnOver{
		kind:   .dict
		width:  4
		rows:   rows
		data:   codes.data
		data_n: rows * 4
		dict:   kd.dict
	})
}
