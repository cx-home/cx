module main

import os
import testenv

// build_module_path_sentence_test.v — cx-private#2049: a `cx build`
// executable names a carried module as cx names it. OUT runs its program
// rooted at module_bundle_root (/__cx_build__/p/…, cx-private#1951) so its
// own modules are the carried ones wherever it sits; a refusal that names the
// module (a non-exported member, a name declared twice, a [?lib] a module
// cannot resolve) named that root, where cx names the module file's own path.
// The conformance corpus read six such cases DIFF-STDERR under the native tier
// on the merged head 23d574acf (box-p-n3corp2049 strict): module-visibility-
// private, program-def-visibility-private-unreachable, module-duplicate-def-
// refuses-every-load and three platform-module cases.

// bmp_errs runs the program with cx and as its `cx build` executable from the
// same directory and answers both stderrs and exit codes; '' for the built one
// when there is no link kit
fn bmp_errs(label string, prog_src string, mods map[string]string) (string, string) {
	cx := testenv.cx_bin()
	kit := os.join_path(os.dir(cx), 'native-kit')
	dir := os.real_path(os.temp_dir()) + '/cx-2049-modpath-${label}-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'home')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, '${label}.cx')
	os.write_file(prog, prog_src) or { panic(err) }
	for name, text in mods {
		os.write_file(os.join_path(dir, name), text) or { panic(err) }
	}
	home := os.join_path(dir, 'home')
	direct := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)} 2>&1 >/dev/null')
	want := '${direct.output.trim_space()} (exit ${direct.exit_code})'
	if !os.exists(os.join_path(kit, 'libcx-cli.a')) {
		println('skip: no link kit at ${kit} (make cli-kit)')
		return want, ''
	}
	out := os.join_path(dir, label)
	bo := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --allow-read ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	// cx build refuses a [?lib] the run refuses, with the run's sentence
	// (cx-core-code#267): no OUT then, and the build's refusal is what the
	// caller compares
	if bo.exit_code != 0 {
		return want, 'build refused: ${bo.output.trim_space()}'
	}
	built := os.execute('cd ${os.quoted_path(dir)} && env -i HOME=${os.quoted_path(home)} PATH= ${os.quoted_path(out)} 2>&1 >/dev/null')
	return want, '${built.output.trim_space()} (exit ${built.exit_code})'
}

fn test_a_built_program_names_a_carried_module_as_cx_does() {
	want, got := bmp_errs('private', "[?lib './m.cx' as=m]\n[\$m:hidden 1]\n", {
		'm.cx': '[?def shown scope=public (\$x) [+ \$x 1]]\n[?def hidden (\$x) [* \$x 2]]\n'
	})
	assert want.contains('cx-err:') && want.contains('/m.cx`'), 'cx answers ${want}'
	if got == '' {
		return
	}
	assert !got.contains('__cx_build__'), 'the built program named the bundle root: ${got}'
	assert got == want, 'built ${got} vs cx ${want}'
}

fn test_a_built_program_names_a_module_s_duplicate_def_as_cx_does() {
	want, got := bmp_errs('dup', "[?lib './d.cx' as=d]\n[\$d:twice 21]\n", {
		'd.cx': '[?def twice scope=public (\$x) [* \$x 2]]\n[?def twice scope=public (\$x) [+ \$x \$x]]\n'
	})
	assert want.contains('cx-err:') && want.contains('/d.cx`'), 'cx answers ${want}'
	if got == '' {
		return
	}
	assert got == want, 'built ${got} vs cx ${want}'
}

// A carried module that fails the load's static purity check (#1298): cx
// refuses its [?lib] CXER0233 at load. A built executable loads a carried
// module heads-only (cx-private#1934 lever 12), its purity check deferred to
// each def's first build, where a refusal was a V panic on a thread — OUT and
// the build's --native training run crashed (the corpus's strict BUILD-FAILs
// program-purity-module-001 and -004 on 23d574acf). The build refuses such a
// program with cx's own sentence, as it refuses a module cx cannot load
// (build_lib_check).
fn test_cx_build_refuses_a_module_cx_refuses_for_purity_with_cx_s_sentence() {
	cx := testenv.cx_bin()
	dir := os.real_path(os.temp_dir()) + '/cx-2049-modpurity-${os.getpid()}'
	os.rmdir_all(dir) or {}
	os.mkdir_all(os.join_path(dir, 'home')) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'p.cx')
	os.write_file(prog, "\n[?lib './imp.cx' as=m]\n[\$m:quiet 1]\n") or { panic(err) }
	os.write_file(os.join_path(dir, 'imp.cx'), '[?def bump scope=public impure [effects [write]] (\$x) [+ \$x 1]]\n[?def quiet scope=public (\$x) [\$bump \$x]]\n') or {
		panic(err)
	}
	home := os.join_path(dir, 'home')
	direct := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} CX_NATIVE=0 ${os.quoted_path(cx)} --allow-read p.cx 2>&1 >/dev/null')
	assert direct.exit_code != 0 && direct.output.contains('cx-err:CXER0233'), 'cx answers ${direct.output}'
	sentence := direct.output.trim_space().all_after('error: ')
	bo := os.execute('cd ${os.quoted_path(dir)} && env HOME=${os.quoted_path(home)} ${os.quoted_path(cx)} build --allow-read p.cx -o p 2>&1')
	assert !bo.output.contains('V panic'), 'cx build panicked: ${bo.output}'
	assert bo.exit_code != 0 && bo.output.contains(sentence), 'cx build answered ${bo.output} (exit ${bo.exit_code}), cx refuses with ${sentence}'
}

// A platform-group resolver no module answers (cx-private#2049, the corpus's
// strict DIFF-STDERRs program-def-visibility-platform-*): cx — the platform
// cx — says the resolver matches no module. A built executable carries the
// platform packs its closure needs (cx-private#2008), so a cx-platform/
// module the building cx resolves is in it; one OUT cannot resolve is one cx
// could not either. OUT said instead that it is a platform-group module and
// the artifact carries no platform code (the cli / embed profile's sentence,
// cx-private#1581), which is not so of a built executable.
fn test_a_built_program_refuses_an_unknown_platform_module_as_cx_does() {
	want, got := bmp_errs('platform', "[?lib 'cx-platform/no-such-module-2049' as=o]\n[\$o:seam 1]\n", map[string]string{})
	if !want.contains('matches no module') {
		println('skip: this cx is not the platform cx (${want})')
		return
	}
	if got == '' {
		return
	}
	if got.starts_with('build refused: ') {
		// the build refused it, as cx-core-code#267 has it: with the run's sentence
		sentence := want.all_after('MODULE_UNKNOWN_REGISTERED:').all_before_last(' (exit').all_before(' at line').trim_space()
		assert sentence.len > 0 && got.contains(sentence), 'cx build refused with ${got}, not cx\'s ${want}'
		return
	}
	assert got == want, 'built ${got} vs cx ${want}'
}
