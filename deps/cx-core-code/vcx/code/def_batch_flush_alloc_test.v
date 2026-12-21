module code

// def_batch_flush_alloc_test.v — https://github.com/cx-home/cx-core-code/issues/142 (a
// defs-only file loads behind Python 3.12's twin). A run of top-level [?def]s reaches the
// program scope at its end as one fresh closures table (def_batch_flush, cx-core-code#141;
// a table is never grown in place, #1797). The flush built that table by inserting every
// one of the run's closures into a clone of the scope's table, growing it from empty one
// expansion at a time, while the run's own table — already holding every one of them,
// and seen by nothing else — was dropped. On box-2 (interpreted, 200,000 one-line defs) that
// was ~5 % of the load, most of it large reallocations that brought collections due. The
// run's table now IS the new table: the scope's older entries (fewer) are added to it.

fn flush_alloc_batch(n int) &DefBatch {
	mut b := &DefBatch{}
	for i in 0 .. n {
		b.adds['f${i}'] = &Closure{
			params: ['x']
		}
	}
	return b
}

fn test_a_def_run_reaches_the_scope_without_a_second_table() {
	n := 20_000
	mut sc := &Scope{}
	sc.closures['older'] = &Closure{
		params: ['o']
	}
	sc.closures['f7'] = &Closure{
		params: ['stale']
	}
	mut env := MatchEnv{
		scope: sc
	}
	env.def_batch = flush_alloc_batch(n)
	// a call env's copy of the table's header, as build_param_call_env takes it (#1797)
	aliased := MatchEnv{
		closures: sc.closures
	}
	a0 := gc_thread_allocated()
	def_batch_flush(mut env)
	alloc := gc_thread_allocated() - a0
	assert sc.closures.len == n + 1
	assert sc.closures['older'] or { panic('older lost') }.params == ['o']
	assert sc.closures['f7'] or { panic('f7 lost') }.params == ['x'], 'the run\'s def did not win over the older entry'
	assert sc.closures['f19999'] or { panic('f19999 lost') }.params == ['x']
	// the aliased header still reads the old table, unchanged
	assert aliased.closures.len == 2
	assert aliased.closures['f7'] or { panic('alias lost f7') }.params == ['stale']
	assert alloc < 256 * 1024, 'flushing a run of ${n} defs allocated ${alloc} B (at most 256 KB: the run\'s own table becomes the scope\'s)'
}
