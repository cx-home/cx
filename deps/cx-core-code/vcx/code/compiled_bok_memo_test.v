module code

// compiled_bok_memo_test.v — cx-private#1923, sql-roundtrips at k = 1.
// The worker calls `[?def key-of ($i) [$string [+ 1 [% [* $i 7919] $rows]]]]`
// twice per statement, 2,000,000 times in all. Each call is a fresh compiled run,
// and a run asked again whether `string` is shadowed in key-of's defining scope
// (a def of the name, or a binding a call would apply) before its first builtin
// call — two map lookups and an allocation per call: 7.8 % of the samples of
// sql-roundtrips k = 1 (box-2, cx interpreted, Time Profiler). What a run found
// holds for the next run of the same body over the same scope while the scope
// takes no write: the def keeps the call sites its runs found unshadowed, keyed
// by the defining scope, its write count (Scope.gen: every binding write moves
// it) and its closure table's size (a def or [?lib] name only ever adds to it).

// The witness counts runs of the compiled tier, so the probe turns the native tier off for its run:
// a box whose native cache already holds a unit for key-of hands it the calls and the count reads
// 0 (cx-core-code#367 — TRAIN 464's gate, box-2's ~/.cache/cx-native).
fn bok_probe_run(prog string) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	g_bok_checks = 0
	g_bok_runs = 0
	g_bok_probe = true
	g_native_try_off = true
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_native_try_off = false
	g_bok_probe = false
	return got.trim_space(), g_bok_checks, g_bok_runs
}

fn test_a_def_calling_a_builtin_checks_the_name_once_while_its_scope_holds_still() {
	if compiled_off_skip(@FN) {
		return
	}
	prog := '[?const rows 10000]\n[?def key-of (\$i) [\$string [+ 1 [% [* \$i 7919] \$rows]]]]\n[\$count [?for [in \$i [\$range 1 1000]] [yield [\$key-of \$i]]]]'
	got, checks, runs := bok_probe_run(prog)
	assert got == '1000', got
	assert runs >= 1000, 'only ${runs} of 1,000 calls of key-of ran as a compiled run (the witness needs them)'
	assert checks <= 4, '${checks} shadow checks for ${runs} runs of key-of: each run asked again whether `string` is shadowed'
}

fn test_the_builtin_still_answers_what_the_walker_answers() {
	for prog, want in {
		'[?def key-of (\$i) [\$string [+ 1 \$i]]]\n[\$sum [?for [in \$i [\$range 1 50]] [yield [\$string-length [\$key-of \$i]]]]]': '92'
		'[?def tw (\$i) [\$first [\$range \$i 9]]]\n[\$sum [?for [in \$i [\$range 1 9]] [yield [\$tw \$i]]]]':                       '45'
	} {
		got, _, _ := bok_probe_run(prog)
		assert got == want, '${prog}: ${got}'
	}
}

fn test_the_memo_holds_only_while_its_scope_takes_no_write() {
	mut s := &Scope{}
	cd := &CompiledDef{}
	bok_memo_store(cd, s, s.gen, s.closures.len, u64(5))
	assert bok_memo_load(cd, s) == 5
	// a binding write moves the scope's write count
	s.gen++
	assert bok_memo_load(cd, s) == 0
	bok_memo_store(cd, s, s.gen, s.closures.len, u64(5))
	assert bok_memo_load(cd, s) == 5
	// a def of a name adds to the closure table
	s.closures_put_all({
		'string': &Closure{
			builtin_name: 'string'
		}
	})
	assert bok_memo_load(cd, s) == 0
	// a write made during the run is never covered
	g := s.gen
	s.gen++
	bok_memo_store(cd, s, g, s.closures.len, u64(7))
	assert bok_memo_load(cd, s) == 0
	// another scope neither reads the memo nor takes it over
	mut o := &Scope{}
	assert bok_memo_load(cd, o) == 0
	bok_memo_store(cd, o, o.gen, o.closures.len, u64(9))
	assert bok_memo_load(cd, o) == 0
	bok_memo_store(cd, s, s.gen, s.closures.len, u64(3))
	assert bok_memo_load(cd, s) == 3
}
