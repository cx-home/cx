module code

// native_unit_rec_own_test.v — https://github.com/cx-home/cx-core-code/issues/268:
// a unit OUT links from its record keeps the host sites the record's parse
// made, and copies none of them.
//
// native_rec_take parses the unit's record afresh at each take (nothing keeps
// the parse), and native_unit_of then cloned its host site array before
// giving the 'cn' sites their lazy fill: an NHost is a few hundred bytes, so
// reverse-complement's two units (some 250 host sites in all) cloned 2 x
// 45,944 bytes at every start — lldb on a built reverse-complement read
// 91,888 bytes from native_unit_of < native_try_x (array_clone_to_depth) of
// the 555 KB it allocates after its main, beside the parse's own 91,959 (n-body:
// 3,720). The unit answers the same sites, the 'cn' ones with the fill.

const nuro_n = 200

fn nuro_rec() NRec {
	mut hosts := []NHost{cap: nuro_n}
	for i in 0 .. nuro_n {
		hosts << NHost{
			kind: if i % 50 == 3 { 'cn' } else { 'eff' }
			name: 'site${i}'
		}
	}
	return NRec{
		key:    0x2680
		hnames: ['a', 'b']
		hosts:  hosts
		clazy:  [3, 53, 103, 153]
	}
}

fn test_a_unit_linked_from_its_record_copies_no_host_site() {
	lz := &NParLazy{
		key:    0x2680
		nhosts: nuro_n
	}
	// once before the measure: whatever the first call builds once is built
	first := native_unit_of_rec(nuro_rec(), []&NParSite{}, lz)
	assert first.hosts.len == nuro_n
	rec := nuro_rec()
	a0 := gc_total_allocated()
	u := native_unit_of_rec(rec, []&NParSite{}, lz)
	used := gc_total_allocated() - a0
	println('native_unit_rec_own: a unit of ${nuro_n} host sites (${sizeof(NHost)} bytes each) linked from its record allocated ${used} bytes')
	assert u.took
	assert u.rk == u64(0x2680)
	assert u.hnames == ['a', 'b']
	assert u.hosts.len == nuro_n
	for i, h in u.hosts {
		assert h.name == 'site${i}'
		if i in rec.clazy {
			assert h.kind == 'cn'
			assert voidptr(h.clz) == voidptr(lz), 'the cn site ${i} has its lazy fill'
		} else {
			assert voidptr(h.clz) == unsafe { nil }, 'site ${i} is no cn site: no lazy fill'
		}
	}
	assert used < u64(nuro_n) * u64(sizeof(NHost)) / 4, 'linking a unit of ${nuro_n} host sites from its record allocated ${used} bytes — a copy of its ${nuro_n} sites (${sizeof(NHost)} bytes each): the record is parsed for this take alone, its sites are the unit\'s'
}
