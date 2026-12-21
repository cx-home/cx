module main

import os
import testenv

// native_nth_test.v — the native tier takes [$nth C I] and [$last C] over a
// collection of any element shape (cx-private#1836 fasta lever): fasta's draw
// read its letter from a sequence of strings and was refused whole
// (`cx-native: refused (S[f], S[s], f) at call_b nth`), so the per-letter loop
// stayed on the compiled tree. A position outside 1..n leaves for the compiled
// tree (BAIL), whose answer is the walker's; the answers equal CX_NATIVE=0's.

const nth_program = '[?def pick (\$cum \$letters \$r)
  [?loop [= \$j 1]
    [?if [or [= \$j [\$count \$cum]] [> [\$nth \$cum \$j] \$r]] [then [break [\$nth \$letters \$j]]] [else [continue [+ \$j 1]]]]]]
[?def final (\$xs) [\$last \$xs]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [\$concat [\$pick (0.25e0, 0.5e0, 0.75e0, 1.0e0) (\x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27) [/ [cast [% [* \$i 7919] 1000] :float] 1000.0e0]] [\$final (\x27x\x27, \x27y\x27)] [?if [= [% \$i 100] 0] [then \$acc] [else \x27\x27]]]]] [init \x27\x27]]]
{go: [\$go 400], picks: [?for [in \$r (0.1e0, 0.3e0, 0.6e0, 0.9e0)] [yield [\$pick (0.25e0, 0.5e0, 0.75e0, 1.0e0) (\x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27) \$r]]]}'

fn test_the_native_tier_takes_nth_over_strings() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native tier is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nth_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(nth_program)}')
	assert off.exit_code == 0, off.output
	on := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(nth_program)}')
	assert on.exit_code == 0, on.output
	lines := on.output.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('call_b nth')
		|| it.contains('call_b last')))
	assert refused.len == 0, 'the native tier refused nth / last: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.output.trim_space(), on.output
}
