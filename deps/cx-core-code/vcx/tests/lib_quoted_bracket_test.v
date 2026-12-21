module main

import os
import testenv

// lib_quoted_bracket_test.v — cx-core-code#478: a [?lib] module holding a
// bracket inside a raw or triple-quoted string (`r'\['`, `'''a]b'''`,
// `'''a[b'''`, `r'''…'''`) was refused at load (MODULE_PARSE, stray `]` /
// unbalanced `[`): the module loader's bracket scan read the quote after an
// `r` and the third quote of `'''` as prose apostrophes. Each module must load
// under `cx` and under `cx build` (the build's span scan) and answer the value
// the same const answers in a main program; `r'a]b'` (no raw string in a main
// program, where `r'a` is a prose run) loads as `'a]b'`, as it did at core
// b63c79e.

fn lqb_dir(label string) string {
	dir := os.join_path(os.temp_dir(), 'cx-478-lib-${label}-${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// lqb_run writes the const into a module and a main program, and answers
// (main's output, cx's output through [?lib], cx build's executable output)
fn lqb_run(label string, lit string) (os.Result, os.Result, os.Result) {
	cx := testenv.cx_bin()
	dir := lqb_dir(label)
	defer {
		os.rmdir_all(dir) or {}
	}
	os.write_file(os.join_path(dir, 'm.cx'), '[?const value ${lit}]\n[?def get scope=public () \$value]\n') or {
		panic(err)
	}
	main_src := os.join_path(dir, 'main.cx')
	os.write_file(main_src, '[?const value ${lit}]\n[?def get () \$value]\n[\$get]\n') or {
		panic(err)
	}
	prog := os.join_path(dir, 'prog.cx')
	os.write_file(prog, "[?lib './m.cx' as=m]\n[\$m:get]\n") or { panic(err) }
	direct := os.execute('${os.quoted_path(cx)} ${os.quoted_path(main_src)}')
	via_lib := os.execute('${os.quoted_path(cx)} --allow-read ${os.quoted_path(prog)}')
	exe := os.join_path(dir, 'prog')
	built := os.execute('${os.quoted_path(cx)} build ${os.quoted_path(prog)} -o ${os.quoted_path(exe)}')
	if built.exit_code != 0 {
		return direct, via_lib, built
	}
	ran := os.execute(os.quoted_path(exe))
	return direct, via_lib, ran
}

fn lqb_loads(label string, lit string) {
	direct, via_lib, built := lqb_run(label, lit)
	assert direct.exit_code == 0, '${label}: main program: ${direct.output}'
	assert via_lib.exit_code == 0, '${label}: [?lib]: ${via_lib.output}'
	assert via_lib.output == direct.output, '${label}: [?lib] ${via_lib.output} vs main ${direct.output}'
	assert built.exit_code == 0, '${label}: cx build: ${built.output}'
	assert built.output == direct.output, '${label}: built ${built.output} vs main ${direct.output}'
}

fn test_a_triple_single_quoted_string_with_a_close_bracket() {
	lqb_loads('tq-close', "'''a]b'''")
}

fn test_a_triple_single_quoted_string_with_an_open_bracket() {
	lqb_loads('tq-open', "'''a[b'''")
}

fn test_a_raw_triple_quoted_regex_with_brackets() {
	// exercises/sgf-parsing's pattern (cx-examples)
	lqb_loads('raw-tq', "r'''\\[((?:\\\\.|[^\\\\\\]])*)\\]'''")
}

fn test_an_r_prefixed_quote_holding_an_open_bracket() {
	lqb_loads('r-open', "r'\\['")
}

fn test_an_r_prefixed_quote_holding_a_close_bracket() {
	// the module's const reader takes `r'a]b'` whole, as it did before the scan
	// regressed (core b63c79e); a main program reads `r'a` as a prose run (no
	// one-quote raw string in the program lexer), a reading this fix leaves alone
	_, via_lib, built := lqb_run('r-close', "r'a]b'")
	assert via_lib.exit_code == 0, 'r-close: [?lib]: ${via_lib.output}'
	assert via_lib.output.contains("'a]b'"), 'r-close: [?lib]: ${via_lib.output}'
	assert built.exit_code == 0, 'r-close: cx build: ${built.output}'
	assert built.output == via_lib.output, 'r-close: built ${built.output} vs [?lib] ${via_lib.output}'
}
