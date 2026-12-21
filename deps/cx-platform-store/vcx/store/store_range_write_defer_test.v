module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// cx-platform-store#59, #60 (write-1, write-4): a single write's range-index follow (store.md §6.5
// "Maintained with the write") put each of its entries at its place in the index's ordered run — an
// array insert that moved every entry after it, three indexes a write in cx-platform-reference#22's
// store (//doc/status, //doc/@lat, //doc/@lon). The move grows with the store: at 100,000 documents
// it was ~10 % of the daemon's request thread (box-p-wp0 sample, `array_insert` under the fold), at
// 1,000,000 ten times that. Now the write folds its entries onto the index's unordered tail and the
// next read orders the tail once (one merge for any number of writes); a tail past
// range_defer_max entries is merged at the write, so the tail a read merges stays bounded.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

// each index: (entries, entries in its ordered run)
fn rwd_runs(h cx.Node) [][]int {
	ms := store_for_guard(h) or { panic('no store') }
	set := unsafe { ms.range_ix }
	return set.ixs.map(fn (ix &RangeIndex) []int {
		n := ix.pnum.len + ix.num.len + ix.ptxt.len + ix.txt_non.len
		s := ix.pnum_sorted + ix.num_sorted + ix.ptxt_sorted + ix.txt_non_sorted
		return [n, s]
	})
}

fn rwd_put(h cx.Node, i int) {
	text := '[doc id=w${i} lat=${(i * 7) % 90}.25 [status ${if i % 4 == 0 { 'held' } else { 'open' }}]]'
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put-doc-text: ${err}')
	}
	assert !is_err_value(r), render_canonical(r)
}

fn rwd_count(h cx.Node, q string) string {
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string(q)]) or {
		panic('query-count: ${err}')
	}
	return render_canonical(r)
}

fn test_a_single_write_leaves_its_range_entries_for_the_next_read_to_order() {
	caps_set_all()
	h := store_open_impl('mem://range-write-defer', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/@lat //doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	for i in 0 .. 200 {
		rwd_put(h, i)
	}
	// a read orders the index it reads: one read through each index
	assert rwd_count(h, '//doc[= \$_/status "held"]') == '50'
	assert rwd_count(h, '//doc[<= \$_@lat 10.25]') == rwd_scan_lat(200, 10.25)
	for run in rwd_runs(h) {
		assert run[0] == 200 && run[1] == 200, 'after a read the index is ordered: ${run}'
	}
	// single writes fold (the index holds them) but move no entry of the ordered run
	for i in 200 .. 230 {
		rwd_put(h, i)
	}
	for run in rwd_runs(h) {
		assert run[0] == 230, 'the writes folded: ${run}'
		assert run[1] == 200, 'a single write ordered its entries into the run at the write (it moves the run after each one): ${run}'
	}
	// the next read merges the tail once and answers every write
	assert rwd_count(h, '//doc[= \$_/status "held"]') == '58'
	assert rwd_count(h, '//doc[<= \$_@lat 10.25]') == rwd_scan_lat(230, 10.25)
	for run in rwd_runs(h) {
		assert run[0] == 230 && run[1] == 230, 'the read ordered the tail: ${run}'
	}
}

fn rwd_scan_lat(n int, le f64) string {
	mut c := 0
	for i in 0 .. n {
		if f64((i * 7) % 90) + 0.25 <= le {
			c++
		}
	}
	return '${c}'
}

fn test_the_unordered_tail_a_read_merges_is_bounded() {
	caps_set_all()
	h := store_open_impl('mem://range-write-defer-bound', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	for i in 0 .. range_defer_max + 10 {
		rwd_put(h, i)
		for run in rwd_runs(h) {
			assert run[0] - run[1] <= range_defer_max, 'after write ${i + 1} the unordered tail is ${run[0] - run[1]} entries (bound ${range_defer_max})'
		}
	}
	assert rwd_count(h, '//doc[= \$_/status "open"]') == '${rwd_open(range_defer_max + 10)}'
}

fn rwd_open(n int) int {
	mut c := 0
	for i in 0 .. n {
		if i % 4 != 0 {
			c++
		}
	}
	return c
}

// cx-platform-store#59, #60 (box-p-sperf2-p5 slow-turn probe): on a 1,000,000-document store the
// bound of 1,024 unordered entries merged the whole ordered run (1M+ entries, 2-18 ms) once every
// ~1,024 writes — ~17 of write-1's turns over 1 ms and ~20 of write-4's. The bound now grows with
// the ordered run (range_defer_bound: the larger of range_defer_max and the run / range_defer_ratio),
// so a merge's cost stays a fixed share of the writes that pay for it; a read still orders the tail
// before it seeks.
fn test_the_defer_bound_grows_with_the_ordered_run() {
	assert range_defer_bound(0) == range_defer_max
	assert range_defer_bound(range_defer_max * range_defer_ratio) == range_defer_max
	assert range_defer_bound(1_000_000) == 1_000_000 / range_defer_ratio
	caps_set_all()
	h := store_open_impl('mem://range-write-defer-grow', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_range_apply(h, '//doc/status') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	n0 := range_defer_max * range_defer_ratio * 2
	for i in 0 .. n0 {
		rwd_put(h, i)
	}
	assert rwd_count(h, '//doc[= \$_/status "open"]') == '${rwd_open(n0)}'
	for run in rwd_runs(h) {
		assert run[0] == n0 && run[1] == n0, 'after a read the index is ordered: ${run}'
	}
	// past range_defer_max single writes, still under the run's bound: no write merged the run
	extra := range_defer_max + 100
	for i in n0 .. n0 + extra {
		rwd_put(h, i)
	}
	for run in rwd_runs(h) {
		assert run[1] == n0, 'a write merged the ${n0}-entry run at an unordered tail of ${run[0] - n0} (bound ${range_defer_bound(n0)}): ${run}'
	}
	// the next read orders the tail and answers every write
	assert rwd_count(h, '//doc[= \$_/status "open"]') == '${rwd_open(n0 + extra)}'
	for run in rwd_runs(h) {
		assert run[0] == n0 + extra && run[1] == n0 + extra, 'the read ordered the tail: ${run}'
	}
}
