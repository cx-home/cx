@[has_globals]
module code

import os

// fused_cond_dict.v — cx-core-code#309 piece 113 (cond_dict; TPC-H q12's $hi / $lo): a
// conditional's comparison of a text read by value index (a lookup's FlVec.lids into .ltxt, or a
// dictionary column's entries) with a text literal is answered once a value the chunk's rows read,
// not once a row (fl_cond_rows' leaf: fl_cmp_keeps, sf_cmp_text's memcmp a row).

// g_fl_cond_dict counts the leaf comparisons over a chunk answered by value (fused_cond_dict_test.v).
// fl_cond_dict_env_off (CX_FUSED_COND_DICT=0) and g_fl_cond_dict_off (a test's): row by row, as
// before (a measurement reads both).
__global g_fl_cond_dict = u64(0)
__global g_fl_cond_dict_off = false

const fl_cond_dict_env_off = os.getenv('CX_FUSED_COND_DICT') == '0'

// fl_cond_dict_rows writes leaf comparison `cv`'s truth of each of the chunk's `rows` rows into `t`
// when one operand is a text literal and the other a text read by value index from at most `rows`
// values: a value's answer is fl_cmp_keeps' for the first row that reads it (a row's answer
// depends on its value alone), a row whose value is missing or out of the values fl_cmp_keeps'
// own. Any other shape: false, `t` untouched.
@[direct_array_access]
fn fl_cond_dict_rows(cv &FlCmpVec, rows int, mut t []i8) bool {
	if fl_cond_dict_env_off || g_fl_cond_dict_off || cv.pres || cv.a.is_c == cv.b.is_c {
		return false
	}
	o := if cv.a.is_c { &cv.b } else { &cv.a }
	v := if cv.a.is_c { &cv.vb } else { &cv.va }
	c := if cv.a.is_c { &cv.a } else { &cv.b }
	if !c.c_txt || o.is_c || v.vk != .text {
		return false
	}
	by_lid := v.lids.len > 0
	n := if by_lid { v.ltxt.len } else { v.dnode.len }
	if n == 0 || n > rows || (by_lid && v.lids.len < rows) || (!by_lid && isnil(v.col)) {
		return false
	}
	mut memo := []i8{len: n, init: 2}
	has_miss := v.miss.len > 0
	for i in 0 .. rows {
		if has_miss && v.miss[i] {
			t[i] = i8(fl_cmp_keeps(cv, i))
			continue
		}
		id := if by_lid { v.lids[i] } else { v.col.dict_index(i) }
		if id < 0 || id >= n {
			t[i] = i8(fl_cmp_keeps(cv, i))
			continue
		}
		mut r := memo[id]
		if r == 2 {
			r = i8(fl_cmp_keeps(cv, i))
			memo[id] = r
		}
		t[i] = r
	}
	g_fl_cond_dict++
	return true
}
