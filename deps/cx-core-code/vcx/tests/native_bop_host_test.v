module main

import os
import testenv

// native_bop_host_test.v — arithmetic over bigints in a native unit is the
// compiled tree's owned limb lane (compiled_big_op / compiled_big_idiv): an
// operand whose kid is a fresh `+ - *` answer hands its limb buffer to the
// operation, so pi-digits' `[* [+ $acc [* 2 $num]] $odd]` makes one limb
// array where the evaluator's generic operator made three, and
// `[$idiv [+ [* 3 $num] $acc] $den]` releases its dead dividend once the
// quotient is out. Before, every bigint operator in native code went through
// eval_operator_element (exact_int_fold: a fresh allocation per operation,
// never in place), so pi-digits' OUT ran slower than the walker
// (cx-private#2052: 5.0 s native against 3.6 s walked on box-2). The answer
// is the walker's, the run stays native (no bail, no refusal, no fallback),
// and the generated C carries the owned sites' mark.

const native_bop_program = "[?lib 'cx-stdlib/strings' as=str]
[?def digits (\$n)
  [?loop [= \$k 0] [= \$acc [cast 0 :bigint]] [= \$den [cast 1 :bigint]] [= \$num [cast 1 :bigint]] [= \$out '']
    [?if [= [\$str:length \$out] \$n]
      [then [break \$out]]
      [else [?let [= \$k [+ \$k 1]]
                  [= \$odd [+ [* 2 \$k] 1]]
                  [= \$acc [* [+ \$acc [* 2 \$num]] \$odd]]
                  [= \$den [* \$den \$odd]]
                  [= \$num [* \$num \$k]]
                  [= \$d [?if [> \$num \$acc] [then -1] [else [\$idiv [+ [* 3 \$num] \$acc] \$den]]]]
              [?if [or [< \$d 0] [!= \$d [\$idiv [+ [* 4 \$num] \$acc] \$den]]]
                [then [continue \$k \$acc \$den \$num \$out]]
                [else [continue \$k [* [- \$acc [* \$den \$d]] 10] \$den [* \$num 10] [\$concat \$out [\$string \$d]]]]]]]]]]
[?def main (\$n) [\$digits \$n]]
[?for [in \$k (1, 1, 1, 60)] [yield [\$main \$k]]]
"

fn nbop_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_bigint_arithmetic_in_native_code_is_the_owned_limb_lane() {
	dir := os.join_path(os.temp_dir(), 'cx_nbop_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'bop.cx')
	os.write_file(file, native_bop_program) or { panic(err) }
	walker := nbop_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('314159265358979323846264338327950288419716939937510582097494'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := nbop_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1',
		file)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'main never answered natively: ${native.output}'
	left := lines.filter(it.starts_with('cx-native: refused') || it.starts_with('cx-native: bail')
		|| it.starts_with('cx-native: fell back'))
	assert left.len == 0, 'the run left native code: ${left}'
	assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut marks := 0
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			src := os.read_file(os.join_path(cdir, f)) or { '' }
			marks += src.count('/* cxn bop */')
		}
	}
	// the spigot's owned sites: [* [+ …] $odd], [* [- …] 10], the two idivs
	// over a fresh dividend
	assert marks >= 4, 'bigint arithmetic was not the owned limb lane (${marks} owned sites): ${native.output}'
}
