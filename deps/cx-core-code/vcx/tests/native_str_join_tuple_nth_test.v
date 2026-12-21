module main

import os
import testenv

// native_str_join_tuple_nth_test.v — the native backend takes `str:join` over a
// sequence of strings (the strings module's verb forwards to str-join) and
// [$nth T I] on a tuple at a literal position (cx-private#1934 s2b): fasta's
// `[$str:join $line '']` over the letters of a line and its fold
// `[?fn ($sum $row) [+ $sum [$nth $row 2]]]` over the (letter, probability)
// rows were refused (`cx-native: refused (S[s]) at call_d str:join`,
// `cx-native: refused (f, T(s;f;)) at call_b nth`), so four of the six
// evaluator-only Benchmarks Game programs linked no native function. The
// answers equal CX_NATIVE=0's; a position outside the tuple leaves the def.

const join_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def line (\$letters) [\$concat [\$str:join \$letters \x27\x27] "\\n"]]
[?def csv (\$cells) [\$str:join \$cells \x27,\x27]]
[?def cum (\$table) [?reduce \$table [using [?fn (\$sum \$row) [+ \$sum [\$nth \$row 2]]]] [init 0.0e0]]]
[?def name (\$row) [\$nth \$row 1]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [\$concat [\$line (\x27g\x27, \x27a\x27, \x27t\x27, \x27c\x27)] [\$csv (\x27x\x27, \x27yy\x27, \x27\x27, \x27z\x27)] [\$name (\x27q\x27, 0.5e0)] [?if [= [% \$i 50] 0] [then \$acc] [else \x27\x27]]]]] [init \x27\x27]]]
{go: [\$go 200], line: [\$line (\x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27)], csv: [\$csv (\x27x\x27, \x27yy\x27, \x27\x27, \x27z\x27)], one: [\$csv (\x27solo\x27)], none: [\$csv ()], cum: [\$cum ((\x27a\x27, 0.27e0), (\x27c\x27, 0.12e0), (\x27g\x27, 0.12e0), (\x27t\x27, 0.27e0))], name: [\$name (\x27q\x27, 0.5e0)]}'

fn test_the_native_backend_takes_str_join_and_tuple_nth() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_sjoin_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(join_program)}')
	assert off.exit_code == 0, off.output
	on := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(join_program)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('call_b nth')
		|| it.contains('call_d str:join')))
	assert refused.len == 0, 'the native backend refused str:join / nth on a tuple: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
	assert on.output.contains("csv: 'x,yy,,z'"), on.output
	assert on.output.contains("none: ''"), on.output
	assert on.output.contains('cum: 7.8e-1'), on.output
}
