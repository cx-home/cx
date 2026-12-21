module code

// module_keep_alias_test.v — https://github.com/cx-home/cx-core-code/issues/268:
// a call names the module its def is in. `[$str:replace …]` kept every carried
// module's `replace` — cx-stdlib/re's too, whose text calls `$re-replace`, so
// a program that imports cx-stdlib/re for an entry it never calls linked RE2
// (reverse-complement: seven resident pages of an idle 4.4 MB, box-2 arm64).

const ka_strings = "[?def replace scope=public (\$s \$a \$b) [\$str-replace \$s \$a \$b]]
[?def split-limit scope=public (\$s \$sep \$max) [\$str-split-limit \$s \$sep \$max]]
[?def split scope=public (\$s \$sep) [\$split-limit \$s \$sep 0]]
[?def find scope=public (\$s \$t) [\$str-find \$s \$t]]
"

const ka_re = "[?def replace scope=public (\$re \$s \$t) [\$re-replace \$re \$s \$t]]
[?def split-limit scope=public (\$re \$s \$max) [\$re-split-limit \$re \$s \$max]]
[?def split scope=public (\$re \$s) [\$re-split \$re \$s]]
[?def find scope=public (\$re \$s) [\$re-find \$re \$s]]
[?def compile scope=public (\$p) [\$re-compile \$p]]
"

const ka_mod = "[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/re' as=re]
[?def go scope=public (\$t) [\$str:split [\$str:replace \$t 'a' 'b'] ',']]
[?def pat scope=public (\$t) [\$re:replace [\$re:compile 'a+'] \$t 'b']]
"

const ka_prog = "[?lib './m.cx' as=s]\n[\$s:go 'a,a']"

fn ka_keep(prog string, m string, strings string) map[string][]string {
	return module_kept_defs(prog, {
		'm.cx':                      m
		'bundled:cx-stdlib/strings': strings
		'bundled:cx-stdlib/re':      ka_re
	}) or { panic('no eval entry') }
}

fn test_an_alias_call_keeps_the_def_of_its_module_alone() {
	keep := ka_keep(ka_prog, ka_mod, ka_strings)
	assert keep['m.cx'] == ['go'], '${keep}'
	// replace by its alias; split by its alias, and split-limit by split's own bare call
	assert keep['bundled:cx-stdlib/strings'] == ['replace', 'split', 'split-limit'], '${keep}'
	assert 'bundled:cx-stdlib/re' in keep
	assert keep['bundled:cx-stdlib/re'] == []string{}, 'cx-stdlib/re: no def of it is named — `\$str:replace` names strings\' replace, strings\' `\$split-limit` its own: ${keep['bundled:cx-stdlib/re']}'
}

fn test_a_word_that_is_no_call_of_one_module_keeps_every_def_of_that_name() {
	// a string naming it
	k1 := ka_keep(ka_prog, ka_mod.replace("'a' 'b'", "'find' 'b'"), ka_strings)
	assert 'find' in k1['bundled:cx-stdlib/re'], '${k1}'
	assert 'bundled:cx-stdlib/strings' !in k1, 'strings\' four defs are all kept (no set): ${k1}'
	// an alias two [?lib]s give two modules
	k2 := ka_keep("[?lib 'cx-stdlib/re' as=str]\n" + ka_prog, ka_mod, ka_strings)
	assert 'replace' in k2['bundled:cx-stdlib/re'] && 'split' in k2['bundled:cx-stdlib/re'], '${k2}'
	// a module that refers names with [only …]: its bare names are any module's
	k3 := ka_keep(ka_prog, ka_mod, "[?lib 'cx-stdlib/re' [only split-limit]]\n" + ka_strings)
	assert 'split-limit' in k3['bundled:cx-stdlib/re'], '${k3}'
	// a [?lib] form the scan does not read: no alias names one module
	k4 := ka_keep(ka_prog, ka_mod.replace("[?lib 'cx-stdlib/re' as=re]", "[?lib 'cx-stdlib/re' as=re lazy=true]"),
		ka_strings)
	assert 'replace' in k4['bundled:cx-stdlib/re'], '${k4}'
	// the def the program calls by its alias is kept as before
	k5 := ka_keep("[?lib './m.cx' as=s]\n[\$s:pat 'aa']", ka_mod, ka_strings)
	assert k5['bundled:cx-stdlib/re'] == ['compile', 'replace'], '${k5}'
	assert k5['bundled:cx-stdlib/strings'] == []string{}, '${k5}'
}

fn test_the_fill_reads_the_texts_the_executable_can_run() {
	mods := {
		'm.cx':                      ka_mod
		'bundled:cx-stdlib/strings': ka_strings
		'bundled:cx-stdlib/re':      ka_re
		'whole.cx':                  "[?def a scope=public () [\$re-escape 'x']]"
	}
	keep := ka_keep(ka_prog, ka_mod, ka_strings)
	texts := module_fill_texts(mods, keep, {
		'm.cx': ['c']
	})
	assert !texts['bundled:cx-stdlib/re'].contains('\$re-'), texts['bundled:cx-stdlib/re']
	assert texts['bundled:cx-stdlib/strings'].contains('\$str-replace')
	assert texts['bundled:cx-stdlib/strings'].contains('\$str-split-limit')
	assert !texts['bundled:cx-stdlib/strings'].contains('\$str-find')
	assert texts['m.cx'].contains("[?lib 'cx-stdlib/re' as=re]"), 'a top-level form that is no def stays'
	assert !texts['m.cx'].contains('\$re:compile'), texts['m.cx']
	assert texts['whole.cx'] == mods['whole.cx'], 'a module with no kept set is read whole'
	// a const the executable does not evaluate, and a doc form, are not read
	t2 := module_fill_texts({
		'k.cx': "[?const c [\$re-compile 'a']]\n[?const d [\$math-abs 1]]\n[fn-doc f [summary 'calls \$json-parse']]\n[?def f scope=public () 1]\n[?def g scope=public () [\$yaml-parse 'a']]"
	}, {
		'k.cx': ['f']
	}, {
		'k.cx': ['c']
	})
	assert t2['k.cx'].contains('\$math-abs') && !t2['k.cx'].contains('\$re-compile')
		&& !t2['k.cx'].contains('json') && !t2['k.cx'].contains('yaml'), t2['k.cx']
}
