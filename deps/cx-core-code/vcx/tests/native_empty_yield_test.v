module main

import os
import testenv

// native_empty_yield_test.v — cx-private#2049: a [?for] drops each yield that is
// the empty sequence `()` (the compiled tree's for_step, #1690: one yield, one
// item; the empty sequence contributes nothing), and the `cx build --native`
// executable answers as cx does. Before, the native [?for] pushed every opaque
// yield as one item: `[$count [?for [in $x $xs] [yield ()]]]` answered 3 where
// cx answers 0 (conformance program-for-022), and a yield that is `()` on some
// items only counted those too. A yielded pair of mixed shapes (opaque) is
// still one item, and [take N] counts every yield, the empty ones too (cx's
// `[take 2]` over `()`, ("a", 2), … answers the one pair).

const ney_prog = '[?def e (\$n) [\$count [?for [in \$x [\$range 1 \$n]] [yield ()]]]]
[?def k (\$n) [\$count [?for [in \$x [\$range 1 \$n]] [yield ("k", \$x)]]]]
[?def z (\$x) [?if [> \$x 1] [then ("a", \$x)] [else ()]]]
[?def h (\$n) [\$count [?for [in \$x [\$range 1 \$n]] [yield [\$z \$x]]]]]
[?def l (\$n) [?for [in \$x [\$range 1 \$n]] [yield ()]]]
[?def t (\$n) [\$count [?for [in \$x [\$range 1 \$n]] [take 2] [yield [\$z \$x]]]]]
([\$e 3], [\$k 3], [\$h 3], [\$count [\$l 2]], [\$t 4])'

const ney_want = '(0, 3, 2, 0, 1)'

fn test_a_native_for_drops_the_empty_yield_as_cx_does() {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-2049-empty-yield-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'ey.cx')
	out := os.join_path(dir, 'ey')
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, ney_prog) or { panic(err) }
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert direct.exit_code == 0, 'cx interpreted failed: ${direct.output}'
	assert direct.output.trim_space() == ney_want, 'cx answers ${direct.output}'
	bo := os.execute('env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --native ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert bo.exit_code == 0, 'cx build --native failed: ${bo.output}'
	// every def lowers: the fix keeps these comprehensions native — the six
	// defs and the program's top-level form, its own unit since
	// cx-private#1934 family D
	assert bo.output.contains('7 native function(s) linked'), bo.output
	built := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)}')
	assert built.exit_code == 0, 'the built executable failed: ${built.output}'
	assert built.output.trim_space() == ney_want, 'built ${built.output} vs cx ${direct.output}'
}
