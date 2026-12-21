module code

// compiled_call_light_try_test.v — https://github.com/cx-home/cx-examples/issues/249
// (binary-trees 21, cx interpreted against Python: time 1.296 on box-p, 1.068 on
// box-2, bar "time within 2 %"). The program is two defs calling themselves 1.2
// billion times, and its profile is the compiled tree's def-call path
// (interp-tier/v297k/bt-b2.sample: run_compiled_y 310 of ~2,300 active samples,
// exec_call_d_args 181, LazyDef.force_compiled 82, _tlv_get_addr 64, ftab_give
// 40, run_jsl_light 37). Every call of a def asked run_jsl_light for the light
// run of a join of slices (fannkuch-redux's rotate and flip,
// https://github.com/cx-home/cx-core-code/issues/297) and was refused inside it
// — a call, an optional answer and a thread-local write a call for a def whose
// body is no such join. The call site reads the body's two flags and asks only
// for a join of slices.

fn light_try_run(prog string) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	g_jsl_tries = 0
	g_jsl_runs = 0
	g_jsl_probe = true
	// the issue's cell runs CX_NATIVE=0: a hot def turned native answers its
	// calls with no compiled run, so no light run is counted (box-p, native on:
	// 0 runs on 5a2dca18 itself; box-2 and CX_NATIVE=0 read 80)
	g_native_try_off = true
	got := eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
	g_native_try_off = false
	g_jsl_probe = false
	return got.trim_space(), g_jsl_tries, g_jsl_runs
}

const light_try_trees = '[?def tree (\$depth)\n' +
	'  [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]\n' +
	'[?def check (\$node)\n' +
	'  [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]\n'

fn test_a_def_that_is_no_join_of_slices_asks_for_no_light_run() {
	got, tries, _ := light_try_run(light_try_trees + '[\$check [\$tree 10]]')
	assert got == '2047', got
	assert tries == 0, '${tries} calls of tree and check asked for the light run of a join of slices (each was refused inside run_jsl_light)'
}

fn test_a_join_of_slices_still_takes_the_light_run() {
	if compiled_off_skip(@FN) {
		return
	}
	prog := "[?lib 'cx-stdlib/array' as=array]\n" +
		'[?def rp (\$p \$len)\n' +
		'  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
		'[?def twice (\$p \$k) [\$rp [\$rp \$p \$k] \$k]]\n' +
		'[\$sum [?for [in \$i [\$range 1 40]] [yield [\$first [\$twice [7, 1, 2, 3, 4, 5, 6] [+ 2 [% \$i 5]]]]]]]'
	got, tries, runs := light_try_run(prog)
	assert got == '280', got
	// twice calls rp twice from a compiled body: those calls ask, and the join is made at its final size
	assert tries >= 40, 'only ${tries} calls of rp asked for the light run (80 calls from a compiled def)'
	assert runs >= 40, 'only ${runs} joins of slices were made at their final size'
}
