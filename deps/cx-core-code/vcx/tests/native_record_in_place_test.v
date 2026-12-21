module main

import os
import testenv

// native_record_in_place_test.v — an owned native [?reduce] whose items are
// records of scalars writes a put's record literal into the record it
// replaces (cx-private#1934, records in place): the fold copies its init's
// records once, then each [$array:put] over the accumulator whose value is a
// record literal stores the literal's members into the record at the index,
// where it allocated a new record at every put (n-body's pull: two bodies a
// pair, ten pairs a step). A name bound to an [$array:get] of the
// accumulator is read by member only; a put whose record is one such name
// still reads after it, at a member the literal does not copy from that
// name, builds a new record as before (a pair (i, i): the second body is the
// first). A step that uses such a record whole, or puts a record that is not
// a literal, stays on the owned fold without records in place. walker ==
// native in every case, and the init's records are as they were.

// in place: pull's two gets read by member, the nested put of two literals
const nrip_pull = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]] [= \$d [- \$a.x \$b.x]]
  [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [- \$a.v [* \$d \$b.m]], m: \$a.m}] \$p.j {x: \$b.x, v: [+ \$b.v [* \$d \$a.m]], m: \$b.m}]]]
[?def step (\$bs \$pairs) [?for-array [in \$b [?reduce \$pairs [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]]] [yield {x: [+ \$b.x [* 0.01e0 \$b.v]], v: \$b.v, m: \$b.m}]]]
[?def run (\$n) [?let [= \$bs [{x: 0.0e0, v: 0.0e0, m: 1.0e0}, {x: 1.0e0, v: 0.5e0, m: 0.5e0}, {x: 2.0e0, v: -0.25e0, m: 0.25e0}]]
                     [= \$pairs [?for-array [in (\$i, \$a) [?enumerate \$bs]] [in (\$j, \$b) [?enumerate \$bs]] [where [< \$i \$j]] [yield {i: \$i, j: \$j}]]]
  [?let [= \$end [?loop [= \$k 0] [= \$s \$bs] [?if [= \$k \$n] [then [break \$s]] [else [continue [+ \$k 1] [\$step \$s \$pairs]]]]]]
    (\$end, [\$step \$bs \$pairs], \$bs)]]]
[\$run 2000]'

// in place, with the pair (i, i): the first put's record is the second get\'s,
// read after it — that put builds its record, and the answer is the walker\'s
const nrip_self = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]]
  [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [+ \$a.v \$b.x]}] \$p.j {x: [+ \$b.x 1.0e0], v: [+ \$b.v \$a.v]}]]]
[?def fold (\$bs \$pairs) ([?reduce \$pairs [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]], \$bs)]
[?for [in \$k (1, 2, 3, 4, 5, 6)] [yield [\$fold [{x: 1.0e0, v: 0.0e0}, {x: 2.0e0, v: 0.5e0}] [{i: 1, j: 1}, {i: 1, j: 2}, {i: 2, j: 2}]]]]'

// owned, not in place: the put stores a record the step holds (\$b), not a literal
const nrip_whole = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p) [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]]
  [\$array:put [\$array:put \$bs \$p.i \$b] \$p.j {x: [+ \$a.x 1.0e0], v: \$a.v}]]]
[?def fold (\$bs \$pairs) ([?reduce \$pairs [using [?fn (\$s \$q) [\$pull \$s \$q]]] [init \$bs]], \$bs)]
[?for [in \$k (1, 2, 3, 4, 5, 6)] [yield [\$fold [{x: 1.0e0, v: 0.0e0}, {x: 2.0e0, v: 0.5e0}] [{i: 1, j: 2}, {i: 2, j: 1}]]]]'

fn nrip_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

// nrip_check runs PROGRAM on the walker and native; native answers the
// walker's text, ran, its fold is owned, and its records are written in
// place exactly when IN_PLACE
fn nrip_check(dir string, program string, in_place bool, expect string) {
	walker := nrip_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains(expect), walker.output
	native := nrip_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1', program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'nothing ran native: ${native.output}'
	assert !native.output.contains('cx-native: bail'), 'a native run bailed: ${native.output}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	assert lines.filter(it == 'cx-native: reduce owned').len > 0, 'the fold is not owned: ${native.output}'
	got := lines.filter(it == 'cx-native: reduce records in place').len > 0
	assert got == in_place, 'records in place ${got}, expected ${in_place}: ${native.output}'
}

fn test_an_owned_fold_writes_its_record_literals_in_place() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nrip_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	// the init's records are as they were after 2000 steps of in-place writes
	nrip_check(dir, nrip_pull, true, '{x: 2.0e0, v: -2.5e-1, m: 2.5e-1}])')
	// the pair (1, 1) reads the first put's record after it: the walker's answer
	nrip_check(dir, nrip_self, true, '[{x: 1.0e0, v: 0.0e0}, {x: 2.0e0, v: 5.0e-1}])')
	// a put of a held record: owned, not in place
	nrip_check(dir, nrip_whole, false, '[{x: 1.0e0, v: 0.0e0}, {x: 2.0e0, v: 5.0e-1}])')
}
