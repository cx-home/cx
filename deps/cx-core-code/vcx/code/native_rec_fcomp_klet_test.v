module code

import cx

// native_rec_fcomp_klet_test.v — https://github.com/cx-home/cx-core-code/issues/364:
// a `cx build --native` executable (OUT) rebuilds its sites from the record its
// training run wrote. A comprehension over columnar data that a [?let] binds
// is an 'fcomp' site whose node carries the let's hint (CN.klet: the name, the
// let's later clauses and body, its [$sum] sites) — gen_fcomp hands it to the
// site (NHost.klet), so fcomp_eval_keep answers the let from the join's
// matches (cx-core-code#270's fused join-and-sum, #309's keep). The site read
// back by native_rec_parse took the node and its AST but no klet: OUT's join
// gathered its whole answer and summed it, 6.40-7.00 ms on x86 against the
// interpreter's 1.61-2.16 at 200,000 rows (design-core364a, 12-07).

fn rfk_walk(n &CN, mut out []&CN) {
	if isnil(n) {
		return
	}
	if n.k == .fcomp {
		out << n
	}
	for k in n.kids {
		rfk_walk(k, mut out)
	}
}

fn test_a_let_bound_join_fcomp_site_read_back_from_its_record_keeps_the_lets_hint() {
	p := cx.parse_program('[?let [= \$xr [\$csv:rows \$px]]
      [= \$x [?for [in \$r \$xr] [yield {id1: [cast \$r.id1 :int], v1: [cast \$r.v1 :float]}]]]
      [= \$sr [\$csv:rows \$py]]
      [= \$y [?for [in \$r \$sr] [yield {id1: [cast \$r.id1 :int], v2: [cast \$r.v2 :float]}]]]
      [= \$jn [?to-array [?for [in \$a \$x] [in \$b \$y] [where [= \$a.id1 \$b.id1]] [yield {id1: \$a.id1, v1: \$a.v1, v2: \$b.v2}]]]]
  ({v1: [\$sum [?to-array [?for [in \$r \$jn] [yield \$r.v1]]]], n: [\$count \$jn]})]') or {
		panic('parse failed: ${err}')
	}
	mut ds := &Scope{}
	cd := compile_def(['px', 'py'], []ParamSpec{}, p.body, ds)
	assert !isnil(cd) && !isnil(cd.root), 'the body did not compile'
	mut fcs := []&CN{}
	rfk_walk(cd.root, mut fcs)
	mut site := &CN(unsafe { nil })
	for f in fcs {
		if !isnil(f.c.klet) && f.c.klet.name == 'jn' {
			site = f
		}
	}
	assert !isnil(site), 'the join compiled to no .fcomp node with the let hint (${fcs.len} .fcomp nodes)'
	assert site.c.asts.len == 1
	// the site as gen_fcomp makes it
	hosts := [
		NHost{
			kind:  'fcomp'
			cn:    site
			cd:    cd
			kast:  site.c.asts
			klet:  site.c.klet
			cfree: site.c.keys
			tys:   []&NTy{len: site.c.keys.len, init: nty(.opq)}
			rt:    &NTy{
				k:    .opq
				olst: true
			}
		},
	]
	line := native_rec_line(u64(0x364), nty(.opq), []NFree{}, []string{}, hosts, []&NParSite{},
		unsafe { nil }, unsafe { nil }, cd) or {
		assert false, "a let-bound join's 'fcomp' site has a record"
		return
	}
	r := native_rec_parse(line, unsafe { nil }, unsafe { nil }, cd) or {
		assert false, 'the record reads back: ${line}'
		return
	}
	assert r.hosts.len == 1
	h := r.hosts[0]
	assert h.kind == 'fcomp'
	assert voidptr(h.cn) == voidptr(site), 'the record names the same node of the tree'
	assert h.kast.len == 1
	assert !isnil(h.klet), "the 'fcomp' site read back from its record has no [?let] hint (NHost.klet nil): OUT gathers the join's whole answer"
	assert voidptr(h.klet) == voidptr(site.c.klet), "the site's hint is the node's own (CN.klet)"
	assert h.klet.name == 'jn' && !isnil(h.klet.sites)
}
