module code

// module_alias_lookup_test.v — cx-private#1934: a `[?lib … as=PREFIX]` leaves
// its alias in the importing scope and a `prefix:member` read resolves through
// it; no public member is copied under its qualified name. Before, every
// public def and const of the module — and of every module it imports, under
// that module's own alias — was copied into env.closures and the program
// scope's tables at the [?lib]: 3,121 qualified keys and 1.45 MB of the eval
// thread's start-up at n-body (the allocation census on cx-private#1934).
import cx
import os

fn mal_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

fn mal_text(n cx.Node) string {
	return node_text_or_scalar(n) or { '' }
}

// mal_err_message reads the `message` attribute off an err value.
fn mal_err_message(n cx.Node) string {
	if n.is_element() && n.element_head().name == 'err' {
		for a in n.element().attrs {
			if a.name == 'message' && a.value.is_string() {
				return a.value.string_value()
			}
		}
	}
	return ''
}

fn qualified_keys(m map[string]&Closure, prefix string) []string {
	mut out := []string{}
	for k, _ in m {
		if k.starts_with(prefix + ':') {
			out << k
		}
	}
	return out
}

fn test_a_stdlib_import_leaves_its_alias_and_no_member_copies() {
	out, env := mal_eval("[?lib 'cx-stdlib/strings' as=str]\n[\$str:upper 'ab']") or { panic('eval: ${err}') }
	assert mal_text(out) == 'AB'
	assert 'str' in env.scope.aliases, 'the program scope records the alias'
	assert qualified_keys(env.scope.closures, 'str').len == 0, 'no `str:` member is copied into the program scope: ${qualified_keys(env.scope.closures, 'str')[..3]}'
	assert qualified_keys(env.closures, 'str').len == 0, 'no `str:` member is copied into the env table'
	// the module's own imports are its scope's aliases, not copies either
	a := env.scope.aliases['str'] or { panic('no alias') }
	for sub_prefix, sub in a.scope.aliases {
		assert qualified_keys(a.scope.closures, sub_prefix).len == 0, 'the strings module scope copies no member of its import `${sub_prefix}` (${sub.mod.name})'
	}
}

fn test_a_member_as_a_value_and_a_private_member() {
	// a member passed as a function value is applied in the callee's frame
	out, _ := mal_eval("[?lib 'cx-stdlib/strings' as=str]\n[?def app (\$f \$x) [\$f \$x]]\n[\$app \$str:upper 'ab']") or {
		panic('eval: ${err}')
	}
	assert mal_text(out) == 'AB'
	// a bare name the module does not export refuses as before: CXER0136 is a
	// name-resolution miss, an err VALUE (eval_call_undefined), not an EvalError
	miss, _ := mal_eval("[?lib 'cx-stdlib/strings' as=str]\n[\$str:no-such-member 'ab']") or {
		panic('the absent member raised instead of answering the err value: ${err}')
	}
	assert is_err_value(miss), 'a call of an absent member answered: ${mal_text(miss)}'
	assert err_code_of(miss) == 'cx-err:CXER0136', err_code_of(miss)
	assert mal_err_message(miss).contains('no-such-member'), mal_err_message(miss)
}

const mal_m = "[?const scope=public k 7]\n[?const hidden 1]\n[?def pub scope=public (\$a) [+ \$a \$k]]\n[?def priv (\$a) [+ \$a \$hidden]]\n"
const mal_m2 = "[?lib './m.cx' as=m]\n[?const scope=public c2 [\$m:pub 10]]\n[?def g scope=public () [+ [\$m:pub 0] \$m:k \$c2]]\n[?def h scope=public (\$f) [\$f 1]]\n"

fn test_a_file_module_and_a_module_importing_it() {
	dir := os.join_path(os.temp_dir(), 'cx_mal_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	m := os.join_path(dir, 'm.cx')
	os.write_file(m, mal_m) or { panic(err) }
	m2 := os.join_path(dir, 'm2.cx')
	os.write_file(m2, mal_m2) or { panic(err) }
	// a public def and a public const through the alias
	out, env := mal_eval("[?lib '${m}' as=m]\n[+ [\$m:pub 1] \$m:k]") or { panic('eval: ${err}') }
	assert out.int_value() == 15
	assert qualified_keys(env.scope.closures, 'm').len == 0
	assert !('m:k' in env.scope.bindings), 'the const is read through the alias, not copied'
	// a private def refuses as a visibility error (CXER0216), a private const is unbound
	mal_eval("[?lib '${m}' as=m]\n[\$m:priv 1]") or {
		assert err.msg().contains('CXER0216'), err.msg()
		mal_eval("[?lib '${m}' as=m]\n\$m:hidden") or {
			assert !err.msg().contains('CXER0216'), err.msg()
			return
		}
		panic('a private const answered')
	}
	panic('a private def answered')
}

fn test_a_member_called_explicitly_at_the_top_level_in_a_body_and_in_tail_position() {
	// the explicit-call lanes read the closure table in place
	// (eval_call_dispatch, dispatch_call_l, the tail trampoline): before the
	// alias every member was a copy there; they resolve through the alias now.
	// A file module's def has no builtin twin the fallback chain could answer.
	dir := os.join_path(os.temp_dir(), 'cx_mal3_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	m := os.join_path(dir, 'm.cx')
	os.write_file(m, mal_m) or { panic(err) }
	// top level, a def body's let, a def body's tail call, a lambda's body
	src := "[?lib '${m}' as=m]\n" +
		'[?def twice (\$x) [?let [= \$a [\$m:pub \$x]] [+ \$a \$a]]]\n' +
		'[?def last (\$x) [\$m:pub [+ \$x 1]]]\n' +
		'[?def viafn (\$x) [[?fn (\$y) [\$m:pub \$y]] \$x]]\n' +
		'[+ [\$m:pub 1] [+ [\$twice 1] [+ [\$last 1] [\$viafn 1]]]]'
	out, env := mal_eval(src) or { panic('eval: ${err}') }
	// pub(1) = 8; twice(1) = 16; last(1) = pub(2) = 9; viafn(1) = 8
	assert out.int_value() == 41, mal_text(out)
	assert qualified_keys(env.closures, 'm').len == 0, 'no copy made by the calls'
	assert qualified_keys(env.scope.closures, 'm').len == 0
}

fn test_a_module_body_and_a_const_body_resolve_their_own_imports() {
	dir := os.join_path(os.temp_dir(), 'cx_mal2_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	os.write_file(os.join_path(dir, 'm.cx'), mal_m) or { panic(err) }
	m2 := os.join_path(dir, 'm2.cx')
	os.write_file(m2, mal_m2) or { panic(err) }
	// g: pub(0) + k + c2 = 7 + 7 + 17; the program never imported m itself
	out, env := mal_eval("[?lib '${m2}' as=m2]\n[\$m2:g]") or { panic('eval: ${err}') }
	assert out.int_value() == 31
	// m2's own import is recorded in the importer too: the head's transitive
	// registration (register_module_members, code.md §12.5: a transitive call
	// chain resolves at every depth) stays, as an alias now instead of copies
	assert 'm' in env.scope.aliases, 'the transitive import is recorded in the program scope (§12.5)'
	assert qualified_keys(env.scope.closures, 'm').len == 0
	// m2's def receives a member of m as a value from the program, through m2's alias
	out2, _ := mal_eval("[?lib '${m2}' as=m2]\n[?lib '${os.join_path(dir, 'm.cx')}' as=mm]\n[\$m2:h \$mm:pub]") or {
		panic('eval: ${err}')
	}
	assert out2.int_value() == 8
}

const mal_n = "[?def serve scope=public () 'n-serve']\n"
const mal_m3 = "[?lib './m.cx' as=h]\n[?def g scope=public () [\$h:pub 0]]\n"

fn test_a_transitive_import_never_replaces_the_program_s_own_alias() {
	// test-agent-real's a2a server: the program imports cx-platform/http
	// as=http, then cx-platform/a2a, whose own import is
	// `[?lib 'cx-stdlib/http-client' as=http]`; the transitive registration
	// replaced the program's alias and `$http:serve` refused CXER0136.
	dir := os.join_path(os.temp_dir(), 'cx_mal4_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	os.write_file(os.join_path(dir, 'm.cx'), mal_m) or { panic(err) }
	n := os.join_path(dir, 'n.cx')
	os.write_file(n, mal_n) or { panic(err) }
	m3 := os.join_path(dir, 'm3.cx')
	os.write_file(m3, mal_m3) or { panic(err) }
	// the program's h is n.cx; m3 imports m.cx under the same prefix
	out, _ := mal_eval("[?lib '${n}' as=h]\n[?lib '${m3}' as=m3]\n[\$h:serve]") or {
		panic('eval: ${err}')
	}
	assert mal_text(out) == 'n-serve', 'the program\'s own alias was replaced by a transitive import: ${err_code_of(out)} ${mal_err_message(out)}'
	// m3's body still reads its own h (m.cx): pub(0) = 0 + k = 7
	out2, _ := mal_eval("[?lib '${n}' as=h]\n[?lib '${m3}' as=m3]\n[\$m3:g]") or {
		panic('eval: ${err}')
	}
	assert out2.int_value() == 7, mal_text(out2)
	// a program [?lib] after the module names its own h as well
	out3, _ := mal_eval("[?lib '${m3}' as=m3]\n[?lib '${n}' as=h]\n[\$h:serve]") or {
		panic('eval: ${err}')
	}
	assert mal_text(out3) == 'n-serve', '${err_code_of(out3)} ${mal_err_message(out3)}'
}

fn test_a_member_s_scope_is_read_in_place() {
	// https://github.com/cx-home/cx-private/issues/2052: the alias lookup of an imported member's call
	// (scope_closure_ptr, asked by every host call of native code) read the def's head through def_head — a
	// heap copy on a compacted module — and cut the name's two halves as fresh strings; module_def_scope
	// answers the declared scope in place, for a compacted module and a parsed one alike
	dir := os.join_path(os.temp_dir(), 'cx_mal5_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	m := os.join_path(dir, 'm.cx')
	os.write_file(m, mal_m) or { panic(err) }
	_, env := mal_eval("[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/io' as=io]\n[?lib '${m}' as=m]\n[\$m:pub 1]") or {
		panic('eval: ${err}')
	}
	for prefix, names in {
		'str': ['slice', 'upper', 'no-such-member']
		'io':  ['write-string', 'open', 'no-such-member']
		'm':   ['pub', 'priv', 'no-such-member']
	} {
		a := env.scope.aliases[prefix] or { panic('no alias ${prefix}') }
		for name in names {
			declared, scope := module_def_scope(a.mod, name)
			if h := a.mod.def_head(name) {
				assert declared, '${prefix}:${name} is declared'
				assert (scope or { '<none>' }) == (h.scope or { '<none>' }), '${prefix}:${name}: scope ${scope or {
					'<none>'
				}}, its head says ${h.scope or { '<none>' }}'
			} else {
				assert !declared, '${prefix}:${name} is not declared'
			}
		}
	}
	assert !isnil(scope_closure_ptr(env.scope, 'm:pub')), 'a public member resolves through the alias'
	assert !isnil(scope_closure_ptr(env.scope, 'io:write-string'))
	assert !isnil(scope_closure_ptr(env.scope, 'str:slice'))
	assert isnil(scope_closure_ptr(env.scope, 'm:priv')), 'a private member is not visible to the importer'
	assert isnil(scope_closure_ptr(env.scope, 'm:no-such-member'))
	assert isnil(scope_closure_ptr(env.scope, 'nope:pub'))
	assert isnil(scope_closure_ptr(env.scope, 'm:'))
	assert isnil(scope_closure_ptr(env.scope, ':pub'))
	assert isnil(scope_closure_ptr(unsafe { nil }, 'm:pub'))
	// the name the lookup was asked with is whole after it (its halves were views)
	name := 'm:' + 'pub'
	assert !isnil(scope_closure_ptr(env.scope, name)) && name == 'm:pub'
}
