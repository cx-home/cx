module code

import cx

// module_heads_kept_test.v — cx-home/cx-core-code#268: a built executable's
// load makes a head for the defs its module scope registers, and leaves the
// others in the module image.
//
// The keep set (module_keep.v) names the defs of each carried module a built
// program can name, and ensure_module_scope registers those and no other — but
// the load still made a DefHead (152 bytes and a table slot) for EVERY def of
// every carried module: n-body carries 309 defs in six modules and names a
// few; lldb on an n-body executable read 46,968 bytes in 309 heads from
// module_heads_from_image, 47 KB of the 347 KB it allocates after its main
// (regex-redux: 178 heads, 27 KB). The module's declarations still read whole:
// def_names, has_def, def_head, def_full and module_def_scope answer for a def
// left in the image what they answered when its head was decoded.

const mhk_n = 40

// mhk_module: `twice` (the def the program names), `helper` (named by twice),
// mhk_n defs nothing names, and a def with effects (not lazy: the module scope
// builds it eagerly, kept or not)
fn mhk_module() string {
	mut sb := []u8{cap: 4096}
	sb << '[; a carried module ]\n'.bytes()
	for i in 0 .. mhk_n {
		sb << '[?def unnamed${i} scope=public (\$n) [+ ${i} \$n]]\n'.bytes()
	}
	sb << '[?def helper (\$n) [* 2 \$n]]\n'.bytes()
	sb << '[?def twice scope=public (\$n) [\$helper \$n]]\n'.bytes()
	return sb.bytestr()
}

const mhk_prog = "[?lib './big.cx' as=m]\n[\$m:twice 21]"

// mhk_payload is the modules section a build writes for the program: the
// module's text, its heads image and the keep set
fn mhk_payload(src string) map[string]string {
	img := module_heads_image('big.cx', src)
	assert img.len > 0, 'the text gives an image'
	mut modules := {
		'big.cx': src
	}
	keep := module_kept_defs(mhk_prog, modules) or { panic('the program has a keep set') }
	modules[module_image_prefix + 'big.cx'] = img.bytestr()
	modules[payload_keep_key] = module_keep_encode(keep)
	return modules
}

fn mhk_run(src string) (cx.Node, &Module) {
	prog := cx.parse_program(mhk_prog) or { panic('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env) or { panic('eval: ${err}') }
	mut st := env.state
	for _, m in st.module_table.modules {
		if m.source == src {
			return out, unsafe { m }
		}
	}
	panic('the carried module was not loaded')
}

fn test_a_built_executable_s_load_makes_heads_for_the_defs_it_registers() {
	src := mhk_module()
	set_bundled_modules(mhk_payload(src))
	defer {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
	caps_set_all()
	out, mod := mhk_run(src)
	assert out.int_value() == 42
	assert mod.compact, 'the carried module loaded heads-only'
	assert 'twice' in mod.heads && 'helper' in mod.heads, 'the defs the program names have their heads'
	assert mod.heads.len <= 2, "the load made ${mod.heads.len} heads for a module of ${mhk_n + 2} defs whose scope registers 2: an unnamed def's head stays in the image"
}

fn test_the_module_s_declarations_read_whole() {
	src := mhk_module()
	set_bundled_modules(mhk_payload(src))
	defer {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
	caps_set_all()
	_, mod := mhk_run(src)
	names := mod.def_names()
	assert names.len == mhk_n + 2, 'def_names answers every def (${names.len})'
	for i in 0 .. mhk_n {
		assert names[i] == 'unnamed${i}', 'def_names is in the order of the text (${i}: ${names[i]})'
	}
	assert names[mhk_n] == 'helper' && names[mhk_n + 1] == 'twice'
	for i in [0, 7, mhk_n - 1] {
		dn := 'unnamed${i}'
		text := '[?def ${dn} scope=public (\$n) [+ ${i} \$n]]'
		assert mod.has_def(dn), '${dn}: has_def'
		h := mod.def_head(dn) or { panic('${dn}: def_head') }
		assert h.source == text, '${dn}: the head names its text (${h.source})'
		assert (h.scope or { '' }) == 'public' && h.purity == .pure_ && !h.has_effects
			&& !h.self_forward, '${dn}: the head'
		assert h.start == src.index(text) or { -2 }, '${dn}: the span start'
		assert h.lazy_pending(), '${dn}: a lazy def, its LazyHead in the image'
		lh := h.lazy_head(dn)
		assert lh.params == ['n'], '${dn}: the lazy head decodes (${lh.params})'
		has, scope := module_def_scope(mod, dn)
		assert has && (scope or { '' }) == 'public', '${dn}: module_def_scope'
		d := mod.def_full(dn) or { panic('${dn}: def_full') }
		assert d.name == dn && d.params.len == 1, '${dn}: def_full parses its text'
	}
	assert !mod.has_def('no-such-def') && !mod.has_def('unnamed') && !mod.has_def('unnamed${mhk_n}')
	if _ := mod.def_head('no-such-def') {
		assert false, 'def_head of a name the module does not declare'
	}
	has, _ := module_def_scope(mod, 'no-such-def')
	assert !has
}

// A def the load leaves in the image makes no head on the way: the load read
// every record into a DefHead (152 bytes, a heap value) to learn whether it
// may be left, and dropped it — n-body's 309 heads were still 46,968 bytes at
// every start with 40 of them kept (lldb on an n-body executable of
// native-268o/rec-sites 06adbfc16: 309 x 152 B from module_heads_from_image,
// of the 346 KB it allocates after its main). The load now steps over a
// record it leaves (mi_peek_head) and reads a head only for a def it keeps.
fn test_a_def_left_in_the_image_makes_no_head_at_the_load() {
	src := mhk_module()
	set_bundled_modules(mhk_payload(src))
	defer {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
	caps_set_all()
	_, mod := mhk_run(src)
	img := module_heads_image('big.cx', src)
	// once before the measure: whatever the first load builds once is built
	first := module_heads_from_image(mod.name, src, module_source_digest(src), img) or { panic('the image loads: ${err}') }
	assert first.heads.len == 2, 'the load keeps the two defs the program names (${first.heads.len})'
	a0 := gc_total_allocated()
	h := module_heads_from_image(mod.name, src, module_source_digest(src), img) or { panic('the image loads: ${err}') }
	used := gc_total_allocated() - a0
	println('module_heads_kept: the load of ${mhk_n + 2} defs, 2 kept, allocated ${used} bytes')
	assert h.heads.len == 2
	assert used < u64(mhk_n * 152), 'the load allocated ${used} bytes for a module of ${mhk_n + 2} defs whose scope registers 2 — as much as a DefHead (152 bytes) for each of the ${mhk_n} it leaves: a def left in the image is stepped over, no head made for it'
}
