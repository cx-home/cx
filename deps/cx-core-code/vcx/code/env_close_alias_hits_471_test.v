module code

import cx

// env_close_alias_hits_471_test.v — https://github.com/cx-home/cx-core-code/issues/471
// (the keeper's read of the branch). An import alias keeps the members it has
// resolved (ScopeAlias.hits), each a pointer to a closure of the imported module.
// close() is there so that a stale word into a closed env reaches a few empty maps
// (env_close.v): scope_scrub emptied the scope's closures and bindings and left its
// aliases, so such a word reached other modules' closures through the hits.

const ecah_mid = "[?lib 'cx-stdlib/strings' as=s]
[?def shout scope=public (\$t) [\$s:upper \$t]]
"

// ecah_hits counts the resolved members the aliases of SCOPES hold
fn ecah_hits(scopes []&Scope) int {
	mut n := 0
	for sc in scopes {
		for _, a in sc.aliases {
			for h in a.hits {
				if !isnil(h) {
					n++
				}
			}
		}
	}
	return n
}

fn test_a_closed_env_holds_no_resolved_member() {
	caps_set_all()
	set_bundled_modules({
		'mid.cx': ecah_mid
	})
	defer {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
	src := "[?lib './mid.cx' as=m]\n[?lib 'cx-stdlib/strings' as=s]\n[?for [in \$i [\$range 1 3]] [yield [\$s:lower [\$m:shout 'ab']]]]"
	prog := cx.parse_program(src) or { panic('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env) or { panic('eval: ${err}') }
	assert render_canonical(out).contains('ab')
	root := [env.scope]
	mut mods := []&Scope{}
	for _, sc in env.state.module_table.module_scopes {
		mods << sc
	}
	r0, m0 := ecah_hits(root), ecah_hits(mods)
	println('471 close: before it the root scope holds ${r0} resolved members, the module scopes ${m0}')
	assert r0 > 0, 'the program resolved no member through its alias: the test reads nothing'
	assert m0 > 0, 'the module resolved no member through its alias: the test reads nothing'
	assert env.close()
	r1, m1 := ecah_hits(root), ecah_hits(mods)
	println('471 close: after it the root scope holds ${r1}, the module scopes ${m1}')
	assert r1 == 0
	assert m1 == 0
	for sc in root {
		assert sc.aliases.len == 0
	}
	for sc in mods {
		assert sc.aliases.len == 0
	}
}
