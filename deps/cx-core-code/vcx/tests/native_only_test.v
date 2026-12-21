module main

import os
import testenv

// native_only_test.v — cx-private#2045, the native DONE check: `cx build --native --native-only`
// runs the built executable once with the training run's arguments under CX_NATIVE_STRICT=top;
// a def or a top-level form that ran outside native code (the walker, or the compiled tree)
// refuses the build with status 3, naming it, the call or position that ran it and why; a
// program whose defs and top-level forms all ran native builds. The check took the top-level
// forms in when all ten Benchmarks Game programs read native under CX_NATIVE_STRICT=top on a
// merged head (TOP-R3, NATIVE ASK-2 07:25 ET 11-20; cx-private#2046, merge 165's 176dff7db).

fn strict_build(name string, src string) (os.Result, string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-native-only-${name}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	prog := os.join_path(dir, '${name}.cx')
	out := os.join_path(dir, name)
	os.write_file(prog, src) or { panic(err) }
	r := os.execute('env HOME=${os.quoted_path(dir)} ${os.quoted_path(cx)} build --native --native-only --allow-all ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	return r, out, dir
}

fn strict_kit() bool {
	kit := os.join_path(os.dir(testenv.cx_bin()), 'native-kit')
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return false
	}
	return true
}

fn test_a_def_that_runs_on_the_walker_refuses_a_native_only_build_naming_it() {
	if !strict_kit() {
		return
	}
	// say's [?else] beside its effect call keeps it off native code
	// (cx-private#2047: a catching form beside an effect is refused), so the
	// walker runs it; an impure def the native subset takes builds native
	// (native_effects_io_test)
	r, out, dir := strict_build('fall', "[?lib 'cx-stdlib/env' as=env]
[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?def say impure (\$x) [?else [\$env:write-line [str \$x]] null]]
[\$say [\$sq 10]]
")
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 3, 'a --native-only build with a walker def exits 3: ${r.exit_code} ${r.output}'
	assert r.output.contains('cx-native: fell back at say (called at 4:'), 'names the def and its call: ${r.output}'
	assert r.output.contains('ran on the walker'), 'says why: ${r.output}'
	assert !r.output.contains('fell back at sq'), 'the native def is not named: ${r.output}'
	assert !os.exists(out), 'no executable is written'
}

// TOP-R3: a top-level form that runs on the walker refuses the build too (under
// CX_NATIVE_STRICT=1 this program built: its one def ran native, its top form on the walker)
fn test_a_top_level_form_that_runs_on_the_walker_refuses_a_native_only_build_naming_it() {
	if !strict_kit() {
		return
	}
	r, out, dir := strict_build('topfall', "[?lib 'cx-stdlib/env' as=env]
[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[?else [\$env:write-line [str [\$sq 10]]] null]
")
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 3, 'a --native-only build with a walker top-level form exits 3: ${r.exit_code} ${r.output}'
	assert r.output.contains('cx-native: fell back at a top-level form at 3:1'), 'names the form and its position: ${r.output}'
	assert r.output.contains('ran on the walker'), 'says why: ${r.output}'
	assert !os.exists(out), 'no executable is written'
}

fn test_a_program_whose_defs_all_run_native_builds_native_only() {
	if !strict_kit() {
		return
	}
	r, out, dir := strict_build('native', "[?def sq (\$n) [\$sum [?for [in \$i [\$range 1 \$n]] [yield [* \$i \$i]]]]]
[\$sq 10]
")
	defer {
		os.rmdir_all(dir) or {}
	}
	assert r.exit_code == 0, 'a --native-only build of an all-native program passes: ${r.output}'
	assert os.exists(out), 'the executable is written'
	run := os.execute('env CX_NATIVE_STRICT=top ${os.quoted_path(out)}')
	assert run.exit_code == 0, 'the executable passes the check itself: ${run.exit_code} ${run.output}'
	assert run.output.trim_space() == '385', 'answers: ${run.output}'
}

fn test_the_native_only_flag_needs_native() {
	cx := testenv.cx_bin()
	r := os.execute('${os.quoted_path(cx)} build --native-only x.cx -o x')
	assert r.exit_code == 2, 'usage: ${r.output}'
	assert r.output.contains('--native-only checks a --native build'), r.output
}
