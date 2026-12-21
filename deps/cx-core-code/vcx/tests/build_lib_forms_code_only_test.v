module main

import code

// build_lib_forms_code_only_test.v — cx-core-code#267: `cx build`'s embedded
// bundle is the program's transitive [?lib] closure. code.module_lib_forms
// (build_nested_bundled_libs, cx-private#2049) read every '[?lib' in a
// module's text, so a [?lib] written inside a fn-doc example string joined
// the closure: cx-stdlib/io's write-file-bytes / append-file-bytes examples
// carry [?lib 'cx-stdlib/bytes'], and a program importing only io was built
// with seven modules where it imports six (box-1 b267r, 04:13 ET 11-20).
// A [?lib] in code — at top level or inside a def body — still counts.

fn blf_names(src string) []string {
	mut out := []string{}
	for t in code.module_lib_forms(src) {
		at := t.index("'") or { continue }
		rest := t[at + 1..]
		end := rest.index("'") or { continue }
		out << rest[..end]
	}
	return out
}

fn test_a_lib_inside_a_def_body_still_counts() {
	src := "[?lib 'cx-stdlib/strings']\n[?def f scope=public (\$x) [?do [?lib 'cx-stdlib/math'] [\$math:abs \$x]]]\n"
	assert blf_names(src) == ['cx-stdlib/strings', 'cx-stdlib/math']
}

fn test_a_lib_inside_a_triple_quoted_string_is_not_an_import() {
	src := '[fn-doc name=f\n  [example [code """[?lib \'cx-stdlib/bytes\']\n[\$io:write-file-bytes "/tmp/x" [\$bytes:from-string-utf8 "hi"]]"""] [expect """null"""]]]\n[?def f scope=public () 1]\n'
	assert blf_names(src) == []string{}
}

fn test_a_lib_inside_a_quoted_string_is_not_an_import() {
	src := "[?def f scope=public () \"[?lib 'cx-stdlib/bytes']\"]\n"
	assert blf_names(src) == []string{}
}

fn test_a_lib_inside_a_comment_or_raw_span_is_not_an_import() {
	src := "[; see [?lib 'cx-stdlib/bytes'] ]\n# [?lib 'cx-stdlib/json']\n[?def f scope=public () [#[?lib 'cx-stdlib/csv']#]]\n[?lib 'cx-stdlib/env']\n"
	assert blf_names(src) == ['cx-stdlib/env']
}

fn test_stdlib_io_does_not_import_bytes() {
	src := code.bundled_stdlib_source('cx-stdlib/io') or { panic('no bundled cx-stdlib/io') }
	names := blf_names(src)
	assert 'cx-stdlib/bytes' !in names, names.str()
	assert names == []string{}, names.str()
}

fn test_stdlib_env_does_not_import_strings() {
	src := code.bundled_stdlib_source('cx-stdlib/env') or { panic('no bundled cx-stdlib/env') }
	names := blf_names(src)
	assert names == []string{}, names.str()
}
