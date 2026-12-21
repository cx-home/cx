module main

import os
import testenv

// native_match_string_test.v — the native backend takes a [?match] over a
// native scrutinee (cx-private#1960, DIVERGE-1): k-nucleotide's
// `[?match $job [case _::int …] [else …]]` on a string job was refused as
// `cx-native: refused (s) at match_`, so its job stayed off the native backend.
// Each [case] is decided by the scrutinee's shape (`_::T`, `$x::T`, `_`, a
// binder, a literal of another kind) or compared at run time (a literal of the
// scrutinee's kind, a string by its bytes); a [?match] no arm takes and with no
// [else] leaves for the compiled tree, whose walker answers the refusal. The
// answers equal the walker's (CX_COMPILED_DEFS=0) and the compiled tree's
// (CX_NATIVE=0) on every program, and no trace line names match_.

const match_programs = [
	// a string scrutinee: literal arms by bytes (one empty), a typed binder, [else]
	'[?lib \x27cx-stdlib/strings\x27 as=str]
[?def score (\$xs)
  [?loop [= \$i 1] [= \$acc 0]
    [?if [> \$i [\$count \$xs]] [then [break \$acc]]
      [else [continue [+ \$i 1] [+ \$acc [?match [\$nth \$xs \$i]
                                          [case _::int 1000]
                                          [case \x27GGT\x27 300]
                                          [case \x27\x27 7]
                                          [case \x27GGTA\x27 400]
                                          [case \$s::string [* 10 [\$str:length \$s]]]
                                          [else 5]]]]]]]]
{a: [\$score (\x27GGT\x27, \x27\x27)], b: [\$score (\x27GGTA\x27, \x27GG\x27)], c: [\$score (\x27GGTATT\x27, \x27ggt\x27)], d: [\$score (\x27GGT\x27, \x27\x27, \x27GGTA\x27, \x27GG\x27, \x27GGTATT\x27, \x27ggt\x27, \x27GGT\x27)]}',
	// k-nucleotide's dispatch: int and string jobs through one fn, the int arm by its shape
	'[?lib \x27cx-stdlib/strings\x27 as=str]
[?def work (\$job)
  [?loop [= \$i 1] [= \$acc 0]
    [?if [> \$i 3] [then [break \$acc]]
      [else [continue [+ \$i 1] [+ \$acc [?match \$job [case _::int [* \$job \$i]] [else [\$str:length \$job]]]]]]]]]
[?to-sequence [?map (1, 2, \x27GGT\x27, \x27GGTA\x27, \x27GGTATT\x27, \x27GGTATTTTAATT\x27) [using [?fn (\$job) [\$work \$job]]]]]',
	// an int scrutinee: literal arms (one negative), a string arm that misses by kind, a binder
	'[?def ladder (\$n)
  [?loop [= \$i -2] [= \$acc 0]
    [?if [> \$i \$n] [then [break \$acc]]
      [else [continue [+ \$i 1] [+ \$acc [?match \$i [case 0 100] [case -1 200] [case \x27x\x27 9999] [case \$k [+ \$k 1]]]]]]]]]
{a: [\$ladder 1], b: [\$ladder 2], c: [\$ladder 3], d: [\$ladder 6]}',
	// a bool scrutinee, and a float one
	'[?def flags (\$n)
  [?loop [= \$i 1] [= \$acc 0]
    [?if [> \$i \$n] [then [break \$acc]]
      [else [continue [+ \$i 1] [+ \$acc [?match [= [% \$i 3] 0] [case true 10] [case false 1]]
                                      [?match [/ [cast \$i :float] 2.0e0] [case 1.0e0 50] [case _::float 0]]]]]]]]
{a: [\$flags 1], b: [\$flags 2], c: [\$flags 3], d: [\$flags 9]}',
	// no arm takes the value and no [else]: the walker\x27s refusal, on every backend
	'[?def strict (\$xs)
  [?loop [= \$i 1] [= \$acc 0]
    [?if [> \$i [\$count \$xs]] [then [break \$acc]]
      [else [continue [+ \$i 1] [+ \$acc [?match [\$nth \$xs \$i] [case \x27a\x27 1] [case \x27b\x27 2]]]]]]]]
{a: [\$strict (\x27a\x27, \x27b\x27)], b: [\$strict (\x27b\x27, \x27a\x27)], c: [\$strict (\x27a\x27, \x27a\x27, \x27b\x27)], d: [\$strict (\x27a\x27, \x27c\x27)]}',
]

fn test_the_native_backend_takes_match_over_a_native_scrutinee() {
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off, nothing to grade
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_match_s_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for i, prog in match_programs {
		walker := os.execute('CX_COMPILED_DEFS=0 CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		compiled := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		native := os.execute('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1 ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
		assert compiled.exit_code == walker.exit_code && compiled.output == walker.output, 'program ${i}: compiled ${compiled.output} vs walker ${walker.output}'
		lines := native.output.split_into_lines()
		refused := lines.filter(it.starts_with('cx-native: refused') && it.contains('match_'))
		assert refused.len == 0, 'program ${i}: the native backend refused match_: ${refused}'
		answer := lines.filter(!it.starts_with('cx-')).join('\n')
		assert native.exit_code == walker.exit_code, 'program ${i}: native exit ${native.exit_code} vs walker ${walker.exit_code}: ${native.output}'
		assert answer == walker.output.trim_space(), 'program ${i}: native ${native.output} vs walker ${walker.output}'
		if i < 4 {
			assert walker.exit_code == 0, 'program ${i}: ${walker.output}'
			assert lines.any(it.starts_with('cx-native: ') && it.contains('/cx-native/')), 'program ${i}: the native backend never loaded a function: ${native.output}'
		} else {
			assert walker.exit_code != 0, 'program ${i} should be refused: ${walker.output}'
		}
	}
}
