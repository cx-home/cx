module code

import cx

// module_scope_reserve_test.v — cx-private#2052: a module scope's closures
// table, and the heads and consts a module's image decodes to (a built
// executable's load), are made at the module's count, once.
// Each was grown from 8 slots by doubling, and the collector does not free a
// store abandoned at its realloc: a built fasta (its own module, cx-stdlib/env
// and cx-stdlib/strings: 162 defs) allocated 118 KB for closures tables that
// hold 38 KB — seven 16 KB pages of a program whose whole peak is graded
// against Go's (peak 1.13 of Go, bar 1.05), since no collection runs before a
// small program's first output. Needs V's map.reserve to size the store
// (cx-home/v native-fable-g/map-reserve); the test reads the store's size the
// way V's own map_empty_lazy_test does, through the map's layout.

struct MsrDenseLayout {
	key_bytes   int
	value_bytes int
mut:
	cap         int
	len         int
	deletes     u32
	all_deleted &u8 = unsafe { nil }
	keys        &u8 = unsafe { nil }
	values      &u8 = unsafe { nil }
}

struct MsrMapLayout {
	key_bytes   int
	value_bytes int
mut:
	even_index      u32
	cached_hashbits u8
	shift           u8
	key_values      MsrDenseLayout
}

// a map passed by value is its header: the store it names is the caller's
fn msr_closures_cap(m map[string]&Closure) int {
	return unsafe { &MsrMapLayout(&m) }.key_values.cap
}

fn msr_heads_cap(m map[string]&DefHead) int {
	return unsafe { &MsrMapLayout(&m) }.key_values.cap
}

fn msr_consts_cap(m map[string]cx.ConstNode) int {
	return unsafe { &MsrMapLayout(&m) }.key_values.cap
}

fn msr_want(n int) int {
	return if n > 8 { n } else { 8 }
}

fn msr_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

fn msr_check(prefix string, a ScopeAlias, mut seen map[string]bool) {
	if a.mod.name in seen {
		return
	}
	seen[a.mod.name] = true
	n := a.mod.def_names().len
	if n > 0 && a.scope.closures.len == n {
		got := msr_closures_cap(a.scope.closures)
		assert got == msr_want(n), '`${a.mod.name}` (as ${prefix}): its scope holds ${n} defs in a store of ${got} slots — made at the count, it holds ${msr_want(n)}'
	}
	for sub_prefix, sub in a.scope.aliases {
		msr_check(sub_prefix, sub, mut seen)
	}
}

fn test_a_module_scope_is_made_at_the_def_count() {
	out, env := msr_eval("[?lib 'cx-stdlib/strings' as=str]\n[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/math' as=m]\n[\$str:upper 'ab']") or {
		panic('eval: ${err}')
	}
	assert (node_text_or_scalar(out) or { '' }) == 'AB', 'a reserved scope reads as before'
	mut seen := map[string]bool{}
	mut big := 0
	for prefix, a in env.scope.aliases {
		if a.mod.def_names().len > 8 {
			big++
		}
		msr_check(prefix, a, mut seen)
	}
	assert seen.len >= 3 && big >= 1, 'the three modules were read (${seen.len}), one of them with more than 8 defs (${big})'
}

fn test_heads_decoded_from_an_image_are_made_at_the_def_count() {
	// a built executable's load: the heads come from the module's image, which states the count
	for name in ['cx-stdlib/strings', 'cx-stdlib/env', 'cx-stdlib/math'] {
		src := bundled_stdlib_source(name) or { panic('no source of ${name}') }
		img := module_heads_image(name, src)
		assert img.len > 0, '${name}: the text gives an image'
		h := module_heads_from_image(name, src, module_source_digest(src), img) or {
			panic('${name}: the image decodes: ${err}')
		}
		n := h.heads.len
		got := msr_heads_cap(h.heads)
		assert n == 0 || got == msr_want(n), '`${name}`: its ${n} heads decode into a store of ${got} slots — made at the count, it holds ${msr_want(n)}'
		if h.consts.len > 8 {
			cgot := msr_consts_cap(h.consts)
			assert cgot == h.consts.len, '`${name}`: its ${h.consts.len} consts decode into a store of ${cgot} slots'
		}
	}
}
