@[has_globals]
module code

import cx

// similar_join_pairs.v: the exact `[$join]`'s matching pairs when the hash kernel does not take the
// join (similar.md §5.1; https://github.com/cx-home/cx-core-code/issues/459).
//
// Each row's `on:` fields are read once. The nested walk read both rows' fields again at every
// pair, and reading a field of a shaped row builds the row's entry array: 40,000 rows against 300
// built 24,000,000 of them for one join. The right rows are then chained by their first key when it
// is a plain int or a plain string, the two kinds equal exactly when their values are; a left row
// with such a key is compared with the right rows of that value and with the right rows of every
// other kind. A left row with any other key is compared with every right row. nodes_equal decides
// each pair, and the pairs come in the nested walk's order.

// the fields read off rows and the pairs compared by the exact join's walk, for the tests
__global g_sj_field_reads = u64(0)
__global g_sj_pair_compares = u64(0)

// SjRightKeys is the right side of the walk: its rows' key fields, row by row, and the chains.
struct SjRightKeys {
mut:
	width int
	vals  []cx.Node   // row ri's fields at ri * width
	ok    []bool      // row ri has every named field
	ints  map[i64]int // the first row of an int key; the rows after it by `next`
	strs  map[string]int
	next  []int // the next row of the same key, -1 at the end
	rest  []int // the rows whose first key is of another kind, in order
}

// sj_row_keys reads a row's named fields into `out`; false when one is not on the row.
fn sj_row_keys(row cx.Node, keys []string, mut out []cx.Node) bool {
	for k in keys {
		g_sj_field_reads++
		out << similar_row_field(row, k) or { return false }
	}
	return true
}

// sj_key_plain is 1 for a plain int key, 2 for a plain string key, 0 for any other.
@[inline]
fn sj_key_plain(n cx.Node) int {
	if !n.is_scalar_node() {
		return 0
	}
	k := n.scalar_kind()
	if k == cx.ScalarType.int_type && n.scalar_value().is_int() {
		return 1
	}
	if k == cx.ScalarType.string_type && n.scalar_value().is_string() {
		return 2
	}
	return 0
}

fn sj_right_keys(right []cx.Node, rkeys []string) SjRightKeys {
	mut rk := SjRightKeys{
		width: rkeys.len
		vals:  []cx.Node{cap: right.len * rkeys.len}
		ok:    []bool{len: right.len}
		next:  []int{len: right.len, init: -1}
	}
	mut row_keys := []cx.Node{cap: rkeys.len}
	for ri, row in right {
		row_keys.clear()
		rk.ok[ri] = sj_row_keys(row, rkeys, mut row_keys)
		for j in 0 .. rkeys.len {
			rk.vals << if j < row_keys.len { row_keys[j] } else { cx.Node{} }
		}
	}
	// last row first, so that a chain runs in row order
	for ri := right.len - 1; ri >= 0; ri-- {
		if !rk.ok[ri] {
			continue
		}
		key := rk.vals[ri * rk.width]
		match sj_key_plain(key) {
			1 {
				v := key.scalar_value().int_value()
				rk.next[ri] = rk.ints[v] or { -1 }
				rk.ints[v] = ri
			}
			2 {
				v := key.scalar_value().string_value()
				rk.next[ri] = rk.strs[v] or { -1 }
				rk.strs[v] = ri
			}
			else {
				rk.rest << ri
			}
		}
	}
	rk.rest.reverse_in_place()
	return rk
}

// equal reports whether right row `ri`'s fields equal a left row's, field by field.
fn (rk &SjRightKeys) equal(lvals []cx.Node, ri int) bool {
	g_sj_pair_compares++
	for j, lv in lvals {
		if !nodes_equal(lv, rk.vals[ri * rk.width + j]) {
			return false
		}
	}
	return true
}

// sj_exact_pairs answers the pairs whose named fields are on both rows and equal: each left row in
// order, its right rows in order.
fn sj_exact_pairs(left []cx.Node, right []cx.Node, lkeys []string, rkeys []string) []SimilarJoinPair {
	mut pairs := []SimilarJoinPair{}
	rk := sj_right_keys(right, rkeys)
	mut lvals := []cx.Node{cap: lkeys.len}
	for li, lrow in left {
		lvals.clear()
		if !sj_row_keys(lrow, lkeys, mut lvals) {
			continue
		}
		mut at := -1
		match sj_key_plain(lvals[0]) {
			1 {
				at = rk.ints[lvals[0].scalar_value().int_value()] or { -1 }
			}
			2 {
				at = rk.strs[lvals[0].scalar_value().string_value()] or { -1 }
			}
			else {
				for ri in 0 .. right.len {
					if rk.ok[ri] && rk.equal(lvals, ri) {
						pairs << sj_pair(li, ri)
					}
				}
				continue
			}
		}

		// the chain and the rows of other kinds, merged in row order
		mut r := 0
		for at >= 0 || r < rk.rest.len {
			mut ri := at
			if at < 0 || (r < rk.rest.len && rk.rest[r] < at) {
				ri = rk.rest[r]
				r++
			} else {
				at = rk.next[at]
			}
			if rk.equal(lvals, ri) {
				pairs << sj_pair(li, ri)
			}
		}
	}
	return pairs
}

@[inline]
fn sj_pair(li int, ri int) SimilarJoinPair {
	return SimilarJoinPair{
		li:    li
		ri:    ri
		score: 1.0
		band:  'match'
	}
}
