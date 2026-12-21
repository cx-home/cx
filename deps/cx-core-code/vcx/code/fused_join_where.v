@[has_globals]
module code

import cx
import os

// fused_join_where.v — cx-core-code#309 (TPC-H q14): a [?let]-bound join whose one reader is a
// comprehension over it with leading [where]s probes and gathers only the left rows those
// [where]s keep, when they read fields the yield takes from the join's first list. The reader
// judges the same [where]s again on the records it is handed — each one a comparison of a field's
// cell, the cell the join copies — so it reads the same records in the same order; a record the
// reader would drop is not made. The hint is the join's keep hint (fused_join_keep.v: FjKeep.wbind,
// FjKeep.wcl), set where a [?let] binds the join: the walker's let_value_eval, the compiled
// tree's and native code's comprehension sites.

// g_fj_pre_joins counts the joins that probed only the left rows their reader keeps
// (fused_join_where_test.v). fj_pre_env_off (CX_FUSED_JOIN_WHERE=0) and g_fj_pre_off (a test's):
// every left row, as before (a measurement reads both).
__global g_fj_pre_joins = u64(0)
__global g_fj_pre_off = false

const fj_pre_env_off = os.getenv('CX_FUSED_JOIN_WHERE') == '0'

// fj_pre_rows answers the rows of the join's first list `la` the reader's leading [where]s keep,
// in row order — or none: no hint for this join (`comp`, its clauses), a first
// [where] the selection's kernels do not read on a field of `la` (a field of the second list, an
// expression), a column they cannot judge, or [where]s that keep more than half the rows (the
// probe reads them all as it did). The [where]s are read in their order, up to the first one that
// is not such a comparison: the reader judges that one and every later one itself, on fewer
// records. `outs`: the yield's fields; a name the yield takes from la's field f is that field's
// name here, every other field of la has a name no [where] can write.
fn fj_pre_rows(la &cx.ShapedRecordList, ka []string, outs []FjOut, comp voidptr, env &MatchEnv) ?[]int {
	k := g_fj_keep
	if fj_pre_env_off || g_fj_pre_off || fj_keep_off || g_fj_keep_test_off || isnil(k)
		|| k.comp != comp || k.wcl.len == 0 || k.wbind == '' {
		return none
	}
	mut keys := []string{len: ka.len}
	for i in 0 .. ka.len {
		keys[i] = '\x01fjw${i}'
	}
	mut named := []bool{len: ka.len}
	for o in outs {
		if o.side == 0 && o.field >= 0 && o.field < ka.len && !named[o.field] {
			keys[o.field] = o.name
			named[o.field] = true
		}
	}
	mut preds := []SfPred{}
	for c in k.wcl {
		ps := sf_where_preds([c], k.wbind, keys, la, sf_select_ops, env) or { break }
		preds << ps
	}
	if preds.len == 0 {
		return none
	}
	plan := SfPlan{
		preds: preds
		ya:    -1
		yb:    -1
	}
	rows := fs_kept_rows(la, &plan) or { return none }
	if i64(rows.len) * 2 > i64(la.len()) {
		return none
	}
	g_fj_pre_joins++
	return rows
}

// fj_pre_keep answers fj_pre_rows' rows as a byte a row of `la` — 1 for a kept row — or an empty
// array for none: the hint as the probe read it before piece 123 (probe_list), and with its
// switch off.
fn fj_pre_keep(la &cx.ShapedRecordList, ka []string, outs []FjOut, comp voidptr, env &MatchEnv) []u8 {
	rows := fj_pre_rows(la, ka, outs, comp, env) or { return []u8{} }
	mut keep := []u8{len: la.len()}
	unsafe {
		pk := &u8(keep.data)
		for r in rows {
			pk[r] = 1
		}
	}
	return keep
}

// g_fj_probe_list counts the joins whose probe took the reader's kept rows as their list (piece
// 123, fused_probe_list_test.v). fj_probe_list_env_off (CX_FUSED_PROBE_LIST=0) and
// g_fj_probe_list_off (a test's): a byte a left row (fj_pre_keep), as before (a measurement reads
// both).
__global g_fj_probe_list = u64(0)
__global g_fj_probe_list_off = false

const fj_probe_list_env_off = os.getenv('CX_FUSED_PROBE_LIST') == '0'

// fj_probe_list_on: the probe takes the kept rows' list — when it would walk the kept rows at all
// (piece 92's switch).
@[inline]
fn fj_probe_list_on() bool {
	return !fj_probe_list_env_off && !g_fj_probe_list_off && fj_probe_rows_on()
}

// fj_rows_from answers the first place of the ascending rows kr[0 .. n) that holds `row` or more
// (n: none): where a probe range that starts at `row` begins in the kept rows.
@[direct_array_access]
fn fj_rows_from(kr &int, n int, row int) int {
	mut lo := 0
	mut hi := n
	for lo < hi {
		mid := lo + (hi - lo) / 2
		if unsafe { kr[mid] } < row {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}
