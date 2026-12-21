module code

import cx

// native_pregive_test.v — https://github.com/cx-home/cx-platform-store/issues/99
// (lever LA, "convert at the binding, once"): a [?let]-bound collection that a
// later 'eff' host site of the same unit takes as an argument — directly, or as
// a field of a record literal — is converted to its walker node ONCE, where it
// is bound (a 'pgive' host site: from_native + NIn.give), so the call's own
// from_native answers it from the given map. w26.cx's
// [$store:put-docs $s $ds {aliases: $as}] converted its 10,000 documents and
// 10,000 alias strings on every call (28 ms of 100 calls at 1M, CX_NHOST_PROF).
// A collection no 'eff' site takes makes no site; the given entry goes with
// the round's arena release; CX_NATIVE_PREGIVE=0 turns the site's work off.

fn npg_strs_ty() &NTy {
	return &NTy{
		k:     .arr
		array: true
		elem:  nty(.str)
	}
}

fn npg_docs_ty() &NTy {
	return &NTy{
		k:     .arr
		array: true
		elem:  nty(.opq)
	}
}

fn npg_rec_ty() &NTy {
	return &NTy{
		k:    .rec
		keys: ['aliases']
		fts:  [npg_strs_ty()]
	}
}

// npg_strs lays N alias strings out in the arena as native code does (a
// header of item count and data address; each string a header of length and
// bytes address) — no given node for any of them
fn npg_strs(mut ni NIn, n int) u64 {
	ap := voidptr(&ni.arena)
	hdr := unsafe { &u64(native_arena_alloc(ap, 16)) }
	d := unsafe { &u64(native_arena_alloc(ap, i64(8 * n))) }
	for i in 0 .. n {
		s := 'orders/${i}'
		sh := unsafe { &u64(native_arena_alloc(ap, 16 + i64(s.len))) }
		unsafe {
			b := &u8(voidptr(sh)) + 16
			vmemcpy(b, s.str, s.len)
			sh[0] = u64(s.len)
			sh[1] = u64(voidptr(b))
			d[i] = u64(voidptr(sh))
		}
	}
	unsafe {
		hdr[0] = u64(n)
		hdr[1] = u64(voidptr(d))
	}
	return u64(voidptr(hdr))
}

// npg_docs: N opaque documents (the run's opaque list) and their array
fn npg_docs(mut ni NIn, n int) u64 {
	ap := voidptr(&ni.arena)
	base := ni.opqs.len
	for i in 0 .. n {
		ni.opqs << cx.mk_string('doc-${i}')
	}
	hdr := unsafe { &u64(native_arena_alloc(ap, 16)) }
	d := unsafe { &u64(native_arena_alloc(ap, i64(8 * n))) }
	for i in 0 .. n {
		unsafe {
			d[i] = u64(base + i)
		}
	}
	unsafe {
		hdr[0] = u64(n)
		hdr[1] = u64(voidptr(d))
	}
	return u64(voidptr(hdr))
}

fn npg_rec(mut ni NIn, field u64) u64 {
	p := unsafe { &u64(native_arena_alloc(voidptr(&ni.arena), 8)) }
	unsafe {
		p[0] = field
	}
	return u64(voidptr(p))
}

fn npg_give(mut hc NHostCtx, v u64, t &NTy) {
	h := &NHost{
		kind: 'pgive'
		tys:  [t]
		rt:   nty(.i64_)
	}
	args := [v]
	mut out := u64(0)
	assert native_host_pgive(mut hc, h, unsafe { &u64(args.data) }, 1, &out) == 0
}

// 1. the hosted call converts nothing for a pre-given collection
fn test_a_pre_given_collection_is_not_converted_inside_the_call() {
	mut ni := &NIn{}
	mut hc := NHostCtx{
		ni: ni
	}
	docs := npg_docs(mut ni, 10000)
	aliases := npg_strs(mut ni, 10000)
	opts := npg_rec(mut ni, aliases)
	// today: the call's from_native converts both arrays and every alias
	a0, s0 := g_native_arr_conv_n, g_native_str_conv_n
	b1 := ni.from_native(docs, npg_docs_ty())
	b2 := ni.from_native(opts, npg_rec_ty())
	assert g_native_arr_conv_n - a0 == 2, 'the call converts the documents and the aliases'
	assert g_native_str_conv_n - s0 == 10000, 'the call copies every alias'
	// the binding's sites: each collection converted once, there
	p0 := g_native_pregive_n
	npg_give(mut hc, docs, npg_docs_ty())
	npg_give(mut hc, aliases, npg_strs_ty())
	assert g_native_pregive_n - p0 == 2
	// the call: nothing converted, the same values
	a1, s1 := g_native_arr_conv_n, g_native_str_conv_n
	c1 := ni.from_native(docs, npg_docs_ty())
	c2 := ni.from_native(opts, npg_rec_ty())
	assert g_native_arr_conv_n == a1, 'a pre-given array is converted inside the call'
	assert g_native_str_conv_n == s1, 'a pre-given array\'s strings are copied inside the call'
	assert nodes_equal(c1, b1)
	assert nodes_equal(c2, b2)
	// a second site of the same value gives nothing again
	npg_give(mut hc, aliases, npg_strs_ty())
	assert g_native_pregive_n - p0 == 2, 'a given collection is not converted twice'
}

// an address the arena does not hold (no release would forget it) is not given
fn test_a_collection_outside_the_arena_is_not_given() {
	mut ni := &NIn{}
	mut hc := NHostCtx{
		ni: ni
	}
	hdr := []u64{len: 2}
	p0 := g_native_pregive_n
	npg_give(mut hc, u64(voidptr(hdr.data)), npg_strs_ty())
	assert g_native_pregive_n == p0
	assert isnil(ni.gv) || ni.gv.count() == 0
}

// the unit: x bound to p (an array of strings), the 'eff' call ARG of x, 1
fn npg_unit(arg &CN, body &CN) &CompiledDef {
	return &CompiledDef{
		nparam: 1
		nslots: 3
		root:   &CN{
			k:     .let_
			slots: [1, 2]
			kids:  [&CN{
				k:    .local
				slot: 0
			}, &CN{
				k:    .call_e
				name: 'npg-put'
				kids: [arg]
			}, body]
		}
	}
}

fn npg_local1() &CN {
	return &CN{
		k:    .local
		slot: 1
	}
}

fn npg_one() &CN {
	return &CN{
		k: .lit
		v: cx.mk_int(1)
	}
}

fn npg_hosts(cd &CompiledDef) (string, []NHost) {
	// the unit is one eff site over a bound collection (more host call sites
	// than native operations): the host-bound rule (cx-core-code#371) refuses
	// it, so it is generated with the rule off, as CX_NATIVE_HOSTBOUND=0 runs
	g_native_hostbound_off = true
	defer {
		g_native_hostbound_off = false
	}
	src, _, _, _, hosts, _ := native_gen(cd, unsafe { nil }, unsafe { &map[string]cx.Node(nil) },
		[npg_strs_ty()], unsafe { nil }, unsafe { nil }) or {
		assert false, 'the unit generates'
		return '', []NHost{}
	}
	return src, hosts
}

fn npg_pgive_ids(hosts []NHost) []int {
	mut ids := []int{}
	for i, h in hosts {
		if h.kind == 'pgive' {
			ids << i
		}
	}
	return ids
}

// 2a. a collection an 'eff' site takes — directly or as a record literal's
// field — makes one 'pgive' site, called before the effect's
fn test_a_collection_an_eff_site_takes_makes_a_pgive_site() {
	rec := &CN{
		k:    .map_
		kids: [npg_local1()]
		c:    &CNCold{
			keys:  ['aliases']
			kinds: ['string']
		}
	}
	for arg in [npg_local1(), rec] {
		src, hosts := npg_hosts(npg_unit(arg, npg_one()))
		ids := npg_pgive_ids(hosts)
		assert ids.len == 1, 'one pgive site: ${hosts.map(it.kind)}'
		pg := hosts[ids[0]]
		assert pg.tys.len == 1 && pg.tys[0].k == .arr && pg.tys[0].elem.k == .str
		eid := hosts.map(it.kind).index('eff')
		assert eid >= 0
		at_pg := src.index('ctx->hcall(ctx->hctx, ${ids[0]},') or { -1 }
		at_eff := src.index('ctx->hcall(ctx->hctx, ${eid},') or { -1 }
		assert at_pg >= 0 && at_eff > at_pg, 'the binding converts before the call: ${src}'
		assert !src.contains('/*cxpg'), 'no place-holder left in the C'
	}
}

// 2b. a collection no 'eff' site takes makes no 'pgive' site
fn test_a_collection_no_eff_site_takes_makes_no_pgive_site() {
	src, hosts := npg_hosts(npg_unit(npg_one(), npg_local1()))
	assert npg_pgive_ids(hosts).len == 0, 'no pgive site: ${hosts.map(it.kind)}'
	assert !src.contains('/*cxpg'), 'no place-holder left in the C'
}

// 3. the unit's record keeps the pgive site
fn test_a_units_record_keeps_a_pgive_site() {
	hosts := [
		NHost{
			kind: 'pgive'
			tys:  [npg_strs_ty()]
			rt:   nty(.i64_)
		},
		NHost{
			kind: 'eff'
			name: 'npg-put'
			tys:  [npg_rec_ty()]
			rt:   nty(.opq)
		},
	]
	line := native_rec_line(u64(0x99a), nty(.i64_), []NFree{}, ['npg-put'], hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the unit has a record'
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 2
	assert r.hosts[0].kind == 'pgive' && r.hosts[1].kind == 'eff'
	assert r.hosts[0].tys.len == 1 && r.hosts[0].tys[0].k == .arr
	assert r.hosts[0].tys[0].elem.k == .str
}

// 4. the given map stays flat over 1,000 loop rounds: each round's entry goes
// with the round's release
fn test_the_given_map_is_flat_over_a_thousand_rounds() {
	mut ni := &NIn{}
	mut hc := NHostCtx{
		ni: ni
	}
	ap := voidptr(&ni.arena)
	mut m := [5]i64{}
	p0 := g_native_pregive_n
	mut most := 0
	for _ in 0 .. 1000 {
		native_arena_mark(ap, &m[0])
		v := npg_strs(mut ni, 20)
		npg_give(mut hc, v, npg_strs_ty())
		if !isnil(ni.gv) && ni.gv.count() > most {
			most = ni.gv.count()
		}
		native_arena_release(ap, &m[0])
	}
	assert g_native_pregive_n - p0 == 1000, 'every round gives its own collection'
	assert most == 1, 'a round holds one given entry'
	assert ni.gv.count() == 0, 'the release forgets the round\'s entry'
}
