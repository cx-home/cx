module code

import os

// forward_io_verbs_test.v — cx-private#1923, csv-aggregate at k = 1. The
// take-while of each worker's range, [take-while [<= [$io:tell $h] $end]],
// asked $io:tell once a row: 2,000,000 calls of the io module's def
// `[?def tell … ($handle::element) [$io-tell $handle]]`, each building the
// def's frame, binding its parameter and walking the body to the native —
// 36 % of the run's samples sat under that predicate and 70 % of those in the
// def's call path, not in the native (box-2, Time Profiler, cx interpreted).
// The io module's handle verbs that only forward their parameters to their
// native are now answered by the native directly, as the set / strings / map /
// array forwarders are (forward_native_fast): the same native, the same
// capability gate and effect trace inside it, the same answer and refusal.
// The def's own path still answers --strict (its ::T / [returns T] checks),
// a labelled or miscounted call, an err or lazy-record argument, and any call
// inside a compiled run (an impure def's effect refuses there and the run
// bails to the walker, cx-core-code#176).

fn fio_path() string {
	p := os.join_path(os.temp_dir(), 'fwd-io-${os.getpid()}.txt')
	os.write_file(p, 'alpha\nbeta\ngamma\n') or { panic(err) }
	return p
}

fn fio_eval(prog string, off bool) string {
	g_fwd_native_off = off
	defer {
		g_fwd_native_off = false
	}
	return eval_code('', prog, 'cx') or { 'ERR ${err.msg()}' }
}

fn fio_programs(p string) []string {
	lib := "[?lib 'cx-stdlib/io' as=io]\n"
	return [
		lib +
			"[?let [= \$h [\$io:open '${p}' \"r\"]]\n      [= \$a [\$io:read-line \$h]] [= \$t1 [\$io:tell \$h]] [= \$e1 [\$io:is-eof \$h]]\n      [= \$s [\$io:seek \$h 2 :start]] [= \$b [\$io:read-line \$h]] [= \$t2 [\$io:tell \$h]]\n      [= \$c [\$io:read-line \$h]] [= \$d [\$io:read-line \$h]] [= \$e2 [\$io:is-eof \$h]] [= \$t3 [\$io:tell \$h]]\n  (\$a, \$t1, \$e1, \$s, \$b, \$t2, \$c, \$d, \$e2, \$t3)]",
		lib + "[?let [= \$h [\$io:open '${p}' \"r\"]] [= \$x [\$io:close \$h]]\n  [\$io:tell \$h]]",
		lib + "[\$io:tell 'not a handle']",
		lib + "[?let [= \$h [\$io:open '${p}' \"r\"]]\n  [\$io:tell \$h 1]]",
		lib + "[?let [= \$h [\$io:open '${p}' \"r\"]]\n  [\$io:tell handle=\$h]]",
		lib + "[?let [= \$h [\$io:open '${p}' \"r\"]]\n  [\$io:seek \$h 1 :sideways]]",
		lib + "[?let [= \$h [\$io:open '${p}' \"r\"]]\n  [\$io:tell [\$io:tell 'not a handle']]]",
		lib +
			"[?def where-at (\$h) [\$io:tell \$h]]\n[?let [= \$h [\$io:open '${p}' \"r\"]] [= \$a [\$io:read-line \$h]]\n  [\$where-at \$h]]",
		lib +
			"[?def where-at impure (\$h) [\$io:tell \$h]]\n[?let [= \$h [\$io:open '${p}' \"r\"]] [= \$a [\$io:read-line \$h]]\n  [?for [in \$i [\$range 1 3]] [yield [\$where-at \$h]]]]",
		lib +
			"[?let [= \$h [\$io:open '${p}' \"r\"]]\n  [?for [in \$l [\$io:line-iter \$h]] [take-while [<= [\$io:tell \$h] 11]] [yield \$l]]]",
	]
}

fn test_the_io_handle_verbs_answer_alike_through_the_native_and_through_the_def() {
	caps_set_all()
	effects_trace_disable()
	p := fio_path()
	defer {
		os.rm(p) or {}
	}
	for i, prog in fio_programs(p) {
		via_native := fio_eval(prog, false)
		via_def := fio_eval(prog, true)
		assert via_native == via_def, 'program ${i}: the native answers ${via_native}, the def ${via_def}'
	}
}

fn test_a_tell_per_row_is_answered_by_the_native() {
	caps_set_all()
	effects_trace_disable()
	p := fio_path()
	defer {
		os.rm(p) or {}
	}
	prog := "[?lib 'cx-stdlib/io' as=io]\n[?let [= \$h [\$io:open '${p}' \"r\"]]\n  [\$sum [?for [in \$i [\$range 1 1000]] [yield [\$io:tell \$h]]]]]"
	g_fwd_io_probe = true
	defer {
		g_fwd_io_probe = false
	}
	before := g_fwd_io_answers
	got := fio_eval(prog, false)
	answered := g_fwd_io_answers - before
	assert got.trim_space() == '0', got
	assert answered >= 1000, '${answered} of 1,000 \$io:tell calls were answered by the native directly'
	before_off := g_fwd_io_answers
	got_off := fio_eval(prog, true)
	assert got_off == got
	assert g_fwd_io_answers == before_off, 'with the forwarders off a call still took the native path'
}
