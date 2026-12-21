module main

import os
import testenv

// native_effects_async_test.v — family C of native effects, futures (cx-private#2046,
// the native effects design §2): a program of two [?async] futures awaited, built
// with `cx build --native --native-only`, answers the walker's and passes the strict
// check. Split from native_effects_par_test.v: the compiled tree has no arm for
// [?async] / [?await] (a def holding one has no compiled tree), so this stays red
// until that arm exists; the [par] half does not wait on it.

const nea_async_program = "[?def tri (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield \$i]]]]
[?def both impure (\$a \$b) [?let [= \$x [?async [\$tri \$a]]] [= \$y [?async [\$tri \$b]]] [+ [?await \$x] [?await \$y]]]]
[\$both 1000 2000]
"

fn nea_build(name string, src string) (os.Result, string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-nep-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	r := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_MAP_PAR_MIN=100 ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	return r, out, dir
}

fn nea_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) || os.find_abs_path_of_executable('cc') or { '' } == '' {
		println('skip: no link kit at ${kit} (make cli-kit) or no C compiler')
		return false
	}
	return true
}

fn nea_walker(src string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all -e ${os.quoted_path(src)}')
}

fn test_a_future_runs_in_native_code_and_answers_the_walkers() {
	if !nea_kit() {
		return
	}
	walker := nea_walker(nea_async_program)
	assert walker.exit_code == 0, walker.output
	r, out, dir := nea_build('fut', nea_async_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, '--native-only build: ${r.output}'
	run := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_STRICT=1 ${os.quoted_path(out)}')
	assert run.exit_code == 0, 'strict run: ${run.output}'
	assert run.output.trim_space() == walker.output.trim_space(), '${run.output} vs ${walker.output}'
}

// a future the native subset does not take keeps the walker's own future: a
// handle that escapes its [?let] answers the handle, and an [?await] inside a
// [?fn] is not a plain read of the future (compiled_def.v async_admits)
const nea_escape_program = "[?def tri (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield \$i]]]]
[?def esc impure (\$a) [?let [= \$x [?async [\$tri \$a]]] \$x]]
[?def inner impure (\$a) [?let [= \$x [?async [\$tri \$a]]] [= \$g [?fn () [?await \$x]]] [\$g]]]
[\$esc 10]
[\$inner 20]
[\$inner 20]
"

fn test_a_future_the_subset_does_not_take_keeps_the_walkers_answer() {
	cx := testenv.cx_bin()
	walker := nea_walker(nea_escape_program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('future-handle'), walker.output
	dir := os.join_path(os.temp_dir(), 'cx-nep-esc-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'esc.cx')
	os.write_file(prog, nea_escape_program) or { panic(err) }
	run := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE=sync ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == walker.output.trim_space(), '${run.output} vs ${walker.output}'
}

// family C piece 5 (cx-private#2046, futures run concurrently): two independent
// futures awaited later run on threads of their own in native code — both are
// in flight before the first [?await] joins (the runtime's 'future on a thread,
// N in flight' trace reads 2), each body's scalar answer is read back at its
// [?await], and the program answers the walker's; CX_NATIVE_ASYNC_THREAD=0 runs
// the same executable's unit with each future in place (no thread, still native
// under the strict check) and answers the same
const nea_conc_program = "[?def tri (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield \$i]]]]
[?def both impure (\$a \$b) [?let [= \$x [?async [\$tri \$a]]] [= \$y [?async [\$tri \$b]]] [+ [?await \$x] [?await \$y]]]]
[\$both 3000000 4000000]
"

fn nea_answer(out string) string {
	mut keep := []string{}
	for l in out.split_into_lines() {
		if !l.starts_with('cx-native') {
			keep << l
		}
	}
	return keep.join('\n').trim_space()
}

fn test_two_independent_futures_run_concurrently_in_native_code() {
	if !nea_kit() {
		return
	}
	walker := nea_walker(nea_conc_program)
	assert walker.exit_code == 0, walker.output
	r, out, dir := nea_build('conc', nea_conc_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, '--native-only build: ${r.output}'
	run := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=1 ${os.quoted_path(out)}')
	assert run.exit_code == 0, 'strict run: ${run.output}'
	assert nea_answer(run.output) == walker.output.trim_space(), '${run.output} vs ${walker.output}'
	assert run.output.contains('cx-native: future on a thread, 2 in flight'), 'both futures in flight before the first await: ${run.output}'
	seq := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=1 CX_NATIVE_ASYNC_THREAD=0 ${os.quoted_path(out)}')
	assert seq.exit_code == 0, seq.output
	assert nea_answer(seq.output) == walker.output.trim_space(), '${seq.output} vs ${walker.output}'
	assert !seq.output.contains('future on a thread'), seq.output
}

// family C piece 6 (cx-private#2046, futures beyond scalar): two independent
// futures whose bodies answer a list (a row of floats each, the shape
// spectral-norm's and mandelbrot's rows have) run on threads of their own in
// native code — both in flight before the first [?await] joins — and each
// list is read back whole at its [?await]: the program answers the walker's
// under the strict check, and CX_NATIVE_ASYNC_THREAD=0 (each future in place,
// still native) answers the same. Red before piece 6: the native backend
// refused the def at '[?async] answering arr', so --native-only wrote no
// executable.
const nea_list_program = "[?def row (\$n) [?for-array [in \$i [\$range 1 \$n]] [yield [/ 1.0e0 \$i]]]]
[?def both impure (\$a \$b) [?let [= \$x [?async [\$row \$a]]] [= \$y [?async [\$row \$b]]] [+ [\$sum [?await \$x]] [\$sum [?await \$y]]]]]
[\$both 2000000 3000000]
"

fn test_two_futures_answering_lists_run_concurrently_in_native_code() {
	if !nea_kit() {
		return
	}
	walker := nea_walker(nea_list_program)
	assert walker.exit_code == 0, walker.output
	r, out, dir := nea_build('lst', nea_list_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, '--native-only build: ${r.output}'
	run := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=1 ${os.quoted_path(out)}')
	assert run.exit_code == 0, 'strict run: ${run.output}'
	assert nea_answer(run.output) == walker.output.trim_space(), '${run.output} vs ${walker.output}'
	assert run.output.contains('cx-native: future on a thread, 2 in flight'), 'both list futures in flight before the first await: ${run.output}'
	seq := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=1 CX_NATIVE_ASYNC_THREAD=0 ${os.quoted_path(out)}')
	assert seq.exit_code == 0, seq.output
	assert nea_answer(seq.output) == walker.output.trim_space(), '${seq.output} vs ${walker.output}'
	assert !seq.output.contains('future on a thread'), seq.output
}

// a list future past the arena cap (box-p-ns28b: row(3e7) 'its native run
// bailed'; box-2 15:44 on fam-c8: 'a future on a thread did not answer', then
// row's native run bailed and the def fell back to the walker): a future's
// thread allocated its answer in an arena of its own under the arena's cap
// (256 MB), where the same body run in place, in the impure def's arena, has
// no cap (cx-private#2047, Q2 (a)). Two lists of 3e7 floats (240 MB each)
// built --native-only, threads on, answer what CX_NATIVE_ASYNC_THREAD=0 (in
// place, native) answers, both futures on threads and neither bailing. The
// in-place run stands for the walker here: the walker's run at this size takes
// minutes, and test_two_futures_answering_lists_run_concurrently_in_native_code
// holds the native answer to the walker's on the same program at 2e6/3e6.
const nea_big_list_program = "[?def row (\$n) [?for-array [in \$i [\$range 1 \$n]] [yield [/ 1.0e0 \$i]]]]
[?def both impure (\$a \$b) [?let [= \$x [?async [\$row \$a]]] [= \$y [?async [\$row \$b]]] [+ [\$sum [?await \$x]] [\$sum [?await \$y]]]]]
[\$both 30000000 30000001]
"

fn test_list_futures_past_the_arena_cap_answer_on_their_threads() {
	if !nea_kit() {
		return
	}
	r, out, dir := nea_build('biglst', nea_big_list_program)
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, '--native-only build: ${r.output}'
	seq := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=1 CX_NATIVE_ASYNC_THREAD=0 ${os.quoted_path(out)}')
	assert seq.exit_code == 0, seq.output
	run := os.execute('env HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1 CX_NATIVE_STRICT=1 ${os.quoted_path(out)}')
	assert run.exit_code == 0, 'strict run: ${run.output}'
	assert !run.output.contains('did not answer'), run.output
	assert !run.output.contains('bail'), run.output
	assert run.output.contains('cx-native: future on a thread, 2 in flight'), run.output
	assert nea_answer(run.output) == nea_answer(seq.output), '${run.output} vs ${seq.output}'
}
