module main

import os
import testenv

// native_noshape_seed_test.v — a def that turned native with no learned
// answer shape turns native at its first call in the next process
// (cx-examples#249: mandelbrot's row answers bytes, which no native shape
// describes; nothing went to the native cache for it, so every warm process
// ran its first 64 calls — and the [par] workers racing them — on the
// compiled tree. Four workers allocating there at once paced the collector
// for several threads at the run's start, and the spans that took stayed for
// the run: warm own peak 16.6-16.9 MB against the built program's 10.8).
// The cache keeps a no-shape mark for such a def; a later process reads it
// at the def's first call, finds the library cached and runs it natively,
// and a [par] worker that meets the function being built waits for it.
// Every answer is the walker's.

const noshape_program = "[?lib 'cx-stdlib/bytes' as=bytes]
[?def band (\$size \$y) [?let [= \$packed [?for [in \$j [\$range 0 [- \$size 1]]] [yield [?if [< \$j \$y] [then 1] [else 0]]]]] [\$bytes:pack [?str \"{[\$count \$packed]}B\"] \$packed]]]
[\$bytes:concat ([?splice [?map [\$range 0 199] [using [\$band 40 _]] [par 4]]])]"

const noshape_calls = 200

// noshape_band_mark: the trace line of band's no-shape mark read from the cache
const noshape_band_mark = 'cx-native: learned shape from the cache /2 -'

fn noshape_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(noshape_program)}')
}

fn noshape_answer(r os.Result) string {
	return r.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n')
}

fn noshape_count(r os.Result, prefix string) int {
	return r.output.split_into_lines().filter(it.starts_with(prefix)).len
}

// noshape_note_count: the trace lines that are LINE exactly — band's own note
// (a program def's line names no def; a module def's adds its name: since
// cx-private#2047 bytes:pack's compiled run completes, its `bytes-pack` by-name
// call answered by the stdlib chain, and it is noted '… no shape (pack)')
fn noshape_note_count(r os.Result, line string) int {
	return r.output.split_into_lines().filter(it == line).len
}

fn test_a_def_with_no_answer_shape_turns_native_at_its_first_call_from_the_cache() {
	walker := noshape_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_noshape_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1'
	first := noshape_run(env)
	assert first.exit_code == 0, first.output
	assert noshape_answer(first) == noshape_answer(walker), 'first ${first.output}'
	// the first process learns on the compiled tree: band's answer has no shape
	assert noshape_note_count(first, 'cx-native: note nparam 2: no shape') == 1, first.output
	for n in 0 .. 2 {
		next := noshape_run(env)
		assert next.exit_code == 0, next.output
		assert noshape_answer(next) == noshape_answer(walker), 'process ${n + 2}: ${next.output}'
		// a def of the program text has no source name: the line reads `/2 -` (the no-shape mark);
		// bytes:pack's own mark reads `pack/2 -` and is not band's (cx-core-code#284)
		assert noshape_note_count(next, noshape_band_mark) == 1, 'process ${n + 2} reads band from the cache: ${next.output}'
		assert noshape_note_count(next, 'cx-native: note nparam 2: no shape') == 0, 'process ${n + 2} runs no call of band on the compiled tree: ${next.output}'
		// every call of band answered natively: its bytes:pack ran natively once per call
		packs := noshape_count(next, 'cx-native: bytes-pack natively')
		assert packs == noshape_calls, 'process ${n + 2}: ${packs} of ${noshape_calls} calls of band native'
	}
}

// cx-core-code#284: band's mark is in the cache once its function has run. The
// program's last calls wait for band's build ([par] workers) and the program
// ends right after them; the builder published the function, then wrote the
// mark, and a slow write died with the process — box-p, beside a 10 M store
// row's disk load: 7 of 20 alone, process 2 read bytes:pack's mark only and ran
// band's first calls on the compiled tree. CX_NATIVE_SEED_PAUSE_MS makes the
// write that slow on any box.
fn test_the_no_shape_mark_is_on_disk_before_the_function_runs() {
	walker := noshape_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_noshape_slow_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE_TRACE=1'
	first := noshape_run('${env} CX_NATIVE_SEED_PAUSE_MS=1500')
	assert first.exit_code == 0, first.output
	assert noshape_answer(first) == noshape_answer(walker), 'first ${first.output}'
	assert noshape_note_count(first, 'cx-native: note nparam 2: no shape') == 1, first.output
	next := noshape_run(env)
	assert next.exit_code == 0, next.output
	assert noshape_answer(next) == noshape_answer(walker), 'process 2: ${next.output}'
	assert noshape_note_count(next, noshape_band_mark) == 1, 'process 2 reads band from the cache: ${next.output}'
	assert noshape_note_count(next, 'cx-native: note nparam 2: no shape') == 0, 'process 2 runs no call of band on the compiled tree: ${next.output}'
	packs := noshape_count(next, 'cx-native: bytes-pack natively')
	assert packs == noshape_calls, 'process 2: ${packs} of ${noshape_calls} calls of band native'
}
