module main

import os
import testenv

// native_join_slices_test.v — [$array:join (P1, P2, …)] over a literal
// sequence of slices (arr-subarray calls, arr-reverse over an array, whole
// arrays of one element shape) is generated as ONE allocation, each piece
// copied once from its source (cx-private#2052, fannkuch-redux: rotate's
// three subarrays, their sequence and the join were five arena allocations
// and two copies of every item, for every one of the n! permutations). The
// answer is the walker's — empty pieces, a reversed piece, a whole array —
// and the generated C carries the fused join's mark.

const native_join_slices_program = "[?lib 'cx-stdlib/array' as=array]
[?def rotate (\$p \$len \$d)
  [\$array:join ([\$array:subarray \$p [+ \$d 1] [- \$len \$d]], [\$array:subarray \$p 1 \$d], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def rp (\$p \$len)
  [\$array:join ([\$array:reverse [\$array:subarray \$p 1 \$len]], [\$array:subarray \$p [+ \$len 1] [\$count \$p]])]]
[?def run (\$n)
  [?let [= \$p [?for-array [in \$i [\$range 0 [- \$n 1]]] [yield \$i]]]
        [= \$a [\$rotate \$p \$n 2]] [= \$b [\$rp \$a 3]] [= \$c [\$rotate \$b 2 1]] [= \$d [\$rp \$c \$n]]
    (\$a, \$b, \$c, \$d, [\$rotate \$p \$n 0], [\$rp \$p 0], [\$array:join (\$p, [\$array:reverse \$p], [\$array:subarray \$p 2 0])])]]
[?for [in \$n (5, 5, 5, 7)] [yield [\$run \$n]]]
"

fn njs_run(env string, file string) os.Result {
	cx := testenv.cx_bin()
	return os.execute('${env} ${os.quoted_path(cx)} --allow-all ${os.quoted_path(file)}')
}

fn test_a_join_of_slices_is_one_allocation_with_the_walkers_answer() {
	dir := os.join_path(os.temp_dir(), 'cx_njs_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	file := os.join_path(dir, 'js.cx')
	os.write_file(file, native_join_slices_program) or { panic(err) }
	walker := njs_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', file)
	assert walker.exit_code == 0, walker.output
	// rotate (0..4) by 2 over 5: [2, 3, 4, 0, 1]; rp of it over 3: [4, 3, 2, 0, 1]
	assert walker.output.contains('[2, 3, 4, 0, 1]') && walker.output.contains('[4, 3, 2, 0, 1]'), walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	home := os.join_path(dir, 'h')
	os.mkdir_all(home) or { panic(err) }
	native := njs_run('HOME=${os.quoted_path(home)} CX_NATIVE=sync CX_NATIVE_TRACE=1 CX_NATIVE_KEEP=1', file)
	assert native.exit_code == 0, native.output
	lines := native.output.split_into_lines()
	assert lines.filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively: ${native.output}'
	left := lines.filter(it.starts_with('cx-native: refused') || it.starts_with('cx-native: bail')
		|| it.starts_with('cx-native: call_d'))
	assert left.len == 0, 'a join left the native run: ${left}'
	assert lines.filter(!it.starts_with('cx-')).join('\n').trim_space() == walker.output.trim_space(), 'native ${native.output} vs walker ${walker.output}'
	// the kept generated C (CX_NATIVE_KEEP) of run's unit carries the fused join
	cdir := os.join_path(home, '.cache', 'cx-native')
	mut marks := 0
	for f in os.ls(cdir) or { []string{} } {
		if f.ends_with('.c') {
			src := os.read_file(os.join_path(cdir, f)) or { '' }
			marks += src.count('/* cxn join-slices */')
		}
	}
	// rotate twice, rp twice, rotate, rp, and the literal join: seven sites in run's unit
	assert marks >= 7, 'the joins were not fused (${marks} fused of 7): ${native.output}'
}
