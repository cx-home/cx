module code

// sort_closure_release_test.v — cx-core-code#330: a sort's comparing closure is released when the
// sort returns.
//
// V keeps a closure's captured values in a block the collector never frees until the closure is
// destroyed, and destroys one only where it is bound to a local and called directly — not one
// handed on as an argument (fused_closure_release_test.v is the fused passes' half of this). Six
// sorts hand theirs to sort_with_compare — fa_ord_ranks, table_groups, table_asof_join,
// table_resample_columns, the exact median and ft_index_encode — so each call left the arrays it
// compared by live for the life of the process. box-p (arm64), V aa03c5f5cb, ~/swa/f100c/clo5b.v
// and clo7.v: 500 sorts, each comparing by a fresh 1 MB array, left 500 MB live — written inline
// or bound to a local alike — and 0 MB with the closure destroyed after the sort (fn_release).
//
// Here: fa_ord_ranks over 40,000 distinct strings (its closure holds their array), 100 times,
// leaves the heap where it was.

fn scr_live_mb() i64 {
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size - u.free_bytes) >> 20
}

@[noinline]
fn scr_ranks(round int) i64 {
	n := 40000
	mut strs := []string{cap: n}
	for i in 0 .. n {
		strs << 'key-${round}-${n - i:08}-a-string-of-some-length'
	}
	r := fa_ord_ranks(strs)
	assert r.len == n
	assert r[0] == i64(n - 1) && r[n - 1] == 0, 'round ${round}: ranks ${r[0]} .. ${r[n - 1]}'
	return r[0]
}

fn test_a_sort_releases_its_comparing_closure() {
	scr_ranks(0)
	before := scr_live_mb()
	for round in 1 .. 101 {
		scr_ranks(round)
	}
	grew := scr_live_mb() - before
	assert grew < 32, '100 fa_ord_ranks calls over 40,000 strings left ${grew} MB live'
}
