module main

import os
import testenv

// native_splice_par_map_test.v — a [?splice [?map … [using [?fn …]] [par]]] item
// runs as native code: the item splices the map's
// items as an array, the same items in the same order as the walker's eager
// iterator gives (cx-private#2046: binary-trees' main splices its [par] depth
// lines into the joined report, mandelbrot's rows its [par] rows; each was "a
// node the native subset has no arm for", host site 0; their maps are partials
// of a def, which carry the same loop with the partial-map fix 20caae74). Built with
// `cx build --native`, the executable runs under CX_NATIVE_STRICT=list: no def
// leaves native code, and the answers equal CX_NATIVE=0's.

const sp_program = "[?lib 'cx-stdlib/strings' as=str]
[?def line (\$d \$x) [?str '{\$d}:{\$x}']]
[?def main (\$n) [\$str:join ('head', [?splice [?map [\$range 1 \$n] [using [?fn (\$x) [\$line \$n \$x]]] [par]]], 'tail') '-']]
[?def nums (\$n) [0, [?splice [?map [\$range 1 \$n] [using [?fn (\$x) [* \$x \$x]]] [par]]]]]
{m: [\$main 3], s: [\$nums 4]}
"

fn sp_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return os.find_abs_path_of_executable('cc') or { '' } != ''
}

fn test_a_spliced_par_map_runs_natively_in_a_built_program() {
	if !sp_kit() {
		return
	}
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_nsp_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'sp.cx')
	out := os.join_path(dir, 'sp')
	os.write_file(prog, sp_program) or { panic(err) }
	off := os.execute('CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert off.exit_code == 0, off.output
	assert off.output.contains("m: 'head-3:1-3:2-3:3-tail'"), off.output
	assert off.output.contains('s: [0, 1, 4, 9, 16]'), off.output
	b := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, b.output
	run := os.execute('env CX_NATIVE_STRICT=list ${os.quoted_path(out)}')
	// the program's own output carries no newline, so a fall line can follow it on its line
	fell := run.output.split_into_lines().filter(it.contains('cx-native: fell back'))
	assert fell.len == 0, 'a spliced [par] map left native code: ${fell}'
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == off.output.trim_space(), run.output
}
