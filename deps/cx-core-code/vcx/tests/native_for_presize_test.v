module main

import os
import testenv

// native_for_presize_test.v — a native [?for-array] whose first generator
// walks an array sizes its output to that array (or to its [take N] / a
// prefix consumer's bound) instead of growing it by doubling (code.md §8.3:
// the comprehension's value is the yields in order; a [where] yields fewer,
// a nested generator more; a [take N] the first N). walker == native, and
// nothing leaves the native run. A def runs native from the call after its
// build (its answer's shape is noted on the first compiled run, the
// library built at a later call), so the program calls every def six
// times and the walker's answer is the six rounds.

const native_presize_program = '[?def squares (\$xs) [?for-array [in \$x \$xs] [yield [* \$x \$x]]]]
[?def evens (\$xs) [?for-array [in \$x \$xs] [where [= [% \$x 2] 0]] [yield \$x]]]
[?def firsts (\$xs) [?for-array [in \$x \$xs] [take 3] [yield [+ \$x 100]]]]
[?def pairs (\$xs \$ys) [?for-array [in \$x \$xs] [in \$y \$ys] [yield [+ [* 10 \$x] \$y]]]]
[?def none (\$xs) [?for-array [in \$x \$xs] [where [> \$x 1000]] [yield \$x]]]
[?let [= \$xs [?for-array [in \$i [\$range 1 40]] [yield \$i]]]
  [?for-array [in \$_ [\$range 1 6]]
    [yield ([\$squares \$xs], [\$evens \$xs], [\$firsts \$xs], [\$pairs [1, 2, 3] [4, 5]], [\$none \$xs], [\$squares []], [\$firsts [7]])]]]'

fn npre_run(env string, program string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(program)}')
}

fn test_a_for_array_over_an_array_runs_native_and_answers_the_walkers_arrays() {
	walker := npre_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', native_presize_program)
	assert walker.exit_code == 0, walker.output
	assert walker.output.contains('1600') && walker.output.contains('[101, 102, 103]')
		&& walker.output.contains('[14, 15, 24, 25, 34, 35]'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx_npre_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	native := npre_run('HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1',
		native_presize_program)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	// 'ran' is traced once per def: the five defs each ran native ('ran
	// optimized' is the in-process swap's trace, not another def)
	assert lines.filter(it.starts_with('cx-native: ran ')
		&& !it.starts_with('cx-native: ran optimized ')).len == 5, 'the defs did not all run natively: ${native.output}'
	left := lines.filter(it.starts_with('cx-native: refused') || it.starts_with('cx-native: bail'))
	assert left.len == 0, 'a comprehension left the native run: ${left}'
	assert lines.filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
}
