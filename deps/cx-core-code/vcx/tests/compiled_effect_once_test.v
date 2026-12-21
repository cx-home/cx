module main

import os
import testenv

// compiled_effect_once_test.v — cx-core-code#176: a compiled run that bails
// after a closure it was given had acted re-ran the whole call on the walker,
// so the effect happened twice. No effect acts inside a compiled run now (the
// impure call refuses before it acts and the run bails), so the walker's
// re-run is the one that acts: walker == compiled == native, each effect once.

fn effect_program(path string) string {
	return "[?lib 'cx-stdlib/io' as=io]
[?def eff impure (\$x) [?let [= \$w [\$io:append-file '${path}' 'q']] \$x]]
[?def f (\$g \$d) [?let [= \$a [?to-array [?map (1, 2, 3) [using [?fn (\$x) [\$g \$x]]] [par]]]] [+ [\$count \$a] [/ 6 \$d]]]]
[?def h (\$g) [?let [= \$v [\$g 5]] [/ \$v 0]]]
([\$f [?fn (\$x) [\$eff \$x]] 0], [\$h [?fn (\$x) [\$eff \$x]]])"
}

fn run_arm(cx string, envs string, dir string, arm string) (string, string) {
	path := os.join_path(dir, 'L-${arm}')
	prog := effect_program(path)
	r := os.execute('${envs} ${os.quoted_path(cx)} --allow-read --allow-write -e ${os.quoted_path(prog)}')
	got := os.read_file(path) or { '' }
	return r.output.trim_space(), got
}

fn test_a_compiled_bail_does_not_repeat_an_effect() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx_effonce_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	wout, wfile := run_arm(cx, 'CX_COMPILED_DEFS=0 CX_NATIVE=0', dir, 'walker')
	assert wfile == 'qqqq', 'walker: ${wfile} ${wout}'
	cout, cfile := run_arm(cx, 'CX_NATIVE=0', dir, 'compiled')
	assert cfile == 'qqqq', 'compiled ran the effect ${cfile.len} times: ${cout}'
	assert cout == wout, 'compiled ${cout} vs walker ${wout}'
	if os.find_abs_path_of_executable('cc') or { '' } == '' {
		return
	}
	nout, nfile := run_arm(cx, 'HOME=${os.quoted_path(dir)} CX_NATIVE=sync', dir, 'native')
	assert nfile == 'qqqq', 'native ran the effect ${nfile.len} times: ${nout}'
	assert nout == wout, 'native ${nout} vs walker ${wout}'
}
