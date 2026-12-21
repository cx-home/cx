module code

import cx

// closure_lookup_alloc_test.v — cx-home/cx-core-code#225 (group 1): a call's
// closure lookup reads the closure tables in place. lookup_closure missed
// env.closures with an if-guard read before it found a top-level def in
// env.scope.closures — the common case for a def called from a body — and
// every missed read built a heap error value the generated code freed again.

fn test_lookup_closure_answers_as_before() {
	mut sc := &Scope{}
	sc.closures['in-scope'] = &Closure{
		params: ['x']
	}
	mut env := MatchEnv{
		scope: sc
	}
	env.closures['in-env'] = &Closure{
		params: ['a', 'b']
	}
	a := lookup_closure('in-env', env) or { panic('in-env not found') }
	assert a.params == ['a', 'b']
	b := lookup_closure('in-scope', env) or { panic('in-scope not found') }
	assert b.params == ['x']
	if _ := lookup_closure('no-such-def-anywhere', env) {
		assert false, 'an unknown name answered a closure'
	}
	assert builtin_fn_name('count')
	c := lookup_closure('count', env) or { panic('the builtin count not found') }
	assert c.builtin_name == 'count'
	// env.closures wins over the scope's table for the same name
	sc.closures['in-env'] = &Closure{
		params: ['shadowed']
	}
	d := lookup_closure('in-env', env) or { panic('in-env not found') }
	assert d.params == ['a', 'b']
	bare := MatchEnv{}
	if _ := lookup_closure('in-scope', bare) {
		assert false, 'a nil scope answered a closure'
	}
}

fn test_lookup_closure_of_a_scope_def_allocates_nothing() {
	mut sc := &Scope{}
	sc.closures['f'] = &Closure{
		params: ['x']
	}
	env := MatchEnv{
		scope: sc
	}
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. 200_000 {
		cl := lookup_closure('f', env) or { continue }
		n += cl.params.len
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == 200_000
	// the missed env.closures read was an error value per lookup
	assert gc_cycles() == c0, 'lookups allocated enough to run a collection'
	assert after - before < 64 * 1024, 'lookups allocated ${after - before} bytes'
}

// A name read walks the frames: a frame that spilled its locals into a map
// (local_get), then the root scope's bindings (bind_get / bind_peek). A def's
// name misses both — resolve_fn_value asks bind_get before the closures
// tables on every call by name — and a global misses every spilled frame.
fn frames_over_scope() MatchEnv {
	mut sc := &Scope{}
	sc.bindings['g'] = cx.mk_int(7)
	sc.closures['f'] = &Closure{
		params: ['x']
	}
	root := &Frame{
		scope: sc
	}
	mut spilled := &Frame{
		parent: root
	}
	spilled.set_map(&FrameMap{})
	spilled.ext.lmap.m['a'] = cx.mk_int(1)
	spilled.ext.lmap.m['b'] = cx.mk_int(2)
	return MatchEnv{
		frame: spilled
		scope: sc
	}
}

fn test_name_reads_answer_as_before() {
	env := frames_over_scope()
	a := env.bind_get('a') or { panic('a not found') }
	assert a.scalar_value().int_value() == 1
	g := env.bind_get('g') or { panic('g not found') }
	assert g.scalar_value().int_value() == 7
	gp := env.bind_peek('g') or { panic('g not peeked') }
	assert gp.scalar_value().int_value() == 7
	if _ := env.bind_get('f') {
		assert false, 'a def name answered a binding'
	}
	if _ := env.bind_peek('nowhere') {
		assert false, 'an unknown name answered a binding'
	}
}

fn test_name_reads_that_miss_allocate_nothing() {
	env := frames_over_scope()
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := i64(0)
	for _ in 0 .. 100_000 {
		if _ := env.bind_get('f') {
			n--
		}
		g := env.bind_get('g') or { continue }
		n += g.scalar_value().int_value()
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == 700_000
	assert gc_cycles() == c0, 'name reads allocated enough to run a collection'
	assert after - before < 64 * 1024, 'name reads allocated ${after - before} bytes'
}
