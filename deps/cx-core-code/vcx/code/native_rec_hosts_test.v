module code

import cx

// native_rec_hosts_test.v — https://github.com/cx-home/cx-private/issues/2052:
// a `cx build --native` executable (OUT) links a unit from the record its
// training run wrote (cx-private#2068), and generates the unit's C source at
// run time only when no record was written. pi-digits' top-level form — its
// spigot inlined — has [cast N :bigint] sites ('cast'), a [?loop]'s opaque
// entry length and [continue] ('olen', 'opack') and bigint operators whose
// answer is an opaque number (NTy.num, nty_num); native_rec_line wrote no
// record for any of them, so OUT generated that unit at every start: 140 of
// the 231 pages the collector carved at N=1 (box-p, gctrace), 7.86 MB peak at
// N=1 vs Go's 4.47 MB, the whole of pi-digits' 14.11 vs 10.58 MB gap at
// N=10,000 being start-up. A record also kept none of a site's operand flags
// (own, drop, keep, kskip, perr, kleave): a unit linked from one lost the
// owned limb lane and the text drops the generator chose for it.

fn rh_atom(s string) cx.Node {
	return cx.mk_scalar(.atom_type, cx.sv_string(s))
}

fn test_a_record_keeps_cast_olen_opack_sites_number_shapes_and_operand_flags() {
	hosts := [
		NHost{
			kind:  'cast'
			knode: rh_atom('bigint')
			tys:   [nty(.i64_)]
			rt:    nty_num()
		},
		NHost{
			kind: 'olen'
			rt:   nty(.i64_)
		},
		NHost{
			kind: 'opack'
			tys:  [nty(.i64_), nty_num(), nty_num()]
			rt:   nty(.i64_)
		},
		NHost{
			op:  '*'
			tys: [nty_num(), nty(.i64_)]
			rt:  nty_num()
			own: [true, false]
		},
		NHost{
			bname:  'string'
			tys:    [nty_num()]
			rt:     nty(.opq)
			drop:   [0]
			keep:   true
			kskip:  true
			perr:   true
			kleave: true
		},
	]
	line := native_rec_line(u64(0x2052), nty_num(), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'a unit with cast / olen / opack sites and number shapes has a record'
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.key == u64(0x2052)
	assert !isnil(r.res) && r.res.num && r.res.k == .opq, 'the answer is an opaque number'
	assert r.hosts.len == hosts.len
	for i, h in hosts {
		g := r.hosts[i]
		assert g.kind == h.kind, 'site ${i} kind'
		assert g.op == h.op && g.bname == h.bname, 'site ${i} operator / builtin'
		assert g.tys.len == h.tys.len, 'site ${i} argument shapes'
		for j, t in h.tys {
			assert g.tys[j].k == t.k && g.tys[j].num == t.num, 'site ${i} argument ${j} shape'
		}
		assert g.rt.k == h.rt.k && g.rt.num == h.rt.num, 'site ${i} answer shape'
		assert g.own == h.own, 'site ${i} owned operands'
		assert g.drop == h.drop, 'site ${i} dropped texts'
		assert g.keep == h.keep && g.kskip == h.kskip && g.perr == h.perr && g.kleave == h.kleave, 'site ${i} flags'
	}
	c := r.hosts[0].knode
	assert c.is_scalar_node() && c.scalar_node().data_type == .atom_type
		&& c.scalar_node().value.string_value() == 'bigint', "the cast's target"
}

// pi-digits' top-level form read with its opaque values held (the second
// generation, opq hosts) adds a [?str] hole over an opaque value ('strhole')
// and a `(…)` literal of opaque items ('seq': its item kinds and, per item,
// whether it is a sequence literal or a bare word) — the generated unit at
// N=1 once the first fix was in (box-2 r2b 18:27, native_rec_test).
fn test_a_record_keeps_strhole_and_seq_sites() {
	hosts := [
		NHost{
			kind: 'strhole'
			tys:  [nty(.opq)]
			rt:   nty(.str)
		},
		NHost{
			kind:   'seq'
			tys:    [nty(.opq), nty(.opq), nty(.opq)]
			rt:     nty(.opq)
			skinds: ['', 'splice', '']
			kast:   [cx.ProgramNode(cx.program_literal(cx.ProgramLiteralFields{
				kind: .sequence_lit
			})),
				cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
					name: 'left'
				})),
				cx.ProgramNode(cx.program_call(cx.ProgramCallFields{
					name:          'f'
					explicit_call: true
				}))]
		},
	]
	line := native_rec_line(u64(7), nty(.opq), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'a unit with strhole / seq sites has a record'
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 2
	assert r.hosts[0].kind == 'strhole' && r.hosts[0].rt.k == .str
	s := r.hosts[1]
	assert s.kind == 'seq' && s.skinds == ['', 'splice', '']
	assert s.kast.len == 3
	a0 := s.kast[0]
	assert a0 is cx.ProgramLiteral && (a0 as cx.ProgramLiteral).kind == .sequence_lit, 'item 0 a sequence literal'
	a1 := s.kast[1]
	assert a1 is cx.ProgramCall
		&& (a1 as cx.ProgramCall).name == 'left' && !(a1 as cx.ProgramCall).explicit_call() && (a1 as cx.ProgramCall).args().len == 0, 'item 1 a bare word'
	a2 := s.kast[2]
	assert a2 !is cx.ProgramCall && !(a2 is cx.ProgramLiteral
		&& (a2 as cx.ProgramLiteral).kind == .sequence_lit), 'item 2 neither'
}

// https://github.com/cx-home/cx-core-code/issues/268: a [?for]'s opaque yield
// test ('emptyyield'), eval_else's absence test ('absent') and a value that may
// be an err passed on ('narrow') hold their kind, the one argument's shape, the
// answer's and the operand flags — all a record writes. native_rec_line wrote no
// record for any of them, so a `cx build --native` executable generated such a
// unit's C at every start: mandelbrot's top-level form (two 'emptyyield' sites;
// release 49bfa9bf5, box-2: 624 KB of main stack resident vs fasta's 144, its
// start-up 3.3 ms vs the Go twin's 1.5 on box-p) and regex-redux' ('narrow').
// A 'narrow' whose answer names an opaque source (NTy.osrc, which a seed leaves
// out) stays refused.
fn test_a_record_keeps_emptyyield_absent_and_narrow_sites() {
	nk := NHost{
		kind: 'narrow'
		tys:  [nty(.opq)]
		rt:   nty(.opq)
		keep: true
	}
	hosts := [
		NHost{
			kind: 'emptyyield'
			tys:  [nty(.opq)]
			rt:   nty(.bool_)
		},
		NHost{
			kind: 'absent'
			tys:  [nty(.opq)]
			rt:   nty(.bool_)
		},
		nk,
	]
	line := native_rec_line(u64(9), nty(.i64_), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'a unit with emptyyield / absent / narrow sites has a record'
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 3
	assert r.hosts[0].kind == 'emptyyield' && r.hosts[0].rt.k == .bool_ && r.hosts[0].tys.len == 1
	assert r.hosts[1].kind == 'absent' && r.hosts[1].rt.k == .bool_
	assert r.hosts[2].kind == 'narrow' && r.hosts[2].rt.k == .opq && r.hosts[2].keep
	src := [
		NHost{
			kind: 'narrow'
			tys:  [nty(.opq)]
			rt:   &NTy{
				k:    .opq
				osrc: 'rows'
			}
		},
	]
	if _ := native_rec_line(u64(10), nty(.i64_), []NFree{}, []string{}, src, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil })
	{
		assert false, "a 'narrow' answer naming an opaque source has no record"
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: a 'cn' site (a node of
// the unit's own compiled tree the native subset has no arm for, run by the
// compiled tree) is named in a record by its place in the tree — its ordinal
// in a fixed walk of the def's CN tree (kids, a comprehension's steps and
// yield, a [?fn] value's body), checked at take against the node's kind, name
// and the tree's size — and its slots and free names as data. native_rec_line
// wrote no record for one, so a `cx build --native` executable generated such
// a unit's C at every start: spectral-norm's main/1 (box-2, release 49bfa9bf5 +
// native-268/parrec-r1, CX_NATIVE_TRACE: 'no record: … host kind=cn cslots=2')
// and mandelbrot's top-level form ('kind=cn cslots=3') — the generation and the
// collections it starts at idle. A 'cn' site of another def (an inlined
// callee's node), or a record read against a tree that is not the one it was
// written from, stays refused.
fn rh_tree(site string) &CompiledDef {
	target := &CN{
		k:    .call_b
		name: site
		kids: [&CN{
			k:    .local
			slot: 1
		}]
	}
	return &CompiledDef{
		nslots: 3
		root:   &CN{
			k:    .let_
			kids: [&CN{
				k:    .op
				name: '+'
				kids: [&CN{
					k:    .local
					slot: 0
				}, &CN{
					k: .lit
				}]
			}, &CN{
				k:    .if_
				kids: [&CN{
					k:    .free
					name: 'n'
				}, target, &CN{
					k: .lit
				}]
			}]
		}
	}
}

fn rh_site_of(cd &CompiledDef) &CN {
	return cd.root.kids[1].kids[1]
}

fn test_a_compiled_tree_site_of_the_units_own_def_has_a_record() {
	cd := rh_tree('rh-site')
	site := rh_site_of(cd)
	hosts := [
		NHost{
			kind:   'cn'
			cn:     site
			cd:     cd
			cslots: [1, 0]
			cfree:  ['n']
			tys:    [nty(.i64_), nty(.i64_), nty(.opq)]
			rt:     nty(.i64_)
		},
	]
	line := native_rec_line(u64(11), nty(.i64_), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, cd) or {
		assert false, "a 'cn' site of the unit's own def has a record"
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, cd) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 1
	h := r.hosts[0]
	assert h.kind == 'cn'
	assert voidptr(h.cn) == voidptr(site), 'the record names the same node of the tree'
	assert voidptr(h.cd) == voidptr(cd), "the site runs on the unit's own def"
	assert h.cslots == [1, 0] && h.cfree == ['n']
	assert h.tys.len == 3 && h.rt.k == .i64_
	// a second compile of the same body (OUT's own tree) resolves the same place
	cd2 := rh_tree('rh-site')
	r2 := native_rec_parse(line, unsafe { nil }, unsafe { nil }, cd2) or {
		assert false, 'the record reads back against an equal tree: ${line}'
		return
	}
	assert voidptr(r2.hosts[0].cn) == voidptr(rh_site_of(cd2))
	// a tree of another shape: not taken
	other := rh_tree('another')
	if _ := native_rec_parse(line, unsafe { nil }, unsafe { nil }, other) {
		assert false, 'a record read against another tree is not taken'
	}
	if _ := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) {
		assert false, 'a record with a cn site needs the def'
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: a 'cn' site of another
// def's node — an inlined callee's, whose def and scope no record names
// (spectral-norm's main/1: the compiled-tree fallbacks of the [par] map in
// times, inlined four times) — is written lazily: its shapes and flags and no
// node; OUT takes the record with the site listed (NRec.clazy) and fills it at
// its first ask from the unit generated again, as a lazy [par] site. A 'cn'
// site with no node stays refused.
fn test_a_compiled_tree_site_of_an_inlined_callee_is_written_lazily() {
	cd := rh_tree('rh-site')
	callee := rh_tree('rh-site')
	lazy := NHost{
		kind:   'cn'
		cn:     rh_site_of(callee)
		cd:     callee
		cslots: [0, 2]
		tys:    [nty(.opq), nty(.bool_)]
		rt:     nty(.opq)
	}
	own := NHost{
		kind:   'cn'
		cn:     rh_site_of(cd)
		cd:     cd
		cslots: [1]
		tys:    [nty(.i64_)]
		rt:     nty(.i64_)
	}
	line := native_rec_line(u64(12), nty(.opq), []NFree{}, []string{}, [own, lazy, own],
		[]&NParSite{}, unsafe { nil }, unsafe { nil }, cd) or {
		assert false, "a unit with an inlined callee's 'cn' site has a record"
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, cd) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 3
	assert r.clazy == [1], 'the callee\'s site is the lazy one: ${r.clazy}'
	h := r.hosts[1]
	assert h.kind == 'cn' && isnil(h.cn) && isnil(h.cd) && h.cslots.len == 0
	assert h.tys.len == 2 && h.tys[1].k == .bool_ && h.rt.k == .opq
	assert voidptr(r.hosts[0].cn) == voidptr(rh_site_of(cd)) && voidptr(r.hosts[2].cn) == voidptr(rh_site_of(cd))
	if _ := native_rec_line(u64(1), nty(.i64_), []NFree{}, []string{}, [
		NHost{
			kind:   'cn'
			cslots: [0]
			rt:     nty(.i64_)
		},
	], []&NParSite{}, unsafe { nil }, unsafe { nil }, cd)
	{
		assert false, "a 'cn' site with no node has no record"
	}
}

// https://github.com/cx-home/cx-core-code/issues/268: a 'path' site — a step
// of an opaque value, `$r.rem` — is recorded with its steps when each is a
// plain named step, and a unit holding one reads back; a computed step
// (`$m.$k`) or a predicate keeps the unit off the records, as before.
fn test_a_record_keeps_a_path_sites_plain_steps() {
	hosts := [
		NHost{
			kind:  'path'
			tys:   [nty(.opq)]
			rt:    nty(.opq)
			steps: [cx.ProgramPathStep{
				kind: .member
				name: 'rem'
			}, cx.ProgramPathStep{
				kind: .attr
				name: 'id'
			}]
		},
	]
	line := native_rec_line(u64(0x268), nty(.opq), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'a unit with a path site of plain steps has a record'
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, unsafe { nil }) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 1 && r.hosts[0].kind == 'path'
	g := r.hosts[0].steps
	assert g.len == 2, 'both steps read back'
	assert g[0].kind == .member && g[0].name == 'rem'
	assert g[1].kind == .attr && g[1].name == 'id'
	assert g[0].computed_name == '' && g[0].name_kind == '' && g[0].predicates.len == 0
	computed := [
		NHost{
			kind:  'path'
			tys:   [nty(.opq)]
			rt:    nty(.opq)
			steps: [cx.ProgramPathStep{
				kind:          .member
				name:          ''
				computed_name: 'k'
			}]
		},
	]
	if l2 := native_rec_line(u64(0x268), nty(.opq), []NFree{}, []string{}, computed, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil })
	{
		assert false, 'a path site with a computed step has no record: ${l2}'
	}
	csv := [
		NHost{
			kind:  'path'
			tys:   [&NTy{
				k:    .opq
				osrc: 'csvrow'
			}]
			rt:    nty(.str)
			steps: [cx.ProgramPathStep{
				kind: .member
				name: 'a'
			}]
		},
	]
	if l3 := native_rec_line(u64(0x268), nty(.str), []NFree{}, []string{}, csv, []&NParSite{},
		unsafe { nil }, unsafe { nil }, unsafe { nil })
	{
		assert false, 'a csv row step (its argument shape names its source, which a record leaves out) has no record: ${l3}'
	}
}
