module main

import os
import testenv

// native_yield_in_place_test.v — a native [?for] / [?for-array] whose one
// generator walks the answer of a fold that wrote its records in place
// (native_record_in_place_test.v) and whose yield is a record literal of
// the item's shape, reading the item by member only, writes the yield into
// the item's record (cx-private#1934): that answer's records are the fold's
// own and nothing else holds them, so n-body's advance no longer builds five
// new bodies a step. A yield that uses the item whole, or a source that is
// not such a fold, builds its records as before. walker == native, and the
// init's records are as they were.

// in place: advance's shape — the fold's answer, each body moved by its velocity
const nyip_step = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]] [= \$d [- \$a.x \$b.x]]
  [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [- \$a.v [* \$d \$b.m]], m: \$a.m}] \$p.j {x: \$b.x, v: [+ \$b.v [* \$d \$a.m]], m: \$b.m}]]]
[?def step (\$bs \$pairs) [?for-array [in \$b [?reduce \$pairs [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]]] [yield {x: [+ \$b.x [* 0.01e0 \$b.v]], v: \$b.v, m: \$b.m}]]]
[?def run (\$n) [?let [= \$bs [{x: 0.0e0, v: 0.0e0, m: 1.0e0}, {x: 1.0e0, v: 0.5e0, m: 0.5e0}, {x: 2.0e0, v: -0.25e0, m: 0.25e0}]]
                     [= \$pairs [?for-array [in (\$i, \$a) [?enumerate \$bs]] [in (\$j, \$b) [?enumerate \$bs]] [where [< \$i \$j]] [yield {i: \$i, j: \$j}]]]
  [?let [= \$end [?loop [= \$k 0] [= \$s \$bs] [?if [= \$k \$n] [then [break \$s]] [else [continue [+ \$k 1] [\$step \$s \$pairs]]]]]]
    (\$end, [\$step \$bs \$pairs], \$bs)]]]
[\$run 2000]'

// not in place: the yield hands the item whole to a def
const nyip_whole = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [\$array:put \$bs \$p.i {x: [+ \$a.x 1.0e0], m: \$a.m}]]]
[?def half (\$r) [* \$r.x 0.5e0]]
[?def step (\$bs \$ps) [?for-array [in \$b [?reduce \$ps [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]]] [yield {x: [\$half \$b], m: \$b.m}]]]
[?for [in \$k (1, 2, 3, 4, 5, 6)] [yield (\$k, [\$step [{x: 1.0e0, m: 1.0e0}, {x: 2.0e0, m: 2.0e0}] [{i: 1}, {i: 2}, {i: 1}]])]]'

fn nyip_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn nyip_check(dir string, program string, in_place bool, expect string) {
	walker := nyip_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains(expect), walker.output
	native := nyip_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
	assert !native.output.contains('cx-native: bail'), 'a native run bailed: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert lines.filter(it == 'cx-native: reduce records in place').len > 0, 'the fold is not in place: ${native.output}'
	got := lines.filter(it == 'cx-native: for yields in place').len > 0
	assert got == in_place, 'yields in place ${got}, expected ${in_place}: ${native.output}'
}

fn test_a_comprehension_over_an_in_place_fold_writes_its_yields_into_the_items() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nyip_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nyip_check(dir, nyip_step, true, '{x: 2.0e0, v: -2.5e-1, m: 2.5e-1}])')
	nyip_check(dir, nyip_whole, false, '(6, [{x: 1.5e0, m: 1.0e0}, {x: 1.5e0, m: 2.0e0}])')
}
