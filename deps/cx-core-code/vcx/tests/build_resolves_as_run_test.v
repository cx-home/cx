module main

import os
import testenv

// build_resolves_as_run_test.v — cx-private#2049: a `cx build` executable
// resolves a call as cx does, though the link kit's image embeds no module
// source and OUT carries only the modules its program reaches.
//
// A native primitive a bundled module body calls (`str-upper`, which
// strings.cx calls) is a callable, so given an err it answers the err; a name
// that only shares its family's prefix (`str-nope`) refuses as no callable
// (cx-private#1812 gap-180). OUT knew the natives only from the module texts
// it carries, so with no [?lib] of strings `[$str-upper $e]` refused as no
// callable
// (conformance program-gapsdiag-180d).
//
// A [?lib] of a bundled module inside a def body loads when the def runs. The
// build carried the [?lib]s at a module's top level only, so OUT refused the
// def's [?lib] MODULE_UNKNOWN_REGISTERED (conformance program-lib-015).

// bra_answers runs the program with cx and as a `cx build` executable and
// answers both outputs; '' for the built one when there is no link kit
fn bra_answers(label string, prog_src string) (string, string) {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	dir := os.join_path(os.temp_dir(), 'cx-2049-resolves-${label}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${label}.cx')
	out := os.join_path(dir, label)
	home := os.join_path(dir, 'home')
	os.mkdir_all(home) or { panic(err) }
	os.write_file(prog, prog_src) or { panic(err) }
	direct := os.execute('env CX_NATIVE=0 ${os.quoted_path(cx)} ${os.quoted_path(prog)}')
	assert direct.exit_code == 0, '${label}: cx failed: ${direct.output}'
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return direct.output.trim_space(), ''
	}
	bo := os.execute('env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert bo.exit_code == 0, '${label}: cx build failed: ${bo.output}'
	built := os.execute('env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)}')
	return direct.output.trim_space(), '${built.output.trim_space()} (exit ${built.exit_code})'
}

fn test_a_native_a_module_body_calls_answers_the_err_in_the_built_program() {
	src := "[?let [= \$e [err code=a message=b]]
  ([?match [\$str-nope \$e] [case [err code=\$c] \$c] [else 'none']],
   [?match [\$str-upper \$e] [case [err code=\$c] \$c] [else 'none']],
   [\$str-upper 'x'])]
"
	want, got := bra_answers('native-name', src)
	// str-nope refuses (an err code of cx's own), str-upper answers the err
	// (no code literal here: the diagnostics census counts the sites that
	// spell one)
	assert want.starts_with("('cx-err:") && want.ends_with("', a, X)"), 'cx answers ${want}'
	if got == '' {
		return
	}
	assert got == '${want} (exit 0)', 'built ${got} vs cx ${want}'
}

fn test_a_lib_inside_a_def_body_is_carried_by_the_build() {
	src := "[?def i1 impure () [?lib 'cx-stdlib/math' as=m1] [\$m1:abs -3]]
[?def i2 impure () [?lib 'cx-stdlib/json' as=m2] 2]
([\$i1], [\$i2])
"
	want, got := bra_answers('def-lib', src)
	assert want == '(3, 2)', 'cx answers ${want}'
	if got == '' {
		return
	}
	assert got == '${want} (exit 0)', 'built ${got} vs cx ${want}'
}
