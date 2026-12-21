module code

import cx

// native_rec_int_site_test.v — cx-core-code#341 S3 (the int residue): on the fix build
// (ac154e585) a one-field int step over records the native tier built read 1.80 ms with the
// tier on against 0.57 ms with it off (Linux arm64, c2.out; macOS 1.71 against 0.51). The
// design asks first whether a compiled int field site still misses its shape cache on a
// record from_native answered: each site of `[- $a.x $b.x]` keeps one position (CN.phit,
// one CPathHit built: pmiss 1) over every read of natively built int records, the shape the
// position names is the records' own, and the answer is the field arithmetic's.

fn nris_rec(keys []string, fts []&NTy) &NTy {
	return &NTy{
		k:    .rec
		keys: keys
		fts:  fts
	}
}

fn nris_paths(n &CN, mut out []&CN) {
	if isnil(n) {
		return
	}
	if n.k == .path {
		out << n
	}
	for k in n.kids {
		nris_paths(k, mut out)
	}
}

fn test_a_compiled_int_field_site_hits_its_cache_on_native_records() {
	it := &NTy{
		k: .i64_
	}
	keys := ['x', 'y', 'z', 'vx', 'vy', 'vz', 'mass']
	t := nris_rec(keys, [it, it, it, it, it, it, it])
	ba := [u64(3), 1, 2, 3, 4, 5, 6]
	bb := [u64(1), 1, 2, 3, 4, 5, 6]
	ni := NIn{}
	a := ni.from_native(u64(voidptr(ba.data)), t)
	b := ni.from_native(u64(voidptr(bb.data)), t)
	p := cx.parse_program('[- \$a.x \$b.x]') or { panic('parse failed: ${err}') }
	mut ds := &Scope{}
	cd := compile_def(['a', 'b'], []ParamSpec{}, p.body, ds)
	assert !isnil(cd) && !isnil(cd.root), 'the step did not compile'
	mut sites := []&CN{}
	nris_paths(cd.root, mut sites)
	assert sites.len == 2, 'the step compiled ${sites.len} path sites, not 2'
	caps_set_all()
	effects_trace_disable()
	mut env := MatchEnv{
		scope: ds
	}
	cap := map[string]cx.Node{}
	g_native_try_off = true
	mut answers := []string{}
	for _ in 0 .. 50 {
		v := run_compiled(cd, ds, &cap, [a, b], mut env) or { cx.mk_string('BAIL') }
		answers << render_canonical(v)
	}
	g_native_try_off = false
	assert answers.all(it == '2'), 'the step answered ${answers[0]}'
	for s in sites {
		h := unsafe { &CPathHit(s.phit) }
		assert !isnil(h), 'a compiled int field site kept no position over native records (CN.phit nil, pmiss ${s.pmiss})'
		assert voidptr(h.shape) == voidptr(a.map_shape_or_nil()), 'the site\'s position names another shape'
		assert s.pmiss == 1, 'a compiled int field site rebuilt its position ${s.pmiss} times over 50 runs of one shape (CN.phit missed)'
	}
	assert a.map_is_shaped(), 'a native int record answer is a plain map (cx-core-code#341)'
	assert voidptr(a.map_shape_or_nil()) == voidptr(b.map_shape_or_nil())
}
