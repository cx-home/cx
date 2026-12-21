module main

import os
import testenv

// native_for_source_answer_test.v — a comprehension that writes every item's
// record in place answers the array it walks
// (https://github.com/cx-home/cx-private/issues/2052, n-body's time row). The
// in-place yield (a comprehension over the answer of a fold that wrote its
// records in place, its yield a record literal of the item's shape) wrote
// each item's record where it was and then pushed that same record into an
// array of its own: n-body's advance sized and filled a 5-item array a step
// beside the one its fold had just written, holding the same five records in
// the same order. A C harness around the generated unit
// (STREAMS/state/measure/bin/native-fable-x/nb, box-2 arm64, 50,000,000 steps
// x5): 3.24 s with that array, 3.02 s without (Go 3.05-3.14). Here n-body's
// advance carries the mark and answers the same bytes with the switch off
// (CX_NATIVE_RIP_SAME=0); a fold whose pairs put one index twice, and a loop
// that keeps the step before beside the step (so the step's array must not
// be the one the loop still holds), answer the walker's answer.

const fsa_fixtures = os.join_path(@VMODROOT, 'tests', 'testdata', 'native_unboxed')

const fsa_alias_program = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p)
  [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]]
        [= \$d [- \$a.x \$b.x]]
    [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [- \$a.v [* \$d \$b.m]], m: \$a.m}]
                \$p.j {x: \$b.x, v: [+ \$b.v [* \$d \$a.m]], m: \$b.m}]]]
[?def step (\$bs \$ps)
  [?for-array [in \$b [?reduce \$ps [using [?fn (\$acc \$p) [\$pull \$acc \$p]]] [init \$bs]]]
    [yield {x: [+ \$b.x [* 0.5e0 \$b.v]], v: \$b.v, m: \$b.m}]]]
[?def run (\$n)
  [?let [= \$ps [{i: 1, j: 2}, {i: 2, j: 2}, {i: 1, j: 3}, {i: 3, j: 3}, {i: 2, j: 3}]]
    [?loop [= \$k 0] [= \$bs [{x: 1.0e0, v: 0.0e0, m: 2.0e0}, {x: 4.0e0, v: 1.0e0, m: 3.0e0}, {x: 9.0e0, v: -1.0e0, m: 5.0e0}]]
      [?if [= \$k \$n] [then [break [?for [in \$b \$bs] [yield [+ \$b.x \$b.v]]]]] [else [continue [+ \$k 1] [\$step \$bs \$ps]]]]]]]
[\$run 5]
'

const fsa_hist_program = '[?lib \'cx-stdlib/array\' as=array]
[?def pull (\$bs \$p)
  [?let [= \$a [\$array:get \$bs \$p.i]] [= \$b [\$array:get \$bs \$p.j]]
        [= \$d [- \$a.x \$b.x]]
    [\$array:put [\$array:put \$bs \$p.i {x: \$a.x, v: [- \$a.v [* \$d \$b.m]], m: \$a.m}]
                \$p.j {x: \$b.x, v: [+ \$b.v [* \$d \$a.m]], m: \$b.m}]]]
[?def step (\$bs \$ps)
  [?for-array [in \$b [?reduce \$ps [using [?fn (\$acc \$p) [\$pull \$acc \$p]]] [init \$bs]]]
    [yield {x: [+ \$b.x [* 0.5e0 \$b.v]], v: \$b.v, m: \$b.m}]]]
[?def run (\$n)
  [?let [= \$ps [{i: 1, j: 2}, {i: 2, j: 2}, {i: 1, j: 3}, {i: 3, j: 3}, {i: 2, j: 3}]]
    [?loop [= \$k 0] [= \$bs [{x: 1.0e0, v: 0.0e0, m: 2.0e0}, {x: 4.0e0, v: 1.0e0, m: 3.0e0}, {x: 9.0e0, v: -1.0e0, m: 5.0e0}]] [= \$prev []]
      [?if [= \$k \$n]
        [then [break ([?for [in \$b \$bs] [yield [+ \$b.x \$b.v]]], [?for [in \$b \$prev] [yield [+ \$b.x \$b.v]]])]]
        [else [continue [+ \$k 1] [\$step \$bs \$ps] \$bs]]]]]]
[\$run 5]
'

fn fsa_unit_of(emit string, name string) string {
	units := os.read_file(os.join_path(emit, 'units.txt')) or { return '' }
	for line in units.split_into_lines() {
		parts := line.split('\t')
		if parts.len == 2 && parts[1] == name {
			return os.read_file(os.join_path(emit, '${parts[0]}.c')) or { '' }
		}
	}
	return ''
}

fn fsa_all_units(emit string) string {
	mut all := ''
	for f in os.ls(emit) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(emit, f)) or { '' }
		}
	}
	return all
}

const fsa_mark = '/* cxn for answers its source */'

fn test_n_body_advance_answers_the_array_its_fold_wrote() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	cx := testenv.cx_bin()
	mut outs := []string{}
	for arm in ['1', '0'] {
		dir := os.join_path(os.temp_dir(), 'cx-fsa-nb${arm}-${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		for f in ['n-body.cx', 'run.cx'] {
			os.cp(os.join_path(fsa_fixtures, f), os.join_path(dir, f)) or { panic(err) }
		}
		emit := os.join_path(dir, 'emit')
		r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_RIP_SAME=${arm} CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all run.cx 1000')
		assert r.exit_code == 0, 'the training run (switch ${arm}): ${r.exit_code} ${r.output}'
		assert r.output.contains('-0.169075164') && r.output.contains('-0.169087605'), 'the energies (switch ${arm}): ${r.output}'
		outs << r.output
		advance := fsa_unit_of(emit, 'advance/1')
		assert advance != '', 'advance/1 has no generated unit (switch ${arm})'
		marks := advance.count(fsa_mark)
		if arm == '1' {
			assert marks == 1, 'advance: ${marks} comprehensions answer their source (want 1)'
		} else {
			assert marks == 0, 'advance with the switch off: ${marks} comprehensions still marked'
		}
	}
	assert outs[0] == outs[1], 'the answers differ with the switch: ${outs}'
}

fn fsa_walker_and_native(name string, src string, want string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-fsa-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${name}.cx')
	os.write_file(prog, src) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, '${name}: ${walker.output}'
	assert walker.output.trim_space() == want, '${name}: ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	for arm in ['1', '0'] {
		home := os.join_path(dir, 'h${arm}')
		os.mkdir_all(home) or { panic(err) }
		emit := os.join_path(dir, 'emit${arm}')
		r := os.execute('env HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_RIP_SAME=${arm} CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert r.exit_code == 0, '${name}: ${r.output}'
		lines := r.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, '${name}: the run never answered natively (switch ${arm}): ${r.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == want, '${name}: native (switch ${arm}) ${r.output} vs walker ${want}'
		marks := fsa_all_units(emit).count(fsa_mark)
		if arm == '1' {
			assert marks >= 1, '${name}: no comprehension answers its source: ${r.output}'
		} else {
			assert marks == 0, '${name}: the switch off still marks ${marks}'
		}
	}
}

fn test_a_fold_that_puts_one_index_twice_answers_the_walker() {
	fsa_walker_and_native('alias', fsa_alias_program, '(3.696e3, 1.5525e3, -2.3995e3)')
}

fn test_a_loop_that_keeps_the_step_before_answers_the_walker() {
	fsa_walker_and_native('hist', fsa_hist_program, '(3.696e3, 1.5525e3, -2.3995e3, -1.404e3, -5.855e2, 9.235e2)')
}
