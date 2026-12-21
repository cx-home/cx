module code

import cx
import os

// module_scope_first_lookup_test.v — slice S4a of https://github.com/cx-home/cx-platform-connector/issues/61
// (DESIGN-61 (5)): the scope of a module with a kept image makes a def's entry at its first lookup.
// Binding a module made a closure, a lazy record and a head for every def of it, and a program
// calls a few of them: 1,785 defs the graded connector run never forced held 0.98 MB.

// sfl_text: a module of N pure defs; d0 calls d1, a builtin's forward stands beside them
fn sfl_text(n int) string {
	mut b := []string{cap: n + 2}
	b << '[?def abs scope=public pure [returns number] (\$x) [\$abs \$x]]'
	b << '[?def d0 scope=public pure [returns number] (\$a::int \$b::int 5) [+ [\$d1 \$a] \$b]]'
	b << '[?def d1 scope=public pure [returns number] (\$a) [* \$a 3]]'
	for i in 2 .. n {
		b << '[?def d${i} scope=${if i % 2 == 0 { 'public' } else { 'private' }} pure [returns string] (\$a::int \$b::int 7)\n  [?let [= \$t [+ \$a ${i}]] [\$concat "row-${i}-" [\$string [* \$t \$b]]]]]'
	}
	return b.join('\n')
}

// sfl_module: module NAME of text SRC as a plain run loads it from its kept image
fn sfl_module(name string, src string) &Module {
	mut m := &Module{
		name:            name
		source:          src
		scope_key:       module_source_digest(src)
		compact:         true
		purity_deferred: true
		heads:           map[string]&DefHead{}
	}
	assert module_image_cache_fill(name, src, m.scope_key, mut m), 'the module is filled from its image'
	m.const_order_file = module_image_cache_path(name, m.scope_key) + '.order'
	return m
}

fn sfl_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-sfl-${tag}-${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	os.setenv('CX_MODULE_CACHE', d, true)
	os.unsetenv('CX_MODULE_IMAGE_CACHE')
	return d
}

fn sfl_live() i64 {
	for _ in 0 .. 3 {
		gc_collect()
	}
	return i64(gc_heap_usage().total_bytes)
}

fn sfl_call(s &Scope, name string, arg i64, mut env MatchEnv) string {
	cl := scope_closure_ptr(s, name)
	assert !isnil(cl), '${name} resolves in its scope'
	r := invoke_closure_l(unsafe { *cl }, [cx.mk_int(arg)], []string{}, mut env) or {
		panic('${name}: ${err}')
	}
	return node_text_or_scalar(r) or { '?' }
}

// sfl_bound_kept: the bytes a program keeps with an N-def image module bound and one def
// called, the mean of 16 programs (a stale word on the stack holds a few KB either way)
fn sfl_bound_kept(n int) i64 {
	name := 'cx-test/sfl-${n}'
	src := sfl_text(n)
	for _ in 0 .. 2 {
		// the image is written, and the process's own tables are made
		mut env := new_env()
		s := ensure_module_scope(sfl_module(name, src), mut env) or { panic(err) }
		sfl_call(s, 'd0', 4, mut env)
	}
	mut mods := []&Module{cap: 16}
	mut envs := []MatchEnv{cap: 16}
	b0 := sfl_live()
	for _ in 0 .. 16 {
		mut env := new_env()
		m := sfl_module(name, src)
		s := ensure_module_scope(m, mut env) or { panic(err) }
		assert sfl_call(s, 'd0', 4, mut env) != ''
		assert s.closures.len == n + 1 && 'd${n - 1}' in s.closures, 'the scope names every def: ${s.closures.len}'
		mods << m
		envs << env
	}
	kept := sfl_live() - b0
	assert mods.len == 16 && envs.len == 16
	return kept / 16
}

// a 1,000-def image module is bound and one def called: at most 96 B stay for each def not
// looked up (552 B before: a closure, a lazy record and a head a def)
fn test_a_def_not_looked_up_keeps_at_most_96_bytes() {
	if lazy_module_defs_off || lazy_commands_off {
		println('skip: CX_LAZY_MODULE_DEFS=0 / CX_LAZY_COMMANDS=0 builds from every head')
		return
	}
	d := sfl_dir('k1000')
	defer {
		os.rmdir_all(d) or {}
	}
	small := sfl_bound_kept(8)
	big := sfl_bound_kept(1000)
	per := (big - small) / 992
	println('image module bound, one def called: ${small} B kept with 8 defs, ${big} B with 1,000: ${per} B for each def not looked up')
	assert per <= 96, '${per} B kept for each def not looked up (bar 96)'
}

// what a lookup answers is what it answered: every def's parameters, specs, purity, forward and
// value; a private def, a builtin's forward, a miss
fn test_an_entry_made_at_its_first_lookup_is_the_entry_made_at_the_load() {
	d := sfl_dir('same')
	defer {
		os.rmdir_all(d) or {}
	}
	src := sfl_text(60)
	mut env := new_env()
	m := sfl_module('cx-test/sfl-60', src)
	s := ensure_module_scope(m, mut env) or { panic(err) }
	for i in 2 .. 60 {
		name := 'd${i}'
		assert name in s.closures
		c := scope_closure_ptr(s, name)
		assert c.params == ['a', 'b'] && c.param_specs.len == 2 && c.returns_type == 'string'
		assert c.builtin_name == '' && voidptr(c.defining_scope) == voidptr(s) && !c.declared_impure
		assert voidptr(scope_closure_ptr(s, name)) == voidptr(c), 'one entry a def'
		assert sfl_call(s, name, 1, mut env) == 'row-${i}-${(1 + i) * 7}'
		h := m.def_head(name) or { panic('no head of ${name}') }
		assert (h.scope or { '' }) == if i % 2 == 0 { 'public' } else { 'private' }
		assert m.has_def(name)
	}
	a := scope_closure_ptr(s, 'abs')
	assert a.builtin_name == 'abs'
	assert 'nope' !in s.closures && isnil(scope_closure_ptr(s, 'nope'))
	mut names := m.def_names()
	names.sort()
	assert names.len == 61 && names[0] == 'abs'
}

fn sfl_racer(s &Scope, names []string, ch chan []voidptr) {
	mut out := []voidptr{cap: names.len}
	for n in names {
		out << voidptr(scope_closure_ptr(s, n))
	}
	ch <- out
}

// threads that look the same defs up at once get one entry a def
fn test_threads_share_one_entry() {
	d := sfl_dir('race')
	defer {
		os.rmdir_all(d) or {}
	}
	mut env := new_env()
	m := sfl_module('cx-test/sfl-race', sfl_text(400))
	s := ensure_module_scope(m, mut env) or { panic(err) }
	names := []string{len: 400, init: 'd${index}'}
	ch := chan []voidptr{cap: 8}
	for _ in 0 .. 8 {
		spawn sfl_racer(s, names, ch)
	}
	first := <-ch
	for _ in 1 .. 8 {
		o := <-ch
		assert o == first
	}
	assert first.all(it != unsafe { nil })
}
