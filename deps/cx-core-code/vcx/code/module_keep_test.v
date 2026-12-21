module code

import cx

// module_keep_test.v — cx-private#2052: a built executable's module scope holds
// the defs its program can name, not every def of every module it carries.
// A module scope registered a closure (232 bytes, and a LazyDef of 152 for a
// stub) for each of a module's defs: a built fasta (its own module, cx-stdlib/env,
// cx-stdlib/strings and cx-stdlib/io: 162 defs) registered 162 closures to call
// 16 of them — about 60 KB of a start-up no collection frees before a small
// program's first output (fasta 25M peak 1.046 of Go on box-p, bar 1.05).
// `cx build` now writes, for each carried module, the defs the program's code
// can name (module_kept_defs), and the built executable's scope registers only
// those (ensure_module_scope). The module's heads stay whole.

const mk_mod = '[; a module ]
[module-doc name=m "calls: used, helper, unused, other — every name is in the docs"]
[?lib \'cx-stdlib/strings\' as=str]
[?def used scope=public pure ($x) [$helper $x]]
[fn-doc used "used calls helper; unused is not called"]
[?def helper scope=private pure ($x) [$str:upper $x]]
[?def unused scope=public pure ($x) [$other $x]]
[?def other scope=public pure ($x) $x]
[?def from-const scope=private pure () 3]
[?const k [$from-const]]
[?def is-odd? scope=public pure ($x) [= [% $x 2] 1]]
[# raw prose naming unused and other #]
'

fn test_the_kept_defs_are_those_the_code_names() {
	mods := {
		'm.cx': mk_mod
	}
	keep := module_kept_defs("[?lib './m.cx' as=m]\n[\$m:used 'a']", mods) or {
		panic('a program with no eval entry keeps a set')
	}
	got := keep['m.cx'] or { panic('m.cx has no kept set') }
	// used (the program), helper (used's body), from-const (a const's body),
	// is-odd? (a name of other characters is always kept)
	assert got == ['from-const', 'helper', 'is-odd?', 'used'], '${got}'
}

fn test_a_module_whose_defs_are_all_named_has_no_set() {
	keep := module_kept_defs("[?lib './m.cx' as=m]\n[\$m:used [\$m:unused 'a']]\n[\$m:other 1]", {
		'm.cx': mk_mod
	}) or { panic('no eval entry') }
	assert 'm.cx' !in keep, 'every def is kept: no set is written'
}

fn test_a_program_that_names_an_eval_entry_keeps_every_def() {
	for prog in ["[\$cx:eval '[\$m:used 1]']", "[?eval [quote [\$x]]]", "[\$cx:eval-tree \$t]",
		"[\$cx:render 'x']"] {
		if _ := module_kept_defs(prog, {
			'm.cx': mk_mod
		})
		{
			assert false, '${prog}: a program that can build a call at run time keeps every def'
		}
	}
}

fn test_a_kept_set_travels_in_the_payload_and_back() {
	keep := {
		'bundled:cx-stdlib/env': ['argv', 'exit']
		'm.cx':                  ['used']
	}
	text := module_keep_encode(keep)
	assert module_keep_decode(text) == keep
}

fn test_a_built_executables_scope_registers_its_kept_defs() {
	module_keep_set({
		'bundled:cx-stdlib/env': ['argv', 'exit']
	})
	defer {
		module_keep_set(map[string][]string{})
	}
	prog := cx.parse_program("[?lib 'cx-stdlib/env' as=env]\n[\$env:argv]") or { panic(err) }
	mut env := new_env()
	eval(prog.body, mut env) or { panic('eval: ${err}') }
	a := env.scope.aliases['env'] or { panic('no env alias') }
	n := a.mod.def_names().len
	assert n > 20, 'cx-stdlib/env has ${n} defs'
	assert a.mod.compact, 'cx-stdlib/env loads heads only: this row reads a compact module scope'
	if a.mod.compact {
		assert a.scope.closures.len == 2, 'cx-stdlib/env: ${a.scope.closures.len} closures of ${n} defs registered for a program that names 2'
		assert 'argv' in a.scope.closures && 'exit' in a.scope.closures
	}
}

// cx-home/cx-core-code#268: a top-level comment of the program is no root. A
// word of its prose kept the def of that name (reverse-complement's run.cx:
// "the graded case calls main directly" kept the regex entry `main`); a
// comment calls nothing. A string, and a comment inside a form, still keep
// what they name.
fn test_a_top_level_comment_of_the_program_keeps_no_def() {
	mods := {
		'm.cx': mk_mod
	}
	prog := "[; run — the other entry is unused, which calls other [nested [brackets]] ]\n[?lib './m.cx' as=m]\n# a line naming nothing\n[\$m:used 'a']\n[; unused again ]"
	keep := module_kept_defs(prog, mods) or { panic('a program with no eval entry keeps a set') }
	got := keep['m.cx'] or { panic('m.cx has no kept set') }
	assert got == ['from-const', 'helper', 'is-odd?', 'used'], 'a comment names unused and other, and keeps neither: ${got}'
	inner := module_kept_defs("[?lib './m.cx' as=m]\n[\$m:used [; unused ] 'other']", mods) or {
		panic('no eval entry')
	}
	assert 'm.cx' !in inner, 'a comment inside a form and a string keep what they name: ${inner}'
}
