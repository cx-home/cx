module code

// module_keep_unread_test.v — cx-home/cx-core-code#268: the consts nothing
// reads (const_unread.v). module_kept_defs_unread closes the kept names with
// the consts the training run found without effect as roots only once named:
// the ones no text names are answered apart, and the defs only they name are
// not kept.

const mu_mod = "[?lib 'cx-stdlib/re' as=re]
[?const lower-pat [\$re:compile '[a-z]+']]
[?const first-lower [\$pick [\$re:find-all-text \$lower-pat 'ab cd']]]
[?const digit-pat [\$re:compile '[0-9]+']]
[?const argv-now [\$env:argv]]
[?def pick scope=private pure (\$xs) [\$nth \$xs 1]]
[?def stamp scope=private pure () 1]
[?def regexy scope=public pure (\$t) [\$re:find-all-text \$lower-pat \$t]]
[?def digits scope=public pure (\$t) [\$re:find-all-text \$digit-pat \$t]]
[?const noisy [\$stamp]]
"

const mu_prog = "[; run — digits; regexy is the other entry ]\n[?lib './m.cx' as=m]\n[\$m:digits 'a1']"

fn test_a_pure_const_no_text_names_is_unread() {
	mods := {
		'm.cx': mu_mod
	}
	pure := {
		'm.cx': ['lower-pat', 'first-lower', 'digit-pat']
	}
	keep, unread := module_kept_defs_unread(mu_prog, mods, pure) or { panic('no eval entry') }
	// digit-pat is named by the kept def digits; lower-pat only by regexy (not
	// kept) and first-lower (unread); argv-now and noisy are not pure: roots
	assert unread == {
		'm.cx': ['first-lower', 'lower-pat']
	}, '${unread}'
	// pick is named only by the unread first-lower: not kept; stamp by noisy
	assert keep['m.cx'] == ['digits', 'stamp'], '${keep}'
}

fn test_with_no_pure_const_every_const_is_a_root() {
	mods := {
		'm.cx': mu_mod
	}
	keep, unread := module_kept_defs_unread(mu_prog, mods, map[string][]string{}) or {
		panic('no eval entry')
	}
	assert unread.len == 0, '${unread}'
	assert keep['m.cx'] == ['digits', 'pick', 'stamp'], '${keep}'
	same := module_kept_defs(mu_prog, mods) or { panic('no eval entry') }
	assert same == keep
}

fn test_a_pure_const_a_read_const_or_the_program_names_is_read() {
	mods := {
		'm.cx': mu_mod
	}
	pure := {
		'm.cx': ['lower-pat', 'first-lower', 'digit-pat']
	}
	// the program names first-lower: it is read, and lower-pat through it
	keep, unread := module_kept_defs_unread(mu_prog + "\n\$m:first-lower", mods, pure) or {
		panic('no eval entry')
	}
	assert unread.len == 0, '${unread}'
	assert keep['m.cx'] == ['digits', 'pick', 'stamp'], '${keep}'
	// a name the training run did not clear is never unread
	_, u2 := module_kept_defs_unread(mu_prog, mods, {
		'm.cx': ['argv-now', 'nosuch']
	}) or { panic('no eval entry') }
	assert u2 == {
		'm.cx': ['argv-now']
	}, 'a const the list names and no text does: ${u2}'
}

fn test_the_training_list_decodes() {
	got := const_unread_decode('bundled:x\x01a\nm.cx\x01b\nm.cx\x01c\nm.cx\x01b\n\nbad line\n')
	assert got == {
		'bundled:x': ['a']
		'm.cx':      ['b', 'c']
	}, '${got}'
}

// a program with a quote between its top-level forms is a root whole: a bare
// string there may hold a `[;` that opens no comment
fn test_a_program_with_a_bare_string_is_a_root_whole() {
	prog := "[?lib './m.cx' as=m]\n'a [; ' [\$m:digits 'a1'] ' ] regexy'"
	assert keep_program_roots(prog) == prog
	plain := "[; regexy ]\n[?lib './m.cx' as=m]\n# it's a line\n[\$m:digits 'a1']\n\$m:stamp [; pick ]"
	roots := keep_program_roots(plain)
	assert !roots.contains('regexy') && !roots.contains('pick'), roots
	assert roots.contains("# it's a line") && roots.contains('\$m:stamp') && roots.contains("[\$m:digits 'a1']"), roots
}
