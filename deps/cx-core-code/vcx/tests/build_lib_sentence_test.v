module main

import os
import testenv

// build_lib_sentence_test.v — cx-private#2049 (box-2 ruling (a), one refusal
// one sentence, read by the dispatcher as covering [?lib]): a program whose
// [?lib] the run refuses is refused by `cx build` with the run's sentence,
// byte for byte — the code, `[?lib] parse:` or `[?lib] resolve:`, the loader's
// message and the line and column of the program's [?lib]. The build printed
// the inner message alone (conformance module-lib-insecure-http,
// gap-letter-025, lib-malformed-shape, lib-007, module-import-cycle under
// #2049's harness).

// bls_sentence is a refusal line from its first `cx-err:` to the line's end
fn bls_sentence(out string) string {
	at := out.index('cx-err:') or { return '' }
	tail := out[at..]
	end := tail.index('\n') or { tail.len }
	return tail[..end]
}

// bls_case writes the program (and its modules) into a fresh folder, runs it
// and builds it, and answers the two refusal lines
fn bls_case(label string, prog_src string, files map[string]string) (string, string, string) {
	cx := testenv.cx_bin()
	dir := os.join_path(os.temp_dir(), 'cx-2049-lib-sentence-${label}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'prog.cx')
	out := os.join_path(dir, 'prog')
	os.write_file(prog, prog_src) or { panic(err) }
	for name, text in files {
		os.write_file(os.join_path(dir, name), text) or { panic(err) }
	}
	direct := os.execute('${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	assert direct.exit_code != 0, '${label}: cx runs the program: ${direct.output}'
	built := os.execute('${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert built.exit_code != 0, '${label}: cx build accepted the program: ${built.output}'
	assert !os.exists(out), '${label}: cx build wrote an executable'
	return bls_sentence(direct.output), bls_sentence(built.output), built.output
}

fn bls_same(label string, prog_src string, files map[string]string, mark string) {
	want, got, raw := bls_case(label, prog_src, files)
	assert want != '', label
	assert want.contains(mark), '${label}: ${want}'
	assert want.contains(' at line 2:1'), '${label}: ${want}'
	assert got == want, '${label}:\ncx build: ${raw}\ncx:       ${want}'
}

fn test_a_lib_form_the_lib_parser_rejects() {
	bls_same('insecure', "\n[?lib 'http://cdn.example.com/insecure.cx']\n", map[string]string{},
		'[?lib] parse:')
	bls_same('alias', "\n[?lib 'cx-stdlib/strings' :as s]\n[\$s:upper 'a']\n", map[string]string{},
		'[?lib] parse:')
	bls_same('shape', "\n[?lib './a.cx' './b.cx']\n", map[string]string{}, '[?lib] parse:')
}

fn test_a_module_file_that_cannot_be_read() {
	bls_same('missing', "\n[?lib './missing-module.cx' as=a]\n[\$a:start]\n", map[string]string{},
		'[?lib] resolve:')
}

fn test_a_module_text_the_loader_cannot_scan() {
	bls_same('raw', "\n[?lib './raw-module.cx' as=m]\n[\$m:f]\n", {
		'raw-module.cx': '[# never closed\n[?def f scope=public () 1]\n'
	}, '[?lib] resolve:')
}

fn test_a_module_reached_through_a_module() {
	bls_same('nested', "\n[?lib './outer.cx' as=o]\n[\$o:f]\n", {
		'outer.cx': "[?lib './inner-missing.cx' as=i]\n[?def f scope=public () 1]\n"
	}, '[?lib] resolve:')
}

// cx-core-code#267: a registered-name [?lib] that names no module is refused by
// the run (MODULE_UNKNOWN_REGISTERED, CXER0213), so `cx build` refuses it with
// the same sentence. The build carried nothing for it and wrote OUT, whose own
// refusal then differed from `cx PROG.cx`'s: the kit's image bundles no module
// source, so its sentence lost the bundled spelling the run names (`term` →
// "this build bundles `cx-stdlib/term`"). A retired name and a name no bundled
// namespace carries are refused the same way, and so is one a path-form module
// of the program imports.
fn test_a_registered_name_that_names_no_module() {
	bls_same('unknown-spelling', "\n[?lib 'term' as=t]\n[?def f () 1]\n", map[string]string{},
		'MODULE_UNKNOWN_REGISTERED')
	bls_same('unknown-none', "\n[?lib 'no-such/module-267' as=t]\n[?def f () 1]\n",
		map[string]string{}, 'MODULE_UNKNOWN_REGISTERED')
	bls_same('retired', "\n[?lib 'cx-x/ux' as=t]\n[?def f () 1]\n", map[string]string{},
		'was retired')
	bls_same('nested-registered', "\n[?lib './outer.cx' as=o]\n[\$o:f]\n", {
		'outer.cx': "[?lib 'term' as=t]\n[?def f scope=public () 1]\n"
	}, 'MODULE_UNKNOWN_REGISTERED')
}
