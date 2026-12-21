module code

import time

// compiled_join_slices_test.v — https://github.com/cx-home/cx-core-code/issues/297
// (fannkuch-redux under [par], cx interpreted 10.5x Python per worker). One
// worker's profile (box-2, n=10, no [par]): the array verbs were 38 % of the
// samples — every flip `[$array:join ([$array:reverse [$array:subarray P 1 L]],
// [$array:subarray P L+1 N])]` made four arrays and every rotation four, so
// allocation was 27 % and collection 14 %. A compiled call of the join over a
// sequence literal of subarray calls (each written in place, or a reverse
// written in place over one) whose defs are the ones the natives answer is
// made at its final size, each piece copied once from its source array
// (exec_call_d_jsl); every other shape, value or refusal goes the ordinary way
// with the operands already evaluated (none twice).

// jsl_u names the program's two defs afresh for this run (rotate-u<N>, rp-u<N>):
// a def that ran natively in an earlier process turns native at its first call
// (the on-disk seed, keyed by the def's text), and a native call is not the
// compiled tree's — box-p 11-21 read 0 of 400 on a box whose cache held rp. Under
// a fresh name a def's first native_hot_runs calls run on the compiled tree.
fn jsl_u(prog string) string {
	u := '-u${time.now().unix_nano()}x${time.sys_mono_now()}'
	return prog.replace('[?def rotate ', '[?def rotate${u} ').replace('[\$rotate ', '[\$rotate${u} ').replace('[?def rp ',
		'[?def rp${u} ').replace('[\$rp ', '[\$rp${u} ').replace('[?def run ', '[?def run${u} ').replace('[\$run ',
		'[\$run${u} ')
}

fn jsl_probe_run(prog string) (string, u64) {
	got, runs, _ := jsl_probe_run_e(prog)
	return got, runs
}

// jsl_probe_run_e also answers how many times the compiled tree ran a join of
// slices written in place (fused or not)
fn jsl_probe_run_e(prog string) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	g_jsl_runs = 0
	g_jsl_enters = 0
	g_jsl_probe = true
	got := eval_code('', jsl_u(prog), 'cx') or { 'ERR ${err.msg()}' }
	g_jsl_probe = false
	return got.trim_space(), g_jsl_runs, g_jsl_enters
}

const jsl_lib = "[?lib 'cx-stdlib/array' as=array]\n" +
	'[?def rotate (\$p \$len \$d)\n' +
	'  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n' +
	'[?def rp (\$p \$len)\n' +
	'  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]\n'

fn test_a_join_of_slices_written_in_place_is_made_at_its_final_size() {
	if compiled_off_skip(@FN) {
		return
	}
	prog := jsl_lib + '[\$count [?for [in \$i [\$range 1 200]] [yield [\$rp [\$rotate [0, 1, 2, 3, 4, 5, 6] 7 [% \$i 7]] [+ 1 [% \$i 7]]]]]]'
	got, runs, enters := jsl_probe_run_e(prog)
	assert got == '200', got
	// each def's first 64 calls run on the compiled tree, later ones may run natively
	assert enters >= 100, 'the compiled tree ran only ${enters} joins of slices'
	assert runs == enters, 'only ${runs} of ${enters} joins of slices were made at their final size (each made its pieces, a sequence of them, then the join)'
}

fn test_the_fused_join_answers_what_the_walker_answers() {
	for prog, want in {
		// a rotation and a reversed prefix, every length
		'[\$rotate [0, 1, 2, 3, 4] 5 2]':                       '[2, 3, 4, 0, 1]'
		'[\$rotate [0, 1, 2, 3, 4] 3 1]':                       '[1, 2, 0, 3, 4]'
		'[\$rotate [0, 1, 2, 3, 4] 5 0]':                       '[0, 1, 2, 3, 4]'
		'[\$rp [3, 1, 2, 0] 4]':                                '[0, 2, 1, 3]'
		'[\$rp [3, 1, 2, 0] 1]':                                '[3, 1, 2, 0]'
		'[\$rp [7] 1]':                                         '[7]'
		// a LENGTH past the end clamps (array.md §3), an empty piece adds nothing
		'[\$array:join ([\$array:subarray [1, 2, 3] 2 9], [\$array:subarray [4, 5] 3 0])]': '[2, 3]'
		// items of any kind keep their kind
		'[\$rp ["a", (1, 2), {k: 1}] 2]':                       "[(1, 2), 'a', {k: 1}]"
	} {
		got, _ := jsl_probe_run(jsl_lib + prog)
		assert got == want, '${prog}: ${got}'
	}
}

fn test_a_refused_piece_refuses_as_the_walker_does() {
	got, _ := jsl_probe_run(jsl_lib + '[?def bad (\$p) [\$array:join ([\$array:subarray \$p 9 1], [\$array:subarray \$p 1 1])]]\n[\$bad [1, 2]]')
	assert got.contains('position 9 is out of range'), got
	got2, _ := jsl_probe_run(jsl_lib + '[?def neg (\$p) [\$array:join ([\$array:reverse [\$array:subarray \$p 1 -1]])]]\n[\$neg [1, 2]]')
	assert got2.contains('LENGTH must be non-negative'), got2
	got3, _ := jsl_probe_run(jsl_lib + '[?def nota (\$p) [\$array:join ([\$array:subarray \$p 1 1])]]\n[\$nota "text"]')
	assert got3.contains('must be an array'), got3
}

fn test_a_shadowed_verb_is_called_not_fused() {
	prog := "[?lib 'cx-stdlib/array' as=array]\n" +
		'[?def sub (\$p \$s \$l) [\$array:subarray \$p \$s \$l]]\n' +
		'[?def two (\$p) [\$array:join ([\$sub \$p 2 1], [\$sub \$p 1 1])]]\n' +
		'[\$two [5, 6]]'
	got, runs := jsl_probe_run(prog)
	assert got == '[6, 5]', got
	assert runs == 0, 'a join over a def of the program\'s own was fused (${runs})'
}

// https://github.com/cx-home/cx-core-code/issues/297, second lever: with the
// join made at its final size, one worker's profile (box-p, n=10, cx
// interpreted) put 66 % of its samples in exec_call_d_jsl, and 18 % of the
// worker in jsl_fwd alone: every flip resolved the join, subarray and reverse
// names again (call_d_closure, the forwarder checks, an empty labels array and
// an empty argument array per name — under vgc both allocate a block). What one
// run of a site found holds while its defining scope and the program state do
// not move (JslMemo, as BokMemo for cx-private#1923).
fn jsl_checks_run(prog string) (string, u64, u64, u64) {
	got, runs, enters := jsl_probe_run_e(prog)
	return got, runs, enters, g_jsl_checks
}

fn test_a_join_of_slices_resolves_its_names_once_while_its_scope_holds_still() {
	if compiled_off_skip(@FN) {
		return
	}
	g_jsl_checks = 0
	prog := jsl_lib + '[\$count [?for [in \$i [\$range 1 200]] [yield [\$rp [\$rotate [0, 1, 2, 3, 4, 5, 6] 7 [% \$i 7]] [+ 1 [% \$i 7]]]]]]'
	got, runs, enters, checks := jsl_checks_run(prog)
	assert got == '200', got
	assert enters >= 100 && runs == enters, '${runs} fused of ${enters}'
	// two sites (rotate's join, rp's join): each resolves its names on its first run
	assert checks <= 4, '${checks} full name resolutions for ${enters} joins of slices: each join resolved its names again'
}

// https://github.com/cx-home/cx-core-code/issues/297, third lever: on fix 2 one
// worker's profile (box-p, n=10, cx interpreted) still spent 14 % in exec_call_b,
// most of it `[$count $p]` of every flip and rotation: a heap argument array
// (under vgc a block, and with it collections) and invoke_builtin's walk of
// the builtin names, to read an array's length. A compiled `[$count X]` of an
// array value answers its item count on the call itself (count_items' own
// answer for an array node); every other value takes the builtin as before.
fn test_a_compiled_count_of_an_array_answers_without_the_builtin_call() {
	if compiled_off_skip(@FN) {
		return
	}
	g_cnt_lane = 0
	prog := jsl_lib + '[\$count [?for [in \$i [\$range 1 200]] [yield [\$rp [\$rotate [0, 1, 2, 3, 4, 5, 6] 7 [% \$i 7]] [+ 1 [% \$i 7]]]]]]'
	got, runs, enters := jsl_probe_run_e(prog)
	assert got == '200', got
	assert enters >= 100 && runs == enters, '${runs} fused of ${enters}'
	// each compiled join reads [$count $p] of its array once
	assert g_cnt_lane >= enters, 'only ${g_cnt_lane} of ${enters} compiled counts of an array answered on the call'
}

fn test_a_compiled_count_answers_as_the_builtin_does() {
	prog := '[?def n (\$x) [\$count \$x]]\n' +
		'[?for-array [in \$i [\$range 1 3]] [yield [[\$n [1, 2, 3]], [\$n []], [\$n {a: 1, b: 2}], [\$n \'s\'], [\$n [\$range 1 4]], [\$n [?for [in \$j [\$range 1 5]] [yield \$j]]]]]]'
	got, _ := jsl_probe_run(prog)
	assert got == '[[3, 0, 2, 1, 4, 5], [3, 0, 2, 1, 4, 5], [3, 0, 2, 1, 4, 5]]', got
}

// https://github.com/cx-home/cx-core-code/issues/297, fourth lever: on fix 3 a
// fannkuch-redux worker still paid forward_native_fast for every
// `[$array:get $p 1]` of every flip (~10 % of its samples): the call site's
// closure resolution, the forwarder's checks (the native's name probed in the
// defining scope's closure and binding tables, its captures), then
// forward_native_call's walk to the array family and its arity/kind checks. A
// compiled `[$array:get A I]` whose get is cx-stdlib/array's forwarder (found
// once per site while its scope holds still, as a join of slices is) answers a
// plain array's item on the call; every other value runs the call as before.
fn jsg_probe_run(prog string) (string, u64, u64) {
	caps_set_all()
	effects_trace_disable()
	g_jsg_enters = 0
	g_jsg_lane = 0
	g_jsl_probe = true
	got := eval_code('', jsl_u(prog), 'cx') or { 'ERR ${err.msg()}' }
	g_jsl_probe = false
	return got.trim_space(), g_jsg_lane, g_jsg_enters
}

const jsg_lib = "[?lib 'cx-stdlib/array' as=array]\n" + '[?def run (\$p \$i) [+ [\$array:get \$p \$i] 0]]\n'

fn test_a_compiled_get_of_a_plain_array_answers_on_the_call() {
	if compiled_off_skip(@FN) {
		return
	}
	prog := jsg_lib + '[\$sum [?for [in \$i [\$range 1 200]] [yield [\$run [5, 6, 7, 8] [+ 1 [% \$i 4]]]]]]'
	got, lane, enters := jsg_probe_run(prog)
	assert got == '1300', got
	assert enters >= 50, 'the compiled tree ran only ${enters} gets written as [\$array:get A I]'
	assert lane == enters, 'only ${lane} of ${enters} compiled gets of a plain array answered on the call'
}

fn test_a_compiled_get_answers_and_refuses_as_the_call_does() {
	for args in ['[5, 6, 7] 1', '[5, 6, 7] 3', '[5, 6, 7] 0', '[5, 6, 7] 4', '[5, 6, 7] -1', "[5, 6, 7] 'x'",
		'[5, 6, 7] 1.0', '{a: 1} 1', "'abc' 1", '[] 1', '[(1, 2), {k: 1}] 2', '[?for-array [in \$j [\$range 1 3]] [yield \$j]] 2'] {
		prog := "[?lib 'cx-stdlib/array' as=array]\n[?def run (\$p \$i) [\$array:get \$p \$i]]\n" +
			'[?for-array [in \$k [\$range 1 3]] [yield [\$run ${args}]]]'
		mine, _, _ := jsg_probe_run(prog)
		// the forwarders off: every get runs cx-stdlib/array's def body
		g_fwd_native_off = true
		want, _, _ := jsg_probe_run(prog)
		g_fwd_native_off = false
		assert mine == want, '${args}: ${mine} vs the def body ${want}'
	}
}

// https://github.com/cx-home/cx-core-code/issues/297, fifth lever: on fix 4 every
// flip still made two heap blocks for its answer — the joined items buffer and
// the ArrayNode boxing it — and a worker's allocation and collection are a fifth
// of its samples. A fused join of up to jsl_pack_max items gathers its pieces on
// the stack and answers ONE block (cx.mk_array_packed: the ArrayNode and its
// items together), read exactly as before.
fn test_a_fused_join_answers_one_heap_block() {
	if compiled_off_skip(@FN) {
		return
	}
	g_jsl_one_block = 0
	prog := jsl_lib + '[\$count [?for [in \$i [\$range 1 200]] [yield [\$rp [\$rotate [0, 1, 2, 3, 4, 5, 6] 7 [% \$i 7]] [+ 1 [% \$i 7]]]]]]'
	got, runs, enters := jsl_probe_run_e(prog)
	assert got == '200', got
	assert enters >= 100 && runs == enters, '${runs} fused of ${enters}'
	assert g_jsl_one_block == runs, 'only ${g_jsl_one_block} of ${runs} fused joins answered one heap block (the items buffer and the ArrayNode apart)'
	// a join longer than jsl_pack_max answers as before (two blocks), the same items
	long := '[\$rp [?to-array [?for [in \$i [\$range 1 40]] [yield \$i]]] 3]'
	got2, _ := jsl_probe_run(jsl_lib + '[?str "{[\$count ' + long + ']} {[\$array:get ' + long + ' 1]} {[\$array:get ' + long + ' 40]}"]')
	assert got2 == "'40 3 40'", got2
}

// https://github.com/cx-home/cx-core-code/issues/297 (perf-297 lever 2): a compiled
// call of a def whose body is a fused join with pure operands (rotate, rp) runs the
// join over the call's own slots without run_compiled_y's entry and exit — the
// native try, the run guards, the call depth, the CRun of the full run; a worker
// made one such call per flip and per rotation. The answers are the full run's.
fn test_a_compiled_call_of_a_pure_join_def_runs_light() {
	if compiled_off_skip(@FN) {
		return
	}
	g_jsl_light = 0
	prog := jsl_lib + '[?def run (\$n) [\$count [?for [in \$i [\$range 1 \$n]] [yield [\$rp [\$rotate [0, 1, 2, 3, 4, 5, 6] 7 [% \$i 7]] [+ 1 [% \$i 7]]]]]]]\n[\$run 200]'
	// the issue's cell runs CX_NATIVE=0: native code answers no call here
	g_native_try_off = true
	defer {
		g_native_try_off = false
	}
	got, _, enters := jsl_probe_run_e(prog)
	assert got == '200', got
	assert g_jsl_light >= 300, 'only ${g_jsl_light} of ${enters} calls of a pure join def ran light'
	for call, want in {
		'[\$rotate [0, 1, 2, 3, 4] 5 2]':  '[2, 3, 4, 0, 1]'
		'[\$rp [3, 1, 2, 0] 4]':           '[0, 2, 1, 3]'
		'[\$rp ["a", (1, 2), {k: 1}] 2]':  "[(1, 2), 'a', {k: 1}]"
		'[\$rp [1, 2, 3] 9]':              'ERR'
		'[\$rotate [1, 2, 3] 3 "x"]':      'ERR'
	} {
		got2, _ := jsl_probe_run(jsl_lib + '[?def run (\$n) [?let [= \$v ' + call + '] \$v]]\n[\$run 1]')
		if want == 'ERR' {
			walker, _ := jsl_probe_run(jsl_lib + call)
			assert got2 == walker, '${call}: ${got2} vs the walker ${walker}'
		} else {
			assert got2 == want, '${call}: ${got2}'
		}
	}
}

// https://github.com/cx-home/cx-core-code/issues/297 (perf-297c lever 4c): a
// fused join's piece over a plain array reads its items on the node — a plain
// ArrayNode is neither a [?meta] wrapper nor a persistent vector, so jsl_span's
// two unwraps (arr_pvec_of, arr_value_items: meta_unwrap each) answered it
// unchanged at every flip (~6 % of a [par 28] worker's samples, perf-297c
// profile 11-26). Every other value reads as before; the answers are the same.
fn test_a_join_piece_over_a_plain_array_reads_its_items_in_place() {
	if compiled_off_skip(@FN) {
		return
	}
	g_jsl_span_flat = 0
	prog := jsl_lib + '[\$count [?for [in \$i [\$range 1 200]] [yield [\$rp [\$rotate [0, 1, 2, 3, 4, 5, 6] 7 [% \$i 7]] [+ 1 [% \$i 7]]]]]]'
	got, runs, _ := jsl_probe_run_e(prog)
	assert got == '200', got
	// rotate has three pieces, rp two: five a fused pair
	assert runs >= 100 && g_jsl_span_flat >= runs * 2, 'only ${g_jsl_span_flat} pieces of ${runs} fused joins read in place'
	// a [?meta]-wrapped array is unwrapped as before
	got2, _ := jsl_probe_run(jsl_lib + '[\$rp [?meta {a: 1} [3, 1, 2, 0]] 4]')
	want2, _ := jsl_probe_run("[?lib 'cx-stdlib/array' as=array]\n[\$array:join ([\$array:reverse [\$array:subarray [?meta {a: 1} [3, 1, 2, 0]] 1 4]], [\$array:subarray [?meta {a: 1} [3, 1, 2, 0]] 5 4])]")
	assert got2 == want2, '${got2} vs ${want2}'
}
