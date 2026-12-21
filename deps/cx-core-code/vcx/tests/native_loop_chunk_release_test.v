module main

import os
import testenv

// native_loop_chunk_release_test.v — a native [?loop]'s [continue] gives back
// the steps' allocations once they have crossed into another chunk of the
// call's arena (cx-private#1934). The release was keyed on what the chunk had
// left: more left than at the mark was read as "another chunk", but a step
// that crosses into a fresh chunk can leave less there than the mark's chunk
// had, and the steps' garbage then stayed for the whole loop — spectral-norm's
// main, native, held 1.2 MB of arena at N=1000 and 2.4 MB at N=2000 after ten
// rounds (box-p-snarena), against one round's worth. Here spectral-norm's ten
// rounds (each about 120 bytes per item) run in one native call at three
// sizes; its arena high-water stays under three rounds' worth at each, and
// the answer is the walker's.

const native_loop_chunk_program = '[?def a (\$i \$j) [?let [= \$ij [+ \$i \$j]] [/ 1.0e0 [+ [\$idiv [* [- \$ij 1] [- \$ij 2]] 2] \$i]]]]
[?def times (\$u \$t) [?to-array [?map [\$range 1 [\$count \$u]] [using [?fn (\$i) [\$sum [?for [in (\$j, \$uj) [?enumerate \$u]] [yield [* [?if \$t [then [\$a \$j \$i]] [else [\$a \$i \$j]]] \$uj]]]]]] [par]]]]
[?def ata (\$u) [\$times [\$times \$u false] true]]
[?def run (\$n) [?loop [= \$r 0] [= \$u [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [= \$v [?for-array [in \$_ [\$range 1 \$n]] [yield 1.0e0]]] [?if [= \$r 10] [then [break [\$sum [?for [in \$x \$v] [yield \$x]]]]] [else [?let [= \$w [\$ata \$u]] [continue [+ \$r 1] [\$ata \$w] \$w]]]]]]
[?for [in \$n (1, 1, 1, N)] [yield [\$run \$n]]]'

fn nlc_run(env string, n int) os.Result {
	cx := testenv.cx_bin()
	prog := native_loop_chunk_program.replace('N)', '${n})')
	return os.execute('${env} ${os.quoted_path(cx)} -e ${os.quoted_path(prog)}')
}

fn nlc_high_water(out string) i64 {
	mut hw := i64(0)
	for l in out.split_into_lines() {
		if l.starts_with('cx-native: arena high-water ') {
			b := l.all_after('high-water ').all_before(' ').i64()
			if b > hw {
				hw = b
			}
		}
	}
	return hw
}

fn test_a_native_loop_gives_back_steps_that_crossed_into_another_chunk() {
	walker := nlc_run('CX_COMPILED_DEFS=0 CX_NATIVE=0', 60)
	assert walker.exit_code == 0, walker.output
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return // no C compiler: the native backend is off
	}
	dir := os.join_path(os.temp_dir(), 'cx_nlc_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	env := 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync CX_NATIVE_TRACE=1'
	small := nlc_run(env, 60)
	assert small.exit_code == 0, small.output
	assert small.output.split_into_lines().filter(it.starts_with('cx-native: ran ')).len > 0, 'run never answered natively: ${small.output}'
	assert small.output.split_into_lines().filter(!it.starts_with('cx-')).join('\n') == walker.output.trim_space(), 'native ${small.output} vs walker ${walker.output}'
	mut over := []string{}
	for n in [1000, 1500, 2000] {
		r := nlc_run(env, n)
		assert r.exit_code == 0, r.output
		assert !r.output.contains('cx-native: bail'), 'n=${n}: bailed: ${r.output}'
		hw := nlc_high_water(r.output)
		// one round allocates about 120 bytes per item; three rounds' worth
		bound := i64(360) * n
		if hw > bound {
			over << 'n=${n} high-water ${hw} B > ${bound} B'
		}
	}
	assert over.len == 0, 'the loop kept its steps\' allocations: ${over}'
}
