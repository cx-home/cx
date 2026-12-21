module code

import cx

// native_unread_answer_test.v — https://github.com/cx-home/cx-platform-store/issues/99:
// an 'eff' host site whose answer is bound to a [?let] name nothing reads
// (NHost.nores, set by gen_let / gen_eff_vals) and has a collection's shape
// hands native code the empty collection: no item of the answer is converted
// (performance_budget.md §6, "An answer nothing reads"). The bulk-load row's
// native program called put-docs 100 times at 1M and converted its 10,000
// hashes on each call — 240 KB of the run's arena a call, read by nothing —
// inside the timed call. An answer that is read is converted as before, an err
// is the run's as before, and the flag lives in a built unit's record.

fn nua_answer() cx.Node {
	return cx.mk_element(cx.Element{
		name:  seq_marker_name
		items: [cx.mk_string('a'), cx.mk_string('b'), cx.mk_string('c')]
	})
}

fn nua_rt() &NTy {
	return &NTy{
		k:    .arr
		elem: nty(.str)
	}
}

fn test_a_read_collection_answer_is_converted_and_an_unread_one_is_not() {
	mut ni := &NIn{}
	mut hc := NHostCtx{
		ni: ni
	}
	mut out := u64(0)
	read := &NHost{
		kind: 'eff'
		name: 'put'
		rt:   nua_rt()
	}
	n0 := g_native_unread_n
	assert native_host_eff_answer(mut hc, read, nua_answer(), &out) == 0
	h1 := unsafe { &u64(voidptr(out)) }
	assert unsafe { h1[0] } == 3, 'a read answer keeps its three items'
	assert g_native_unread_n == n0, 'a read answer is converted'
	unread := &NHost{
		kind:  'eff'
		name:  'put'
		rt:    nua_rt()
		nores: true
	}
	assert native_host_eff_answer(mut hc, unread, nua_answer(), &out) == 0
	h2 := unsafe { &u64(voidptr(out)) }
	assert unsafe { h2[0] } == 0, 'an unread answer is the empty collection'
	assert g_native_unread_n == n0 + 1, 'an unread answer is not converted'
	// read back, it is the empty sequence of the site's shape
	back := ni.from_native(out, unread.rt)
	assert back.is_element() && back.element().items.len == 0
}

fn test_an_unread_answer_that_is_an_err_is_still_the_runs() {
	mut ni := &NIn{}
	mut hc := NHostCtx{
		ni: ni
	}
	mut out := u64(0)
	unread := &NHost{
		kind:  'eff'
		name:  'put'
		rt:    nua_rt()
		nores: true
	}
	e := mk_err('store-refused', 'refused')
	assert native_host_eff_answer(mut hc, unread, e, &out) == 1
	assert hc.has_eret, 'the err is the run answer'
}

fn test_a_units_record_keeps_the_unread_flag() {
	hosts := [
		NHost{
			bname: 'string'
			tys:   [nty(.i64_)]
			rt:    nty(.opq)
			nores: true
		},
		NHost{
			bname: 'string'
			tys:   [nty(.i64_)]
			rt:    nty(.opq)
		},
	]
	line := native_rec_line(u64(0x99), nty(.i64_), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the unit has a record'
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 2
	assert r.hosts[0].nores && !r.hosts[1].nores
}
