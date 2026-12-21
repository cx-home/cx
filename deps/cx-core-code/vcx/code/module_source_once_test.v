module code

// module_source_once_test.v — cx-private#1934 (start-up memory): an imported
// module's text is held once. Loading a module copied its whole text twice
// more: module_parse_key hashed a copy of it (source.bytes()), and the
// module's Scope was published in the module table under the text itself, a
// string key the map clones. n-body's six stdlib imports paid 256 KB of those
// copies at every start, out of the 1.7 MB their load allocates.
import cx

const mso_pad = 1_000_000

const mso_def = '[?def twice scope=public (\$n) [* 2 \$n]]\n'

// mso_module is a module of about a megabyte: one comment, then one def
fn mso_module() string {
	mut sb := []u8{cap: mso_pad + 200}
	sb << '[; '.bytes()
	for sb.len < mso_pad {
		sb << 'padding padding padding padding padding padding padding padding '.bytes()
	}
	sb << ']\n'.bytes()
	sb << mso_def.bytes()
	return sb.bytestr()
}

fn mso_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

// mso_payload registers modules as a built executable's payload does (main.v,
// before the program runs); the answer undoes it
fn mso_payload(modules map[string]string) fn () {
	set_bundled_modules(modules)
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn test_the_parse_key_hashes_the_text_where_it_is() {
	src := mso_module()
	a0 := gc_thread_allocated()
	k := module_parse_key('m.cx', src)
	a1 := gc_thread_allocated()
	assert k.len < 128, 'a key is the name and a digest, got ${k.len} bytes'
	assert k == module_parse_key('m.cx', src), 'the same text keys the same'
	assert k != module_parse_key('m.cx', src + ' '), 'an edited text keys anew'
	assert k != module_parse_key('n.cx', src), 'another name keys anew'
	assert a1 - a0 < 64 * 1024, 'module_parse_key allocated ${a1 - a0} bytes for a ${src.len}-byte text'
}

fn test_the_module_scope_is_not_keyed_by_the_text() {
	src := mso_module()
	restore := mso_payload({
		'big.cx': src
	})
	defer {
		restore()
	}
	caps_set_all()
	out, env := mso_eval("[?lib './big.cx' as=m]\n[\$m:twice 21]") or { panic('eval: ${err}') }
	assert out.int_value() == 42
	mut st := env.state
	assert st.module_table.module_scopes.len > 0, 'the module published its scope'
	for k, _ in st.module_table.module_scopes {
		assert k.len < 1024, 'a module scope is keyed by its ${k.len}-byte text'
	}
}

fn test_two_modules_with_one_text_share_one_scope() {
	restore := mso_payload({
		'a.cx': mso_def
		'b.cx': mso_def
	})
	defer {
		restore()
	}
	caps_set_all()
	out, env := mso_eval("[?lib './a.cx' as=a]\n[?lib './b.cx' as=b]\n[+ [\$a:twice 1] [\$b:twice 2]]") or {
		panic('eval: ${err}')
	}
	assert out.int_value() == 6
	mut st := env.state
	assert st.module_table.module_scopes.len == 1, 'one text, one scope (as when the text was the key)'
}
