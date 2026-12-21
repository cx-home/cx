module main

import os
import testenv

// native_opaque_count_ebv_test.v — the native backend counts an opaque value
// and reads its truth (cx-private#1982, DIVERGE-1): `[$count X]` over a set, a
// map, an empty or full rest answered opaque, so `+` refused (`at op +`), and
// `[not X]` / `[and …]` / `[or …]` took bools only (`at logic not`). A count is
// the evaluator's builtin read as an int; the truth of an opaque value is the
// evaluator's EBV (node_ebv, through `not`). walker == compiled == native.

const count_ebv_program = '[?lib \x27cx-stdlib/set\x27 as=set]
[?def rs (\$n *\$xs) [+ \$n [\$count \$xs] [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def cs (\$s \$n) [+ [\$count \$s] \$n [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]]]
[?def nt (\$x \$n) [?if [not \$x] [then [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]] [else 0]]]
[?def ao (\$x \$y \$n) [?if [or [and \$x \$y] [not \$y]] [then [\$count [?for [in \$k [\$range 1 \$n]] [yield \$k]]]] [else -1]]]
[?for [in \$i [\$range 1 6]] [yield ([\$rs \$i], [\$rs \$i 1 2], [\$cs [\$set:of (1, 2)] \$i], [\$cs {a: 1} \$i], [\$nt null \$i], [\$nt :k \$i], [\$ao :k null \$i], [\$ao [x] {} \$i])]]'

fn count_ebv_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(count_ebv_program)}')
}

fn test_the_native_backend_counts_and_reads_truth_of_opaque_values() {
	walker := count_ebv_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := count_ebv_run('CX_NATIVE=0')
	assert compiled.output == walker.output, 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_cntebv_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := count_ebv_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('at op +') || it.contains('at logic')))
	assert refused.len == 0, 'the native backend refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
