module code

// build_payload_module_test.v — a built program's own modules load as the
// bundled stdlib does (cx-private#1934, lever 12; performance_budget.md §6
// "A built program's own modules load as the stdlib does"). A `cx build`
// executable carries the writer's module files in its payload
// (cx-private#1951); the build's training run loaded every one of them in
// full — each def body parsed at import, the static purity check run at load
// — so an executable loads a payload module heads-only (cx-private#1977),
// with its pure defs built lazily (cx-core-code#145) and each body parsed at
// its place in the file when the def is first called. Before, a payload
// module loaded as a writer's file loads under `cx run`: every DefNode parsed
// and kept, every def built at import — n-body's own module cost 1.9 MB of a
// 10.3 MB start. The same file read from disk still loads in full.
import cx
import os

fn bpm_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

const bpm_module = '[; payload ]\n[?def mul scope=public (\$a \$b)\n  [?let [= \$x 1]\n    [* \$a \$b]]]\n[?def twice scope=public (\$n) [* 2 \$n]]\n'

// bpm_payload stands in for a built executable's payload (main.v registers it
// the same way, before the program runs); the restore undoes the globals it sets
fn bpm_payload(modules map[string]string) fn () {
	set_bundled_modules(modules)
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn test_a_payload_module_loads_heads_only_with_lazy_defs() {
	if os.getenv('CX_LAZY_MODULE_DEFS') == '0' {
		return
	}
	restore := bpm_payload({
		'm.cx': bpm_module
	})
	defer {
		restore()
	}
	caps_set_all()
	out, env := bpm_eval("[?lib './m.cx' as=m]\n[\$m:twice 21]") or { panic('eval: ') }
	assert out.int_value() == 42
	mut st := env.state
	mod := st.module_get_from('./m.cx', '') or {
		panic('the payload module is not in the table')
	}
	assert mod.compact, 'a payload module loads heads-only, as a bundled text does'
	assert mod.purity_deferred, 'its purity check waits for each def (the build ran it at load)'
	assert mod.defs.len == 0 && mod.has_def('mul') && mod.has_def('twice'), 'heads, no DefNodes'
	// the module's Scope is published in the table under the digest of the
	// module's text (ensure_module_scope / module_scope_publish), not on the
	// Module itself
	sc := st.module_scope_get(module_scope_key(mod)) or {
		panic('the payload module has no published scope')
	}
	c := closure_at(unsafe { &sc.closures }, 'mul')
	assert !isnil(c), 'mul is not in the module scope'
	assert !isnil(c.lazy), 'a pure def of a payload module is built lazily'
}

fn test_a_payload_module_refusal_names_the_file_line() {
	if os.getenv('CX_LAZY_MODULE_DEFS') == '0' {
		return
	}
	restore := bpm_payload({
		'm.cx': bpm_module
	})
	defer {
		restore()
	}
	caps_set_all()
	// the body is parsed at its place in the file when the def is first
	// called (cx-private#1812 section 4 holds for a built program): the `[*`
	// on line 4, column 5
	got := eval_code('', "[?lib './m.cx' as=s] [\$s:mul 'x' 2]", 'text') or { err.msg() }
	assert got.contains("at='4:5'"), 'the refusal must carry the module file position 4:5, got: ${got}'
	assert got.contains("module='./m.cx'"), 'the refusal must name the module, got: ${got}'
}

fn test_a_writers_file_on_disk_still_loads_in_full() {
	dir := os.join_path(os.temp_dir(), 'cx_bpm_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	caps_set_all()
	path := os.join_path(dir, 'm.cx')
	os.write_file(path, bpm_module) or { panic(err) }
	out, env := bpm_eval("[?lib '${path}' as=m]\n[\$m:twice 4]") or { panic('eval: ') }
	assert out.int_value() == 8
	mut st := env.state
	mod := st.module_get_from(path, '') or { panic('the file module is not in the table') }
	assert !mod.compact && !mod.purity_deferred, 'a file read from disk loads in full, checked at load, as before'
	assert mod.defs.len == 2, 'its DefNodes are kept'
	sc := st.module_scope_get(module_scope_key(mod)) or {
		panic('the file module has no published scope')
	}
	c := closure_at(unsafe { &sc.closures }, 'mul')
	assert !isnil(c), 'mul is not in the module scope'
	assert isnil(c.lazy), 'its defs are built at import'
}
