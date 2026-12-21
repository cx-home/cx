module main

import os
import testenv

// native_rip_same_member_test.v — a record written in place is not written
// the members it already holds (https://github.com/cx-home/cx-private/issues/2052,
// n-body's time row). The owned fold's put (gen_rip_put) and the in-place
// yield (gen_rip_yield) wrote every member of the record literal, the ones
// copied from the same record's member of the same name too: n-body's pull
// writes `{x: $a.x, y: $a.y, z: $a.z, vx: …, vy: …, vz: …, mass: $a.mass}`
// over $a's own record and advance writes `vx: $b.vx … mass: $b.mass` over
// $b's — 100 stores a step that change nothing, each one a store the next
// read of the member waits on. A C harness around the generated unit
// (STREAMS/state/measure/bin/native-fable-x/nb, box-2 arm64, 50,000,000 steps
// x5): 3.53 s with them, 3.22 s without (Go 3.05-3.14). Here n-body's advance
// carries the marks of the two puts and the yield and answers the same
// bytes with the switch off (CX_NATIVE_RIP_SAME=0); and a fold whose pairs
// put the SAME index twice (the record at the index is then not the name's)
// answers the walker's answer.

const rsm_fixtures = os.join_path(@VMODROOT, 'tests', 'testdata', 'native_unboxed')

const rsm_alias_program = '[?lib \'cx-stdlib/array\' as=array]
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

fn rsm_unit_of(emit string, name string) string {
	units := os.read_file(os.join_path(emit, 'units.txt')) or { return '' }
	for line in units.split_into_lines() {
		parts := line.split('\t')
		if parts.len == 2 && parts[1] == name {
			return os.read_file(os.join_path(emit, '${parts[0]}.c')) or { '' }
		}
	}
	return ''
}

fn rsm_all_units(emit string) string {
	mut all := ''
	for f in os.ls(emit) or { []string{} } {
		if f.ends_with('.c') {
			all += os.read_file(os.join_path(emit, f)) or { '' }
		}
	}
	return all
}

fn test_n_body_writes_only_the_members_a_pull_and_a_step_change() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	cx := testenv.cx_bin()
	mut outs := []string{}
	for arm in ['1', '0'] {
		dir := os.join_path(os.temp_dir(), 'cx-rsm-nb${arm}-${os.getpid()}')
		os.mkdir_all(dir) or { panic(err) }
		defer {
			os.rmdir_all(dir) or {}
		}
		for f in ['n-body.cx', 'run.cx'] {
			os.cp(os.join_path(rsm_fixtures, f), os.join_path(dir, f)) or { panic(err) }
		}
		emit := os.join_path(dir, 'emit')
		r := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_RIP_SAME=${arm} CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all run.cx 1000')
		assert r.exit_code == 0, 'the training run (switch ${arm}): ${r.exit_code} ${r.output}'
		assert r.output.contains('-0.169075164') && r.output.contains('-0.169087605'), 'the energies (switch ${arm}): ${r.output}'
		outs << r.output
		advance := rsm_unit_of(emit, 'advance/1')
		assert advance != '', 'advance/1 has no generated unit (switch ${arm})'
		puts := advance.count('/* cxn rip-put same 4 */')
		yields := advance.count('/* cxn rip-yield kept 4 */')
		if arm == '1' {
			// x, y, z and mass of each body of a pair; vx, vy, vz and mass of a step's body
			assert puts == 2, 'advance: ${puts} puts leave the four copied members (want the pair\'s two)'
			assert yields == 1, 'advance: ${yields} in-place yields leave the four copied members (want 1)'
		} else {
			assert puts == 0 && yields == 0, 'advance with the switch off: ${puts} puts, ${yields} yields still marked'
		}
	}
	assert outs[0] == outs[1], 'the answers differ with the switch: ${outs}'
}

fn test_a_put_at_an_index_put_twice_answers_the_walker() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-rsm-alias-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'alias.cx')
	os.write_file(prog, rsm_alias_program) or { panic(err) }
	walker := os.execute('env CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
	assert walker.exit_code == 0, walker.output
	assert walker.output.trim_space() == '(3.696e3, 1.5525e3, -2.3995e3)', walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	for arm in ['1', '0'] {
		home := os.join_path(dir, 'h${arm}')
		os.mkdir_all(home) or { panic(err) }
		emit := os.join_path(dir, 'emit${arm}')
		r := os.execute('env HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_RIP_SAME=${arm} CX_NATIVE_EMIT=${os.quoted_path(emit)} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(prog)}')
		assert r.exit_code == 0, r.output
		lines := r.output.split_into_lines()
		assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'the run never answered natively (switch ${arm}): ${r.output}'
		assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native (switch ${arm}) ${r.output} vs walker ${walker.output}'
		marks := rsm_all_units(emit).count('/* cxn rip-put same 2 */')
		if arm == '1' {
			// x and m of each body of a pair
			assert marks >= 2, 'the puts are not marked (${marks}): ${r.output}'
		} else {
			assert marks == 0, 'the switch off still marks ${marks} puts'
		}
	}
}
