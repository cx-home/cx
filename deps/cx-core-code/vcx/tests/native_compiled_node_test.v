module main

import os
import testenv

// native_compiled_node_test.v — a native function whose body holds a value
// form the native subset has no arm for — a [?fn] value, a local closure's
// call, a serial or [par] [?map], a [?zip] / [?drop] / [?take], a
// [?to-array] — runs it through the compiled tree's own evaluation of the
// node (cx-private#2000, DIVERGE-1: the whole function was refused at iter_ /
// to_seq).
// walker == compiled == native.

const native_compiled_node_program = '[?lib \x27cx-stdlib/array\x27 as=array]
[?def ap (\$f \$x) [\$f \$x]]
[?def g (\$xs) [?let [= \$p [?fn (\$k) [?reduce \$xs [using [?fn (\$s \$b) [+ \$s [* \$b \$k]]]] [init 0]]]] ([\$p 2], [\$p 3])]]
[?def m (\$n) [?let [= \$s [* \$n 10]] [?map [\$range 1 \$n] [using [?fn (\$b) [+ \$s \$b]]]]]]
[?def mp (\$n) [?map [\$range 1 \$n] [using [?fn (\$b) [* \$b \$n]]] [par]]]
[?def z (\$xs) [\$count [?zip \$xs [?drop 1 \$xs]]]]
[?def tk (\$xs \$n) [?to-array [?take \$n \$xs]]]
[?for [in \$n [\$range 0 4]] [yield ([\$g [?for-array [in \$i [\$range 1 \$n]] [yield \$i]]], [\$ap [?fn (\$z) [* \$z \$n]] 4], [\$m \$n], [\$mp \$n], [\$z [?for-array [in \$i [\$range 1 \$n]] [yield \$i]]], [\$tk [?for-array [in \$i [\$range 1 5]] [yield \$i]] \$n])]]'

fn ncnh_run(env string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(native_compiled_node_program)}')
}

fn test_the_native_backend_runs_a_compiled_value_form_through_the_compiled_tree() {
	walker := ncnh_run('CX_COMPILED_DEFS=0 CX_NATIVE=0')
	assert walker.exit_code == 0, walker.output
	compiled := ncnh_run('CX_NATIVE=0 CX_NATIVE_TRACE=1')
	assert compiled.exit_code == 0, compiled.output
	clines := compiled.output.split_into_lines()
	crefused := clines.filter(it.contains('cx-compiled: refused') && it.contains('at cx.ProgramDirective'))
	assert crefused.len == 0, 'the compiled backend refused: ${crefused}'
	assert clines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'compiled ${compiled.output} vs walker ${walker.output}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_ncnh_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := ncnh_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1')
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	refused := lines.filter(it.contains('cx-native: refused') && (it.contains(' at iter_') || it.contains(' at to_seq') || it.contains(' at scan_seq')))
	assert refused.len == 0, 'refused: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}

// cx-private#2046 (the --native-only list): a strict run's fell-back line for
// a 'cn' host site names the node the native subset has no arm for — its kind
// and name (the directive of an iter_, the builtin of a call_b) — so the list
// of the ten programs' refusing sites reads the form each stops at, not a bare
// site number.
fn test_a_strict_fell_back_line_names_the_compiled_node_it_ran() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_ncnh_strict_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	r := ncnh_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_STRICT=list')
	lines := r.output.split_into_lines().filter(it.contains('no arm for ran on the compiled tree'))
	assert lines.len > 0, 'no cn host site fell back: ${r.output}'
	for l in lines {
		i := l.index('(host site ') or { -1 }
		assert i >= 0, l
		rest := l[i + 11..]
		c := rest.index(': ') or { -1 }
		assert c > 0 && rest[c + 2..].trim_right(')').trim_space() != '', 'the line names no node: ${l}'
	}
	assert lines.any(it.contains(': iter_ ')), 'no iter_ node named: ${lines}'
}
