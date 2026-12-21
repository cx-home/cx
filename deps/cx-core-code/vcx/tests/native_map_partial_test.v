module main

import os
import testenv

// native_map_partial_test.v — a [?map SOURCE [using [$f A _]]] whose using is a
// partial of a def (one hole, the fixed arguments names or literals) runs as
// native code under [?to-array], as the same map written with [?fn ($x) [$f A $x]]
// does (cx-private#2046: binary-trees' main maps [using [$depth-line $deepest _]],
// mandelbrot's rows maps [using [$row $size _]]; both were "a node the native
// subset has no arm for", host site 0). Built with `cx build --native`, the
// executable runs under CX_NATIVE_STRICT=list: no def leaves native code, and the
// answers equal CX_NATIVE=0's.

const mp_program = '[?def add (\$a \$b) [+ \$a \$b]]
[?def inc (\$b) [+ \$b 1]]
[?def tail-hole (\$n) [?to-array [?map [\$range 1 \$n] [using [\$add \$n _]]]]]
[?def lone-hole (\$n) [?to-array [?map [\$range 1 \$n] [using [\$inc _]] [par]]]]
[?def head-hole (\$n) [?to-array [?map [\$range 1 \$n] [using [\$add _ 10]]]]]
{t: [\$tail-hole 4], l: [\$lone-hole 3], h: [\$head-hole 2]}
'

fn mp_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_a_partial_map_runs_natively_in_a_built_program() {
	if !mp_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nmp_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'mp.cx')
	out := os.join_path(dir, 'mp')
	os.write_file(prog, mp_program) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	fell := run.output.split_into_lines().filter(it.starts_with('cx-native: fell back'))
	assert fell.len == 0, 'a partial map left native code: ${fell}'
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.output.trim_space(), run.output
	assert run.output.contains('t: [5, 6, 7, 8]'), run.output
	assert run.output.contains('l: [2, 3, 4]'), run.output
	assert run.output.contains('h: [11, 12]'), run.output
}
