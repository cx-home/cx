module code

import cx

// frame_of_map_test.v — cx-home/cx-core-code#399 (P1b, DESIGN-399): the
// modules outside `code` (cx-platform-xap, cx-platform-net) build a root frame
// from a bindings map. They do it through frame_of_map / frame_child_of_map,
// not a `Frame{ locals: … }` literal, so the frame's map storage can move
// behind a pointer without touching them.

fn test_frame_of_map_binds_every_name_of_the_map() {
	mut m := map[string]cx.Node{}
	m['a'] = cx.mk_int(1)
	m['b'] = cx.mk_int(2)
	env := MatchEnv{
		frame: frame_of_map(m)
	}
	a := env.bind_get('a') or { panic('a not bound') }
	b := env.bind_get('b') or { panic('b not bound') }
	assert a.str() == cx.mk_int(1).str()
	assert b.str() == cx.mk_int(2).str()
	assert env.bind_count() == 2
}

fn test_frame_child_of_map_writes_land_in_the_child() {
	mut m := map[string]cx.Node{}
	m['a'] = cx.mk_int(1)
	mut env := MatchEnv{
		frame: frame_child_of_map(m)
	}
	env.bind_set('a', cx.mk_int(9))
	a := env.bind_get('a') or { panic('a not bound') }
	assert a.str() == cx.mk_int(9).str()
	// the template's map is untouched
	assert m['a'].str() == cx.mk_int(1).str()
	assert env.frame.parent != unsafe { nil }
}
