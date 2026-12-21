module main

import os
import testenv

// native_for_chunks_str_length_test.v — the native backend takes a generator
// over [?chunks N S] / [?drop N S] on a collection and `str:length`
// (cx-private#1959 under #1934): fasta's `wrapped` walks `[?chunks 60 $letters]`
// over S[s] and k-nucleotide's lines read `[$str:length $s]`; both defs were
// refused whole (`cx-native: refused (S[s]) at for_`, `refused (A[s], s) at
// call_d str:length`). The answers equal CX_NATIVE=0's: the slices are the
// walker's `(…)` sequences with the trailing partial one, [?drop N] past the
// end is empty, a character count is one per UTF-8 character; a negative N or
// a zero chunk leaves the call to the walker, whose refusal it stays.

const chunks_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def wrapped (\$letters) [\$str:join [?for [in \$line [?chunks 4 \$letters]] [yield [\$concat [\$str:join \$line \x27\x27] "|"]]] \x27\x27]]
[?def tail (\$xs \$n) [\$str:join [?for [in \$x [?drop \$n \$xs]] [yield \$x]] \x27,\x27]]
[?def count (\$s) [\$str:length \$s]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [\$concat [\$wrapped (\x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27, \x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27, \x27a\x27)] [\$tail (\x27x\x27, \x27y\x27, \x27z\x27) 1] [?if [> [\$count \x27héllo\x27] 4] [then \x27y\x27] [else \x27n\x27]] [?if [= [% \$i 50] 0] [then \$acc] [else \x27\x27]]]]] [init \x27\x27]]]
{go: [\$go 200], w: [\$wrapped (\x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27, \x27a\x27, \x27c\x27, \x27g\x27, \x27t\x27, \x27a\x27)], w0: [\$wrapped ()], t: [\$tail (\x27x\x27, \x27y\x27, \x27z\x27) 1], tall: [\$tail (\x27x\x27, \x27y\x27, \x27z\x27) 5], len: [\$count \x27héllo wörld\x27], len0: [\$count \x27\x27], lenj: [\$count \x27日本語\x27]}'

// the walker's refusals stay the walker's: a zero chunk, a negative drop
const chunks_refused_program = '[?lib \x27cx-stdlib/strings\x27 as=str]
[?def wrapped (\$letters \$n) [\$str:join [?for [in \$line [?chunks \$n \$letters]] [yield [\$str:join \$line \x27\x27]]] \x27|\x27]]
[?def tail (\$xs \$n) [\$str:join [?for [in \$x [?drop \$n \$xs]] [yield \$x]] \x27,\x27]]
[?def go (\$k) [?reduce [\$range 1 \$k] [using [?fn (\$acc \$i) [\$concat [\$wrapped (\x27a\x27, \x27c\x27, \x27g\x27) 2] [\$tail (\x27x\x27, \x27y\x27) 1] [?if [= [% \$i 50] 0] [then \$acc] [else \x27\x27]]]]] [init \x27\x27]]]
{go: [\$go 200], zero: [?fallback [\$wrapped (\x27a\x27, \x27c\x27) 0] [recover-with \x27refused-zero\x27]], neg: [?fallback [\$tail (\x27x\x27, \x27y\x27) -1] [recover-with \x27refused-neg\x27]]}'

fn run_pair(prog string) (string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nchunks_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	on :=
		os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
	assert on.exit_code == 0, on.output
	return off.output, on.output
}

fn test_the_native_backend_takes_chunks_drop_and_str_length() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := run_pair(chunks_program)
	lines := on.split_into_lines()
	refused := lines.filter(it.starts_with('cx-native: refused') && (it.contains('at for_')
		|| it.contains('call_d str:length')))
	assert refused.len == 0, 'the native backend refused [?chunks]/[?drop] under [?for] or str:length: ${refused}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains("w: 'acgt|acgt|a|'"), on
	assert on.contains("w0: ''"), on
	assert on.contains("t: 'y,z'"), on
	assert on.contains("tall: ''"), on
	assert on.contains('len: 11'), on
	assert on.contains('len0: 0'), on
	assert on.contains('lenj: 3'), on
}

fn test_the_walker_keeps_the_count_refusals() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	off, on := run_pair(chunks_refused_program)
	lines := on.split_into_lines()
	assert lines.filter(!it.starts_with('cx-')).join('\n') == off.trim_space(), on
	assert on.contains('zero: refused-zero'), on
	assert on.contains('neg: refused-neg'), on
}
