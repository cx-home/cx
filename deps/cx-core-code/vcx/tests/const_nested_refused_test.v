module main

import os
import testenv

// const_nested_refused_test.v — cx-core-code#235: a [?const] is legal at module
// top level only (spec/03-approved/core/code.md §12.3) and single-assignment
// (§12.3.3). One inside a function body refuses with the nested-[?def] code
// cx-err:CXER0204 E_DEF_NOT_TOP_LEVEL (§12.2.1) before its value expression
// runs, so no evaluation of a body rebinds the program's const. A top-level
// [?const] still binds. Walker, compiled and native runs answer the same.

// the issue's program: before the fix it printed 6 (k rebound to 1, 2, 3)
const in_fn = '[?def f (\$x) [+ \$x \$k]]
[?reduce [\$range 1 3] [using [?fn (\$a \$i) [?let [= \$z [?const k \$i]] [\$f \$a]]]] [init 0]]'

// under a [?let] in a [?def] body; [+ 'x' $i] would fail with CXER0100
const in_def = '[?def outer (\$i) [?let [= \$z 1] [?const k [+ \'x\' \$i]]]]
[\$outer 1]'

// a [?const] in a [?def] body that a loop calls many times (the compiled
// and native paths see a hot def)
const in_hot_def = '[?def g (\$i) [?const k \$i]]
[?reduce [\$range 1 2000] [using [?fn (\$a \$i) [+ \$a [\$g \$i]]]] [init 0]]'

const top_level = '[?const k 5]
[?def f (\$x) [+ \$x \$k]]
[\$f 1]'

const modes = ['CX_COMPILED_DEFS=0 CX_NATIVE=0', 'CX_NATIVE=0', 'CX_NATIVE=sync']

fn run(env string, prog string) os.Result {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_cnr_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	return os.execute('HOME=${os.quoted_path(dir)} ${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn assert_refused(prog string) {
	for m in modes {
		r := run(m, prog)
		assert r.exit_code != 0, '${m}: ${r.output}'
		assert r.output.contains('cx-err:CXER0204'), '${m}: ${r.output}'
		assert !r.output.contains('CXER0100'), '${m}: the value expression ran: ${r.output}'
	}
}

fn test_a_const_inside_a_fn_body_refuses_cxer0204() {
	assert_refused(in_fn)
}

fn test_a_const_under_a_let_in_a_def_body_refuses_before_its_value_runs() {
	assert_refused(in_def)
}

fn test_a_const_in_a_hot_def_body_refuses_on_every_path() {
	assert_refused(in_hot_def)
}

fn test_a_top_level_const_still_binds() {
	for m in modes {
		r := run(m, top_level)
		assert r.exit_code == 0, '${m}: ${r.output}'
		assert r.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == '6', '${m}: ${r.output}'
	}
}

fn testsuite_end() {
	os.rmdir_all(os.join_path(os.temp_dir(), 'cx_cnr_${os.getpid()}')) or {}
}
