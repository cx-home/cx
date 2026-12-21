module code

import cx

// frame_small_test.v — cx-home/cx-core-code#399 (P1 frame-small, DESIGN-399):
// a child frame — a [?let] body, a [?for] item, a [?match] arm — binds one to
// three names, and each one was a 496 B Frame, 320 B of it the eight inline
// binding slots. A served bus publish made about a hundred of them.

const frame_small_n = 1000

fn test_a_child_frame_binding_one_name_allocates_at_most_240_bytes() {
	mut env := MatchEnv{
		frame: &Frame{}
	}
	env.bind_set('outer', cx.mk_int(1))
	v := cx.mk_int(7)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. frame_small_n {
		mut c := env.clone_frame_sharing_closures()
		c.bind_set('x', v)
		n += c.frame.n
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == frame_small_n
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / frame_small_n
	assert per <= 240, 'a one-name child frame allocated ${per} B (bar 240 B)'
}

fn test_a_match_arm_frame_allocates_at_most_240_bytes() {
	mut env := MatchEnv{
		frame: &Frame{}
	}
	v := cx.mk_int(7)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. frame_small_n {
		mut c := env.clone_sharing_closures()
		c.bind_set('a', v)
		c.bind_set('b', v)
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / frame_small_n
	assert per <= 240, 'a two-name arm frame allocated ${per} B (bar 240 B)'
}

fn frame_small_name(i int) string {
	return 'n${i}'
}

// Every size a frame takes — the head slots, the extension, the promoted
// map — binds, reads, rebinds, shadows, deletes, snapshots and resets as before.
fn test_a_frame_of_each_size_binds_reads_deletes_and_resets() {
	for size in [1, 2, 3, 8, 9, 12] {
		mut parent := MatchEnv{
			frame: &Frame{}
		}
		parent.bind_set('n0', cx.mk_int(-1))
		parent.bind_set('only-parent', cx.mk_int(-2))
		mut env := parent.clone_frame_sharing_closures()
		for i in 0 .. size {
			env.bind_set(frame_small_name(i), cx.mk_int(i64(i)))
		}
		for i in 0 .. size {
			got := env.bind_get(frame_small_name(i)) or { panic('size ${size}: n${i} not found') }
			assert got.scalar_value().int_value() == i64(i), 'size ${size}: n${i}'
			p := env.bind_ptr(frame_small_name(i))
			assert p != unsafe { nil }
			assert (*p).scalar_value().int_value() == i64(i)
		}
		// the child shadows n0; the parent still holds its own
		pv := parent.bind_get('n0') or { panic('parent n0') }
		assert pv.scalar_value().int_value() == -1
		op := env.bind_get('only-parent') or { panic('size ${size}: only-parent') }
		assert op.scalar_value().int_value() == -2
		// a rebind writes in place, never a second entry
		env.bind_set(frame_small_name(0), cx.mk_int(100))
		rb := env.bind_get(frame_small_name(0)) or { panic('rebind') }
		assert rb.scalar_value().int_value() == 100
		snap := env.bind_snapshot()
		assert snap.len == size + 1, 'size ${size}: snapshot ${snap.len}'
		sf := env.bind_snapshot_frame()
		sfe := MatchEnv{
			frame: sf
		}
		for i in 1 .. size {
			sv := sfe.bind_get(frame_small_name(i)) or { panic('snapshot frame n${i}') }
			assert sv.scalar_value().int_value() == i64(i)
		}
		// delete the first name: the leaf's binding goes, the parent's n0 shows
		mut f := unsafe { env.frame }
		f.local_delete('n0')
		if size > 1 {
			g1 := env.bind_get('n1') or { panic('size ${size}: n1 after delete') }
			assert g1.scalar_value().int_value() == 1
		}
		after := env.bind_get('n0') or { panic('n0 after delete') }
		assert after.scalar_value().int_value() == -1
		f.reset()
		assert f.n == 0, 'size ${size}: reset left slot bindings'
		if _ := f.local_get(frame_small_name(size - 1)) {
			assert false, 'size ${size}: reset left a map binding'
		}
		// a reset frame binds again from its first slot
		f.local_set('again', cx.mk_int(5))
		ag := f.local_get('again') or { panic('again') }
		assert ag.scalar_value().int_value() == 5
		if _ := f.local_get('n2') {
			assert false, 'a reset frame answered n2'
		}
	}
}

// A [?match] over a value allocates nothing of its own: it built an empty
// sequence element first, and its tail channel default-constructed a
// TailResult (an element and two arrays), on every call (714 B on main).
fn test_a_match_over_a_value_allocates_nothing() {
	prog := cx.parse_program("[?match :ok\n  [case :no 'a']\n  [case :ok 'b']]") or { panic(err) }
	mut env := new_env()
	first := eval(prog.body, mut env) or { panic(err) }
	assert first.str() == cx.mk_string('b').str(), first.str()
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		eval(prog.body, mut env) or { panic(err) }
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per == 0, 'a [?match] over a value allocated ${per} B a call'
}

// A [?let] binding one name: its child frame, its positional list built in one
// block, and no empty err lists (cx-core-code#399).
fn test_a_one_name_let_allocates_at_most_320_bytes_a_call() {
	prog := cx.parse_program('[?let [= \$x :ok] \$x]') or { panic(err) }
	mut env := new_env()
	first := eval(prog.body, mut env) or { panic(err) }
	assert first.str() == ':ok' || first.str().contains('ok'), first.str()
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		eval(prog.body, mut env) or { panic(err) }
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per <= 320, 'a one-name [?let] allocated ${per} B a call (bar 320 B)'
}

// [?else EXPR DEFAULT] over an EXPR that answers allocates nothing of its own:
// it read its two positional slots through a list built every call
// (cx-core-code#399).
fn test_an_else_over_a_present_value_allocates_nothing() {
	prog := cx.parse_program("[?else :ok 'd']") or { panic(err) }
	mut env := new_env()
	first := eval(prog.body, mut env) or { panic(err) }
	assert first.str().contains('ok'), first.str()
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		eval(prog.body, mut env) or { panic(err) }
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per == 0, 'an [?else] over a present value allocated ${per} B a call'
	dprog := cx.parse_program("[?else [\$first []] 'd']") or { panic(err) }
	d := eval(dprog.body, mut env) or { panic(err) }
	assert d.str().contains('d'), d.str()
}

// [= a b] / [!= a b] over two strings answer without the two-operand array the
// operator path took (cx-core-code#399), and answer as before: equal, unequal,
// an absent operand, an err operand.
fn test_a_string_equality_allocates_at_most_16_bytes_a_call() {
	mut env := new_env()
	for src, want in {
		"[= 'a' 'b']":      'false'
		"[= 'a' 'a']":      'true'
		"[!= 'a' 'b']":     'true'
		'[= () ()]':        'true'
		"[= () 'a']":       'false'
		"[!= () 'a']":      'false'
	} {
		p := cx.parse_program(src) or { panic(err) }
		got := eval(p.body, mut env) or { panic(err) }
		assert got.str().contains(want), '${src} answered ${got.str()}, want ${want}'
	}
	prog := cx.parse_program("[= 'alpha' 'beta']") or { panic(err) }
	eval(prog.body, mut env) or { panic(err) }
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		eval(prog.body, mut env) or { panic(err) }
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per <= 16, 'a string [=] allocated ${per} B a call (bar 16 B)'
}

// P1b (cx-core-code#399): the frame's promoted map is behind a pointer, made on
// its ninth binding — the inline V map header was ~112 B of every child frame,
// and almost no child frame binds nine names.
fn test_a_child_frame_binding_one_name_allocates_at_most_128_bytes() {
	mut env := MatchEnv{
		frame: &Frame{}
	}
	env.bind_set('outer', cx.mk_int(1))
	v := cx.mk_int(7)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. frame_small_n {
		mut c := env.clone_frame_sharing_closures()
		c.bind_set('x', v)
		n += c.frame.n
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == frame_small_n
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / frame_small_n
	assert per <= 128, 'a one-name child frame allocated ${per} B (bar 128 B, P1b)'
}

// a frame that binds nine names still promotes into its map, and reads all nine
fn test_a_frame_with_nine_names_promotes_and_reads_them() {
	mut env := MatchEnv{
		frame: &Frame{}
	}
	mut c := env.clone_frame_sharing_closures()
	for i in 0 .. 9 {
		c.bind_set('n${i}', cx.mk_int(i))
	}
	assert c.frame.has_map()
	for i in 0 .. 9 {
		got := c.bind_get('n${i}') or { panic('n${i} not bound') }
		assert got.str() == cx.mk_int(i).str()
	}
	c.frame.reset()
	assert !c.frame.has_map() && c.frame.n == 0
}

// A [?match] whose first arm is a structural miss ([err] over a non-err) and
// whose second binds the value — the kit's commonest shape (214 [case [err]
// arms in connector.cx): the bind list the structural fast path fills was a
// fresh 4-slot array (160 B) for every arm TRIED, hit or miss; it is now one
// list per [?match], allocated on the first bind (cx-core-code#399).
fn test_a_match_err_or_bind_allocates_at_most_one_frame_a_call() {
	prog := cx.parse_program("[?match :ok\n  [case [err] 'e']\n  [case \$v \$v]]") or {
		panic(err)
	}
	mut env := new_env()
	first := eval(prog.body, mut env) or { panic(err) }
	assert first.str().contains('ok'), first.str()
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		eval(prog.body, mut env) or { panic(err) }
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	per := (after - before) / usize(n)
	assert per <= 176, 'a two-arm err-or-bind [?match] allocated ${per} B a call (bar 176 B: one arm frame and one bind list)'
}

// cx-core-code#399 P4 (DESIGN-399): the promoted map, the err watch and slots 2.. sit
// behind one cold pointer, so a one-name child frame is 112 B (n + two slots + ext +
// parent + scope), and a three-name one pays a 112 B FrameExt (two slots + more + map
// + watch), not the 240 B six-slot one: 368 -> 224 B.
fn frame_small_bytes_binding(names []string) usize {
	mut env := MatchEnv{
		frame: &Frame{}
	}
	env.bind_set('outer', cx.mk_int(1))
	v := cx.mk_int(7)
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	mut n := 0
	for _ in 0 .. frame_small_n {
		mut c := env.clone_frame_sharing_closures()
		for nm in names {
			c.bind_set(nm, v)
		}
		n += c.frame.n
	}
	after := gc_heap_usage().bytes_since_gc
	assert n == frame_small_n * names.len
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	return (after - before) / frame_small_n
}

fn test_a_one_name_child_frame_allocates_at_most_112_bytes() {
	per := frame_small_bytes_binding(['x'])
	assert per <= 112, 'a one-name child frame allocated ${per} B (bar 112 B, P4)'
}

fn test_a_three_name_child_frame_allocates_at_most_224_bytes() {
	per := frame_small_bytes_binding(['x', 'y', 'z'])
	assert per <= 224, 'a three-name child frame allocated ${per} B (bar 224 B, P4)'
}

// every slot of the cold part — 2, 3 in FrameExt, 4 .. 7 in FrameMore — binds, reads,
// rebinds, deletes and resets, and an err watch on a two-name frame works
fn test_a_frame_cold_part_slots_and_watch() {
	mut f := &Frame{}
	for i in 0 .. 8 {
		f.local_set('n${i}', cx.mk_int(i))
	}
	assert f.n == 8
	for i in 0 .. 8 {
		got := f.local_get('n${i}') or { panic('n${i} unbound') }
		assert got.str() == cx.mk_int(i).str()
	}
	f.local_set('n5', cx.mk_int(50))
	g5 := f.local_get('n5') or { panic('n5 unbound') }
	assert g5.str() == cx.mk_int(50).str()
	f.local_delete('n3')
	assert f.n == 7
	assert f.local_get('n3') == none
	g7 := f.local_get('n7') or { panic('n7 unbound after delete') }
	assert g7.str() == cx.mk_int(7).str()
	f.reset()
	assert f.n == 0
	assert f.local_get('n0') == none
	mut w := &Frame{}
	w.local_set('a', cx.mk_int(1))
	w.watch_add('a')
	assert w.watch_len() == 1
	w.note_read('a')
	assert w.watch_len() == 0
}

// cx-core-code#399 P5 (DESIGN-399): a [?let]'s frame is borrowed from the thread's
// FramePool and handed back when its body is done, as a call frame is — a let
// evaluated again and again allocates no frame (112 B a let before).
fn frame_small_let_bytes(src string) usize {
	prog := cx.parse_program(src) or { panic(err) }
	mut env := new_env()
	first := eval(prog.body, mut env) or { panic(err) }
	assert first.str().contains('3'), first.str()
	n := 200
	gc_collect()
	c0 := gc_cycles()
	before := gc_heap_usage().bytes_since_gc
	for _ in 0 .. n {
		eval(prog.body, mut env) or { panic(err) }
	}
	after := gc_heap_usage().bytes_since_gc
	assert gc_cycles() == c0, 'the loop ran a collection: the byte count is not readable'
	return (after - before) / usize(n)
}

fn test_a_let_borrows_its_frame_from_the_pool() {
	one := frame_small_let_bytes("[?let [= \$x 1] [= \$y 2] [+ \$x \$y]]")
	nested := frame_small_let_bytes("[?let [= \$x 1] [?let [= \$y 2] [+ \$x \$y]]]")
	eprintln('frame_small: [?let] ${one} B a call, nested ${nested} B')
	assert one <= 96, 'a two-clause [?let] allocated ${one} B a call (bar 96 B: no frame; 192 before)'
	assert nested <= 128, 'two nested [?let]s allocated ${nested} B a call (bar 128 B: no frames; 336 before)'
}

// a value made inside a pooled let frame keeps what it read after the frame goes back
fn test_a_pooled_let_frame_does_not_leak_into_its_answer() {
	prog := cx.parse_program("[?let [= \$a [?let [= \$x 10] [?fn (\$y) [+ \$x \$y]]]] [= \$b [?let [= \$x 20] 0]] [\$a 1]]") or {
		panic(err)
	}
	mut env := new_env()
	got := eval(prog.body, mut env) or { panic(err) }
	assert got.str().contains('11'), got.str()
}
