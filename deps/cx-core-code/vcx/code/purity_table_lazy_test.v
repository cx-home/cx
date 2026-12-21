module code

import cx
import sync.stdatomic

// purity_table_lazy_test.v — the builtin purity table is built at the first
// purity check that classifies a builtin callee, not at every checker's
// construction (cx-private#1934, the start-up floor): the empty program's one
// [?def f () 0] built the whole table — 795 allocations, 63 KB, an eighth of
// everything the floor allocates before it exits — for a body that calls
// nothing. The table is process-wide (built once), so this file holds this
// one test: it runs in a fresh process.

fn test_checking_a_def_that_calls_no_builtin_leaves_the_builtin_purity_table_unbuilt() {
	assert stdatomic.load_u64(&g_bpr_done) == 0, 'the builtin purity table was built before any check'
	d := cx.parse_def('[?def f () 0]') or { panic(err) }
	checker := new_purity_checker([&d])
	checker.check_def(&d) or { panic(err) }
	assert stdatomic.load_u64(&g_bpr_done) == 0, 'checking [?def f () 0] built the whole builtin purity table'
	// a def that calls a builtin still classifies it (the table built then)
	g := cx.parse_def('[?def g (\$x) [\$count \$x]]') or { panic(err) }
	checker2 := new_purity_checker([&g])
	checker2.check_def(&g) or { panic(err) }
	assert stdatomic.load_u64(&g_bpr_done) == 1, 'classifying count did not read the table'
}
