module code

// module_def_compile_heat_test.v — https://github.com/cx-home/cx-core-code/issues/368
// piece P1 (design-core368a C1, addendum 4): a lazy module def's compiled form
// is built when the def is hot, not when it is first forced. A forced def
// carried its compiled form at once — 18.6 KB of the 33 KB a connector def held,
// ~5.8 MB of a connector walk's live set — and ~180 of the 312 defs the walk
// forces run once (connector:open). The form is now built at the def's 64th
// read through Closure.compiled (module_def_heat; CX_DEF_HEAT moves it).
// Driven through a payload module (a built executable's own module loads as a
// bundled text does: heads-only, defs lazy), each def a body of the size and
// shape of a connector helper.
//   a — 300 defs, each called once: no def carries a compiled form, and the
//       live bytes they hold after two collections are at most 16 KB a def
//   b — one def called 5,000 times: it has its compiled form, and every call
//       answers the same value, before the heat line and after it
//   c — a def called once less than the heat line has no compiled form; its
//       next call builds it
import cx
import os

const mh_defs = 300

// mh_heat — the heat line the design rules (addendum 4: call 64)
const mh_heat = 64

// mh_def — a def body with lets, arithmetic, a comparison and a branch, a
// string build and a map member read: the walker's forms a helper's body holds
// (not a 3-argument $map-get: its walker and compiled answers differ, #388)
fn mh_def(i int) string {
	return '[?def f${i} scope=public pure (\$x \$m)
  [?let [= \$a [+ \$x ${i}]]
        [= \$b [* \$a 2]]
        [= \$c [- \$b \$x]]
        [= \$k [?str "k{\$a}"]]
        [= \$v \$m.n]
    [?if [> \$c 10]
      [then [+ \$c [+ \$a \$v]]]
      [else [* \$c [- \$b \$v]]]]]]'
}

fn mh_module() string {
	mut s := ['[; heat ]']
	for i in 0 .. mh_defs {
		s << mh_def(i)
	}
	return s.join('\n') + '\n'
}

fn mh_payload() fn () {
	set_bundled_modules({
		'h.cx': mh_module()
	})
	return fn () {
		set_bundled_modules(map[string]string{})
		set_program_dir('')
	}
}

fn mh_eval(src string) !(cx.Node, MatchEnv) {
	prog := cx.parse_program(src) or { return error('parse: ${err}') }
	mut env := new_env()
	out := eval(prog.body, mut env)!
	return out, env
}

// mh_closure — def NAME's closure in the payload module's scope in ENV
fn mh_closure(env MatchEnv, name string) Closure {
	mut st := env.state
	mod := st.module_get_from('./h.cx', '') or { panic('the payload module is not in the table') }
	sc := st.module_scope_get(module_scope_key(mod)) or { panic('no module scope') }
	c := closure_at(unsafe { &sc.closures }, name)
	assert !isnil(c), '${name} is not in the module scope'
	assert !isnil(c.lazy), '${name} is built lazily'
	return *c
}

// mh_lazy — the LazyDef of def NAME of the payload module in ENV
fn mh_lazy(env MatchEnv, name string) &LazyDef {
	return mh_closure(env, name).lazy
}

// mh_has_form — the def's compiled form is built (the forced closure's, or the
// one published at its heat); a def outside the subset answers false
fn mh_has_form(l &LazyDef) bool {
	f := C.atomic_load_ptr(unsafe { voidptr(&l.forced) })
	if f != unsafe { nil } && !isnil(unsafe { &Closure(f) }.compiled_) {
		return true
	}
	p := C.atomic_load_ptr(unsafe { voidptr(&l.compiled) })
	return p != unsafe { nil } && p != voidptr(lazy_def_no_compile)
}

fn mh_live() u64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return u64(u.heap_size - u.free_bytes)
}

fn mh_skip() bool {
	return os.getenv('CX_LAZY_MODULE_DEFS') == '0' || os.getenv('CX_COMPILED_DEFS') == '0'
		|| os.getenv('CX_DEF_HEAT') != ''
}

fn test_a_defs_called_once_carry_no_compiled_form() {
	if mh_skip() {
		return
	}
	restore := mh_payload()
	defer {
		restore()
	}
	caps_set_all()
	// load, and call f0 once, so the module, its scope and the walker's
	// first-call state exist before the baseline
	_, env0 := mh_eval("[?lib './h.cx' as=h]\n[\$h:f0 1 {n: 2}]") or { panic('eval: ${err}') }
	_ = env0
	mut calls := ["[?lib './h.cx' as=h]"]
	for i in 1 .. mh_defs {
		calls << '[\$h:f${i} ${i} {n: 2}]'
	}
	prog := cx.parse_program(calls.join('\n')) or { panic('parse: ${err}') }
	mut env := new_env()
	before := mh_live()
	eval(prog.body, mut env) or { panic('eval: ${err}') }
	after := mh_live()
	per_def := if after > before { (after - before) / u64(mh_defs - 1) } else { u64(0) }
	mut formed := 0
	for i in 1 .. mh_defs {
		if mh_has_form(mh_lazy(env, 'f${i}')) {
			formed++
		}
	}
	green := formed == 0 && per_def <= 16 * 1024
	eprintln('MH ROW a ${if green { 'GREEN' } else { 'RED' }} want no compiled form and <= 16384 B a def after one call each, got ${formed} of ${mh_defs - 1} formed, ${per_def} B a def (live ${before} -> ${after})')
	assert formed == 0, '${formed} defs called once carry a compiled form'
	assert per_def <= 16 * 1024, '${per_def} B a def held after one call each'
}

fn test_b_a_hot_def_compiles_and_answers_the_same() {
	if mh_skip() {
		return
	}
	restore := mh_payload()
	defer {
		restore()
	}
	caps_set_all()
	src := "[?lib './h.cx' as=h]\n[?let [= \$m {n: 5}] [?to-array [?for [in \$i [\$range 1 5000]] [yield [\$h:f7 [% \$i 9] \$m]]]]]"
	out, env := mh_eval(src) or { panic('eval: ${err}') }
	l := mh_lazy(env, 'f7')
	// the walker's answer for each argument, from a program def of the same text
	ref_src := mh_def(7).replace('scope=public ', '') +
		"\n[?let [= \$m {n: 5}] [?to-array [?for [in \$i [\$range 1 5000]] [yield [\$f7 [% \$i 9] \$m]]]]]"
	ref, _ := mh_eval(ref_src) or { panic('eval ref: ${err}') }
	same := render_canonical(out) == render_canonical(ref)
	if !same {
		oi := if out.is_element() { out.element().items } else { []cx.Node{} }
		ri := if ref.is_element() { ref.element().items } else { []cx.Node{} }
		for i in 0 .. oi.len {
			if i >= ri.len || render_canonical(oi[i]) != render_canonical(ri[i]) {
				eprintln('MH ROW b first difference at call ${i + 1} of ${oi.len} (${ri.len}): got ${render_canonical(oi[i])}, want ${if i < ri.len { render_canonical(ri[i]) } else { '-' }}')
				break
			}
		}
		if oi.len == 0 {
			eprintln('MH ROW b got ${render_canonical(out).limit(300)} want ${render_canonical(ref).limit(300)}')
		}
	}
	formed := mh_has_form(l)
	green := formed && same
	eprintln('MH ROW b ${if green { 'GREEN' } else { 'RED' }} want f7 compiled after 5,000 calls and every answer equal to the program def\'s, got formed=${formed} same=${same}')
	assert formed, 'a def called 5,000 times has no compiled form'
	assert same, 'the hot def answered differently from the same def in the program'
}

fn test_c_the_form_is_built_at_the_heat_line() {
	if mh_skip() {
		return
	}
	restore := mh_payload()
	defer {
		restore()
	}
	caps_set_all()
	_, env := mh_eval("[?lib './h.cx' as=h]\n[\$h:f3 1 {n: 1}]") or { panic('eval: ${err}') }
	l := mh_lazy(env, 'f3')
	once := mh_has_form(l)
	// the def's reads of its compiled form are its heat: a call reads it at
	// least once, so mh_heat more reads cross the line whatever one call takes
	c := mh_closure(env, 'f3')
	mut first := -1
	for i in 0 .. mh_heat {
		if !isnil(c.compiled()) && first < 0 {
			first = i + 1
		}
	}
	hot := mh_has_form(l)
	green := !once && hot
	eprintln('MH ROW c ${if green { 'GREEN' } else { 'RED' }} want no form after one call and a form within ${mh_heat} more reads, got once=${once} hot=${hot} (first answered at read ${first})')
	assert !once, 'a def called once carries a compiled form'
	assert hot, 'a def read ${mh_heat} more times has no compiled form'
}
