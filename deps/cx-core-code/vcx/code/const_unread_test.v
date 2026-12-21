module code

import cx

// const_unread_test.v — cx-home/cx-core-code#268: the consts whose evaluation
// is without effect (const_unread_pure), read on a payload module as the
// --native training run reads them: a compiled pattern (a call of an import's
// pure def, whose head has typed parameters), a const over it through a
// sibling def, a const no def reaches — and the run's arguments, a const over
// those, and a const that reads a sibling def declared impure, which are not.

const cu_mod = "[?lib 'cx-stdlib/re' as=re]
[?lib 'cx-stdlib/env' as=env]
[?const lower-pat [\$re:compile \"[a-z]+\"]]
[?def pick scope=private pure (\$xs::sequence) [\$nth \$xs 1]]
[?const first-lower [\$pick [\$re:find-all-text \$lower-pat 'ab cd']]]
[?const argv-now [\$env:argv]]
[?const argv-count [\$count \$argv-now]]
[?def loud scope=private impure () [\$env:argv]]
[?const from-loud [\$loud]]
[?const plain {a: 1, b: [1, 2]}]
[?def digits scope=public (\$t) [\$re:find-all-text \$lower-pat \$t]]
"

fn cu_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

fn test_the_consts_without_effect_are_told_from_the_rest() {
	set_bundled_modules({
		'm.cx': cu_mod
	})
	defer {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
	caps_set_all()
	_, env := cu_eval("[?lib './m.cx' as=m]\n[\$m:digits 'ab']") or { panic('eval: ${err}') }
	mut st := env.state
	mod := st.module_get_from('./m.cx', '') or { panic('the payload module is not in the table') }
	sc := st.module_scope_get(module_scope_key(mod)) or {
		panic('the payload module has no published scope')
	}
	bases := module_const_body_bases(mod)
	mut pure := map[string]bool{}
	for cname in mod.const_order {
		cst := mod.consts[cname] or { continue }
		cbody := module_const_body_parse(cst, bases) or { panic('const ${cname}: ${err}') }
		pure[cname] = const_unread_pure(mod, sc, cst, cbody, pure)
	}
	println('const_unread: ${pure}')
	for n in ['lower-pat', 'first-lower', 'plain'] {
		assert pure[n], 'const ${n} is evaluated without effect: ${pure}'
	}
	for n in ['argv-now', 'argv-count', 'from-loud'] {
		assert !pure[n], 'const ${n} is not: ${pure}'
	}
}
