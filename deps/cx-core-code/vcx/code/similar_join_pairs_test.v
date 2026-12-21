@[has_globals]
module code

import cx

// similar_join_pairs_test.v: the exact `[$join]` off the hash kernel reads each row's `on:` fields
// once and compares a plain int or string key only with the rows that can equal it
// (similar_join_pairs.v; https://github.com/cx-home/cx-core-code/issues/459). The nested walk read
// 2 fields a pair, each an entry array of its own: 24,000,000 for 40,000 rows against 300.

fn sjp_eval(prog string) string {
	g_fused_force_off = true
	defer {
		g_fused_force_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

// sjp_nested is the nested walk the answer is defined by: every pair, nodes_equal on every field.
fn sjp_nested(left []cx.Node, right []cx.Node, lkeys []string, rkeys []string) string {
	mut out := []string{}
	for li, l in left {
		for ri, r in right {
			mut eq := true
			for j, lk in lkeys {
				lv := similar_row_field(l, lk) or {
					eq = false
					break
				}
				rv := similar_row_field(r, rkeys[j]) or {
					eq = false
					break
				}
				if !nodes_equal(lv, rv) {
					eq = false
					break
				}
			}
			if eq {
				out << '${li}-${ri}'
			}
		}
	}
	return out.join(' ')
}

fn sjp_row(k ?cx.Node, b int) cx.Node {
	mut es := []MapNativeEntry{}
	if v := k {
		es << MapNativeEntry{
			kind:  'string'
			image: 'k'
			value: v
		}
	}
	es << MapNativeEntry{
		kind:  'string'
		image: 'b'
		value: cx.mk_int(b)
	}
	return map_native_rebuild(es)
}

fn test_the_walks_reads_and_compares_are_counted_by_rows_not_pairs() {
	caps_set_all()
	// 400 left rows (k 0 .. 99, four of each), 100 right rows (k 0 .. 198 by twos)
	for q in ['', '"x" '] {
		key := if q == '' { '\$i' } else { '[\$concat "x" [cast \$i :string]]' }
		prog :=
			'[?let [= \$x [?to-array [?for [in \$j [\$range 1 4]] [in \$i [\$range 0 99]] [yield {k: ${key}, a: \$j}]]]]\n' +
			'  [= \$y [?to-array [?for [in \$h [\$range 0 99]] [= \$i [* \$h 2]] [yield {k: ${key}, b: \$h}]]]]\n' +
			'  [\$count [\$join \$x \$y {on: "k", as: :records}]]]\n'
		f0, c0 := g_sj_field_reads, g_sj_pair_compares
		got := sjp_eval(prog)
		assert got.trim_space() == '200', got
		// 500 rows, one key field each; 200 pairs hold equal keys
		assert g_sj_field_reads - f0 == 500, 'fields read: ${g_sj_field_reads - f0}'
		assert g_sj_pair_compares - c0 == 200, 'pairs compared: ${g_sj_pair_compares - c0}'
	}
}

fn test_every_kind_of_key_answers_the_nested_walks_pairs_in_order() {
	caps_set_all()
	vals := [
		cx.mk_int(1),
		cx.mk_string('1'),
		cx.mk_float(1.0),
		cx.mk_int(2),
		cx.mk_string('a'),
		cx.mk_float(2.5),
		cx.mk_null(),
		cx.mk_bool(true),
		cx.mk_int(1),
		cx.mk_string('a'),
		fp_mk_seq([cx.mk_int(1), cx.mk_int(2)]),
		arr_native_rebuild([cx.mk_int(1)]),
		cx.mk_float(1.0),
		cx.mk_string(''),
	]
	mut left := []cx.Node{}
	mut right := []cx.Node{}
	for i, v in vals {
		left << sjp_row(v, i % 3)
		right << sjp_row(vals[(i * 5 + 3) % vals.len], i % 2)
		if i % 4 == 1 {
			left << sjp_row(none, i % 3)
			right << sjp_row(none, i % 2)
		}
	}
	for keys in [['k'], ['k', 'b'], ['b', 'k']] {
		want := sjp_nested(left, right, keys, keys)
		mut got := []string{}
		for p in sj_exact_pairs(left, right, keys, keys) {
			got << '${p.li}-${p.ri}'
		}
		assert want.len > 0
		assert got.join(' ') == want, keys.str()
	}
	// the two sides' key fields named apart
	mut got := []string{}
	for p in sj_exact_pairs(left, right, ['b'], ['k']) {
		got << '${p.li}-${p.ri}'
	}
	assert got.join(' ') == sjp_nested(left, right, ['b'], ['k'])
	assert sj_exact_pairs([]cx.Node{}, right, ['k'], ['k']).len == 0
	assert sj_exact_pairs(left, []cx.Node{}, ['k'], ['k']).len == 0
}
