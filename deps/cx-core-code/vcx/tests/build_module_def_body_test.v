module main

import os
import testenv

// build_module_def_body_test.v — cx-core-code#275: a program that loads a `./`
// module with a def whose body does not parse is refused by `cx PROG.cx` at
// load (CXER0212, the def named and its line and column in the module), and
// `cx build` must refuse it too. Before, the build carried the module and the
// executable built each def body at its first call, so a program calling only
// the module's sound defs ran and answered (conformance program-lib-009 /
// 012 / 013 / 014 under cx-private#2049's harness: `2`, or the broken def's
// own text, where cx refuses).

const bmdb_module = '[?def ok scope=public (\$x) [+ \$x 1]]\n\n[?def f scope=public (\$x) [+ \$x ) 1]]\n'

const bmdb_prog = "[?lib './broken.cx' as=m]\n[\$m:ok 1]\n"

fn test_cx_build_refuses_a_module_def_body_cx_refuses_at_load() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-275-module-def-body-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'prog.cx')
	out := os.join_path(dir, 'prog')
	os.write_file(os.join_path(dir, 'broken.cx'), bmdb_module) or { panic(err) }
	os.write_file(prog, bmdb_prog) or { panic(err) }
	direct := os.execute('${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	assert direct.exit_code != 0, 'cx runs the program: ${direct.output}'
	// the load's own refusal, read from cx's output (the code, the def, its line
	// and column in the module), is the sentence the build must give
	at := direct.output.index('cx-err:') or { -1 }
	assert at >= 0, direct.output
	tail := direct.output[at..]
	end := tail.index(' in module') or { -1 }
	assert end > 0, direct.output
	want := tail[..end + ' in module'.len]
	assert want.contains('def `f` body parse:'), want
	assert want.contains('at line 3:33'), want
	built := os.execute('${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert built.exit_code != 0, 'cx build accepted the program: ${built.output}'
	assert !os.exists(out), 'cx build wrote an executable'
	assert built.output.contains(want), built.output
	assert built.output.contains('broken.cx'), built.output
}

fn test_cx_build_still_carries_a_sound_module() {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-275-module-sound-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'prog.cx')
	out := os.join_path(dir, 'prog')
	os.write_file(os.join_path(dir, 'sound.cx'), '[?def ok scope=public (\$x) [+ \$x 1]]\n[?def g scope=public (\$x) [* \$x 2]]\n') or {
		panic(err)
	}
	os.write_file(prog, "[?lib './sound.cx' as=m]\n[\$m:ok 1]\n") or { panic(err) }
	built := os.execute('${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert built.exit_code == 0, built.output
	run := os.execute(os.quoted_path(out))
	assert run.exit_code == 0, run.output
	assert run.output.trim_space() == '2', run.output
}
