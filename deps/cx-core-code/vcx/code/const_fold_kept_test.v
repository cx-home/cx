module code

import cx

// const_fold_kept_test.v — cx-home/cx-core-code#439: a const value kept beside
// a cached image (const_fold_pure_x with cx_ok) over a sibling def whose
// parameters are typed (`$a::string`): the `::type` suffix is the parameter's
// type, not a module prefix, so the const is kept (connector's
// c--adapter-table reaches c--grandchildren ($el $a::string $b::string)); a
// const over an impure sibling stays refused.

const cfk_mod = "[?def twice scope=private pure [returns string] (\$a::string \$n::int) [\$a]]
[?def loud scope=private impure () [\$now]]
[?const typed-over [\$twice 'x' 2]]
[?const from-loud [\$loud]]
"

fn test_a_kept_const_over_a_def_with_typed_parameters_is_kept() {
	set_bundled_modules({
		'k.cx': cfk_mod
	})
	defer {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
	caps_set_all()
	prog := cx.parse_program("[?lib './k.cx' as=k]\n1") or { panic('parse: ${err}') }
	mut env := new_env()
	eval(prog.body, mut env) or { panic('eval: ${err}') }
	mut st := env.state
	mod := st.module_get_from('./k.cx', '') or { panic('the module is not in the table') }
	bases := module_const_body_bases(mod)
	mut kept := map[string]bool{}
	for cname in mod.const_order {
		cst := mod.consts[cname] or { continue }
		cbody := module_const_body_parse(cst, bases) or { panic('const ${cname}: ${err}') }
		kept[cname] = const_fold_pure_x(mod, cst, cbody, kept, true)
	}
	println('const_fold kept: ${kept}')
	assert kept['typed-over'], 'a const over a def with typed parameters is kept: ${kept}'
	assert !kept['from-loud'], 'a const over an impure def is not: ${kept}'
}
