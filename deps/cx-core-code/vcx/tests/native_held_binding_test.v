module main

import os
import testenv

// native_held_binding_test.v — a native tree answer a [?let] binds is held in
// its arena (cx-private#1934, lever 8b; performance_budget.md §6 "A native
// answer held by a binding"; cxdm.md §2.10): `[= $big [$tree 14]]` answers
// natively and stays where it was built; `[$check $big]` (native, its
// signature names the tree type) takes it by its handle — no conversion, no
// item cap, nothing declined; a walker reader of the binding ([?count] over
// it) forces it once into the walker's nested arrays and reads the same
// value; the answers equal the walker's throughout.

const held_defs = '[?def tree (\$depth) [?if [= \$depth 0] [then []] [else [?let [= \$d [- \$depth 1]] [[\$tree \$d], [\$tree \$d]]]]]]
[?def check (\$node) [?match \$node [case [\$left, \$right] [+ 1 [\$check \$left] [\$check \$right]]] [else 1]]]'

// three warm-up calls under the cap (tree and check sign on them), then run as
// the program's next top-level form (a [?do] at the top level answers null) —
// a def called once, so its own body stays on the compiled tree, whose [?let]
// binds the 2^14-node tree (over the 4,096-item cap) and checks it three times
const held_native = '${held_defs}
[?def run (\$n) [?let [= \$big [\$tree \$n]] ([\$check \$big], [\$check \$big], [\$check \$big])]]
([\$check [\$tree 3]], [\$check [\$tree 3]], [\$check [\$tree 3]])
[\$run 14]'

// the same binding read by the walker twice: its item count, then its first
// item's, around a native check of it
const held_walker_read = '${held_defs}
[?def run (\$n) [?let [= \$big [\$tree \$n]] ([\$count \$big], [\$check \$big], [\$count [\$first \$big]])]]
([\$check [\$tree 3]], [\$check [\$tree 3]], [\$check [\$tree 3]])
[\$run 14]'

// the held [$tree 14] arena with one static leaf per unit: 10 chunks of 64 KB
const held_arena_bound = i64(10 * 65536)

// cx-examples#249 change 14: a def call's tree answer passed straight to a
// def call — binary-trees' [\$check [\$tree \$stretch]] — is held as a
// binding's is: in a def run on the compiled tree (called once), the native
// check takes [\$tree 14]'s answer by its handle, nothing read back
const held_arg_native = '${held_defs}
[?def run (\$n) [?str "stretch {[\$check [\$tree \$n]]}"]]
([\$check [\$tree 3]], [\$check [\$tree 3]], [\$check [\$tree 3]])
[\$run 14]'

// the same argument given to a def the native backend refuses (its body
// builds a string): the held answer is forced once for it
const held_arg_walker = '${held_defs}
[?def size (\$t) [?str "{[\$count \$t]} {[\$count [\$first \$t]]}"]]
[?def run (\$n) [\$size [\$tree \$n]]]
([\$check [\$tree 3]], [\$check [\$tree 3]], [\$check [\$tree 3]])
[\$run 14]'

// the program's first call of tree is its largest (binary-trees' stretch
// line): no warm-up, so in a first process that call is the run in which tree's
// answer shape is learned; a second process over the same native cache finds
// tree's and check's learned shapes and libraries there and runs them at their
// first call (cx-examples#249 change 15)
const held_first_call = '${held_defs}
[?def run (\$n) [?str "stretch {[\$check [\$tree \$n]]}"]]
[\$run 14]'

fn held_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

// held_answers: the program's answer lines of a run whose output is stdout
// and stderr in one stream. The answer has no newline of its own, so a trace
// line a build thread writes after it, before the process ends, joins it
// ('6766cx-native: <cache>/<key>.tcc in memory': cx-core-code tcc-2088/cost-r5
// set run, box-2 11-27 20:5x; libtcc in cx builds a unit in ~5 ms, so a build
// started near the end finishes there): the part before such a line is the
// answer
fn held_answers(r os.Result) string {
	return r.output.split_into_lines().filter(!it.starts_with('cx-')).map(it.all_before('cx-native: ')).join('\n')
}

fn test_a_bound_native_tree_answer_is_held_and_taken_by_handle() {
	walker := held_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', held_native)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('32767'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_held_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1'
	r := held_run(env, held_native)
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'no native function answered: ${r.output}'
	held := lines.filter(it.starts_with('cx-native: held tree answer'))
	assert held.len == 1, 'the bound [\$tree 14] answer held once: ${held.len} in ${r.output}'
	// the held arena's size (lever 9, one leaf): the 2^14-node tree's 8,192
	// leaves are one static `[]` per unit, not an arena header each — the
	// arena reads 10 chunks of 64 KB (655,360 bytes); 12 (786,432) with a
	// header per leaf
	held_bytes := held[0].all_after('(').all_before(' bytes').i64()
	assert held_bytes > 0 && held_bytes <= held_arena_bound, 'the held [\$tree 14] arena: ${held_bytes} bytes, the bound ${held_arena_bound} (one leaf per unit, performance_budget.md §6): ${held[0]}'
	taken := lines.filter(it.starts_with('cx-native: held tree taken by handle'))
	assert taken.len == 3, 'three [\$check \$big] calls over the handle: ${taken.len} in ${r.output}'
	forced := lines.filter(it.starts_with('cx-native: held tree forced'))
	assert forced.len == 0, 'nothing read the binding as the walker: ${forced}'
	declined := lines.filter(it.starts_with('cx-native: argument') && it.contains('declined'))
	assert declined.len == 0, 'a call over the held tree was declined: ${declined}'
	assert held_answers(r) == walker.output.trim_space(), 'native ${r.output} vs walker ${walker.output}'
}

fn test_a_walker_reader_forces_the_held_tree_once() {
	walker := held_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', held_walker_read)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_heldw_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1'
	r := held_run(env, held_walker_read)
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	held := lines.filter(it.starts_with('cx-native: held tree answer'))
	assert held.len == 1, 'the bound answer held once: ${held.len} in ${r.output}'
	forced := lines.filter(it.starts_with('cx-native: held tree forced'))
	assert forced.len == 1, 'two walker reads of the binding force it once: ${forced.len} in ${r.output}'
	assert held_answers(r) == walker.output.trim_space(), 'native ${r.output} vs walker ${walker.output}'
}

fn held_trace(tag string, program string) (os.Result, os.Result, []string) {
	walker := held_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	dir := os.join_path(os.temp_dir(), 'cx_held${tag}_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	r := held_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	return walker, r, r.output.split_into_lines()
}

fn test_a_def_calls_tree_answer_given_to_a_native_def_is_held_and_taken_by_handle() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	walker, r, lines := held_trace('a', held_arg_native)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('stretch 32767'), walker.output
	assert r.exit_code == 0, r.output
	held := lines.filter(it.starts_with('cx-native: held tree answer'))
	assert held.len == 1, 'the argument [\$tree 14] answer held once: ${held.len} in ${r.output}'
	taken := lines.filter(it.starts_with('cx-native: held tree taken by handle'))
	assert taken.len == 1, 'the native check takes it by its handle: ${taken.len} in ${r.output}'
	forced := lines.filter(it.starts_with('cx-native: held tree forced'))
	assert forced.len == 0, 'nothing read the argument as the walker: ${forced}'
	assert held_answers(r) == walker.output.trim_space(), 'native ${r.output} vs walker ${walker.output}'
}

fn test_a_held_argument_given_to_a_walker_def_is_forced_once() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	walker, r, lines := held_trace('b', held_arg_walker)
	assert walker.exit_code == 0, walker.output
	assert r.exit_code == 0, r.output
	held := lines.filter(it.starts_with('cx-native: held tree answer'))
	assert held.len == 1, 'the argument answer held once: ${held.len} in ${r.output}'
	forced := lines.filter(it.starts_with('cx-native: held tree forced'))
	assert forced.len == 1, 'the walker def reads it forced once: ${forced.len} in ${r.output}'
	assert held_answers(r) == walker.output.trim_space(), 'native ${r.output} vs walker ${walker.output}'
}

fn test_a_second_process_runs_a_learned_def_natively_at_its_first_call() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	walker := held_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', held_first_call)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('stretch 32767'), walker.output
	dir := os.join_path(os.temp_dir(), 'cx_heldc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1'
	// the first process builds its libraries on the calling thread (sync), so both are in the cache at its exit
	first := held_run('${env} CX_NATIVE=sync', held_first_call)
	assert first.exit_code == 0, first.output
	assert held_answers(first) == walker.output.trim_space(), 'first ${first.output} vs walker ${walker.output}'
	second := held_run(env, held_first_call)
	assert second.exit_code == 0, second.output
	lines := second.output.split_into_lines()
	held := lines.filter(it.starts_with('cx-native: held tree answer'))
	assert held.len == 1, 'the second process holds the first [\$tree 14] answer: ${held.len} in ${second.output}'
	taken := lines.filter(it.starts_with('cx-native: held tree taken by handle'))
	assert taken.len == 1, 'and its check takes it by its handle: ${taken.len} in ${second.output}'
	assert held_answers(second) == walker.output.trim_space(), 'second ${second.output} vs walker ${walker.output}'
}

// a learned shape in the cache is a hint (cx-examples#249 change 15): a shape
// that is not the def's — one whose generation refuses, or whose native run
// bails — is forgotten in the process AND removed from the cache, and the
// def learns its shape from its own runs as before; the next process reads
// the right one. Every answer is the walker's.
fn test_a_wrong_cached_shape_is_forgotten_and_the_right_one_relearned() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	walker := held_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', held_first_call)
	assert walker.exit_code == 0, walker.output
	for wrong in ['f', 's', 'A[m0:;i]'] {
		dir := os.join_path(os.temp_dir(), 'cx_heldw_${os.getpid()}')
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1'
		first := held_run(env, held_first_call)
		assert first.exit_code == 0, first.output
		cache := os.join_path(dir, '.cache', 'cx-native')
		seeds := os.ls(cache) or { []string{} }.filter(it.ends_with('.seed'))
		assert seeds.len == 2, 'tree and check keep their shapes: ${seeds}'
		mut right := map[string]string{}
		for s in seeds {
			p := os.join_path(cache, s)
			right[s] = os.read_file(p) or { '' }
			os.write_file(p, wrong) or { panic(err) }
		}
		second := held_run(env, held_first_call)
		assert second.exit_code == 0, second.output
		assert held_answers(second) == walker.output.trim_space(), 'wrong shape ${wrong}: ${second.output} vs walker ${walker.output}'
		lines := second.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: learned shape from the cache')).len == 2, second.output
		assert lines.filter(it.starts_with('cx-native: cached shape forgotten')).len == 2, 'both wrong shapes forgotten: ${second.output}'
		for s, want in right {
			got := os.read_file(os.join_path(cache, s)) or { '(none)' }
			assert got == want, 'the cache holds ${s} = ${got} after the wrong ${wrong}, not the def\'s learned ${want}'
		}
	}
}

// cx-examples#249 change 16: in a first process — no native cache, the
// default build on a background thread — the call whose answer the caller
// holds signs its def at that call: tree's first and largest call, given
// straight to check, generates on the tree shape, is built on the calling
// thread and answers held; check, given that held tree, signs at its own first
// call and takes it by its handle. Before, that first call was the run in
// which tree learned its answer shape, built as nested arrays and copied into
// check's arena (binary-trees 21's cold run: 939–1,020 MB). Both shapes are
// kept in the cache, as a learned shape is (change 15).
fn test_a_first_process_signs_a_held_call_and_holds_its_tree_answer() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	walker := held_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', held_first_call)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('stretch 32767'), walker.output
	dir := os.join_path(os.temp_dir(), 'cx_heldf_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	r := held_run('HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1', held_first_call)
	assert r.exit_code == 0, r.output
	lines := r.output.split_into_lines()
	signed := lines.filter(it.starts_with('cx-native: signed at a held call'))
	assert signed.len == 2, 'tree and check signed at their first call: ${signed.len} in ${r.output}'
	// a shape tried at a held call that does not generate is no refusal: the
	// next shape is tried, and a def no shape generates learns as before
	refused := lines.filter(it.starts_with('cx-native: refused'))
	assert refused.len == 0, 'a shape tried at a held call is no refusal: ${refused}'
	held := lines.filter(it.starts_with('cx-native: held tree answer'))
	assert held.len == 1, 'the first process holds the first [\$tree 14] answer: ${held.len} in ${r.output}'
	taken := lines.filter(it.starts_with('cx-native: held tree taken by handle'))
	assert taken.len == 1, 'and its check takes it by its handle: ${taken.len} in ${r.output}'
	forced := lines.filter(it.starts_with('cx-native: held tree forced'))
	assert forced.len == 0, 'nothing read the answer as the walker: ${forced}'
	assert held_answers(r) == walker.output.trim_space(), 'first ${r.output} vs walker ${walker.output}'
	cache := os.join_path(dir, '.cache', 'cx-native')
	seeds := os.ls(cache) or { []string{} }.filter(it.ends_with('.seed'))
	assert seeds.len == 2, 'tree and check keep their shapes: ${seeds}'
}

// a held call of a def whose answer is no tree (fib's int) is not signed
// there: the def learns its shape from its own runs as before (change 16)
const held_scalar = '[?def fib (\$n) [?if [< \$n 2] [then \$n] [else [+ [\$fib [- \$n 1]] [\$fib [- \$n 2]]]]]]
[?def run (\$n) [?let [= \$x [\$fib \$n]] [+ \$x 1]]]
[\$run 20]'

fn test_a_held_call_of_a_def_answering_no_tree_is_not_signed_there() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_helds_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	r := held_run('HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1', held_scalar)
	assert r.exit_code == 0, r.output
	assert held_answers(r) == '6766', r.output
	signed := r.output.split_into_lines().filter(it.starts_with('cx-native: signed at a held call'))
	assert signed.len == 0, 'fib answers no tree: ${signed}'
}
