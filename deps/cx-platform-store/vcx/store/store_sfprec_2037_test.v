module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import rand
import sync.stdatomic

// cx-private#2037 P8X (pp2037-p8xa): the precise stack filter, switch
// CX_2037_SFPREC (=1 on; unset or 0 = the one Bloom over every capped level,
// as before). A key -> level table over the capped levels' keys: a lookup of a
// key a capped level holds reads that level alone, a key none holds reads no
// capped level (bar: <= 1.2 levels read a present key, <= 0.2 an absent one,
// over >= 150 capped levels; the base reads about half the stack for a
// present key), and every key answers as the stack without any filter.

fn sfp_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn sfp_key(k int) string {
	return if k % 7 == 0 { 'ref/${k}' } else { sfp_addr(k) }
}

fn sfp_level(seed int, n int, dead_docs []string, dead_alias []string) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  sfp_key(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: sfp_addr(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, dead_docs, dead_alias, docs.len,
		als.len)
	return cold_refs_mem(img, 'sfp-${seed}') or { panic(err) }
}

// `n` capped levels (every fourth removes two docs and an alias of the level
// below it) and two small ones above the cap
fn sfp_stack(cap int, n int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. n + 2 {
		sz := if l < n { cap / 2 + (l % 5) } else { 30 }
		mut dd := []string{}
		mut da := []string{}
		if l > 0 && l % 4 == 0 {
			dd << sfp_key((l - 1) * 1_000_000 + 1)
			dd << sfp_key((l - 1) * 1_000_000 + 2)
			da << 'a/${(l - 1) * 1_000_000 + 3}'
		}
		levels << sfp_level(l, sz, dd, da)
		names << 'sfp-${l}'
		sums << '${l}'
	}
	return cold_stack_of(levels, names, sums)
}

fn sfp_on(on bool) {
	os.setenv('CX_2037_SFPREC', if on { '1' } else { '0' }, true)
}

// the red: 160 capped levels; a present key reads its own level alone, an
// absent key no capped level
fn test_a_present_key_reads_one_capped_level_and_an_absent_key_none_over_160_levels() {
	sfp_on(true)
	defer {
		sfp_on(false)
	}
	cap := 256
	nl := 160
	mut s := sfp_stack(cap, nl)
	defer {
		s.close()
	}
	s.sfilt_cover(cap)
	assert s.sfilt_covered() == nl
	// (a) a covered level pins no filter (C1): the table names it
	for i in 0 .. nl {
		assert s.levels[i].im.nopin, 'covered level ${i} may still pin its filter'
	}
	assert !s.levels[nl].im.nopin, 'a level above the cap keeps its pins'
	mut rng := rand.new_default()
	rng.seed([u32(2037), 8])
	mut pr := 0
	mut pd := 0
	mut ar := 0
	mut ad := 0
	n := 4000
	for _ in 0 .. n {
		l := rng.intn(nl) or { 0 }
		// keys 4..cap/2-1: no removal names them
		i := 4 + (rng.intn(cap / 2 - 4) or { 0 })
		s.stats_reset()
		lv, _ := s.doc_lookup(sfp_key(l * 1_000_000 + i), s.levels.len)
		assert lv == l
		pr += s.stats.capped_reads
		pd++
		if i % 3 == 0 {
			s.stats_reset()
			alv, _ := s.alias_lookup('a/${l * 1_000_000 + i}', s.levels.len)
			assert alv == l
			pr += s.stats.capped_reads
			pd++
		}
		s.stats_reset()
		alv, _ := s.doc_lookup(sfp_addr(900_000_000 + ad), s.levels.len)
		assert alv == -1
		ar += s.stats.capped_reads
		ad++
		s.stats_reset()
		nlv, _ := s.alias_lookup('a/new/${ad}', s.levels.len)
		assert nlv == -1
		ar += s.stats.capped_reads
		ad++
	}
	present := f64(pr) / f64(pd)
	absent := f64(ar) / f64(ad)
	println('P8X capped levels read: present ${present:.3f} (${pd} lookups) absent ${absent:.3f} (${ad})')
	assert present <= 1.2, 'capped levels read a present key ${present:.3f} (bar 1.2)'
	assert absent <= 0.2, 'capped levels read an absent key ${absent:.3f} (bar 0.2)'
}

fn sfp_answers_as_without(mut s ColdStack, keys []string, names []string) {
	for k in keys {
		s.sfilt_off = true
		lv0, rec0 := s.doc_lookup(k, s.levels.len)
		s.sfilt_off = false
		lv1, rec1 := s.doc_lookup(k, s.levels.len)
		assert [lv1, rec1] == [lv0, rec0], '${k}'
	}
	for nm in names {
		s.sfilt_off = true
		lv0, rec0 := s.alias_lookup(nm, s.levels.len)
		s.sfilt_off = false
		lv1, rec1 := s.alias_lookup(nm, s.levels.len)
		assert [lv1, rec1] == [lv0, rec0], '${nm}'
	}
}

fn sfp_probe_keys(nl int) ([]string, []string) {
	mut keys := []string{}
	mut names := []string{}
	for l in 0 .. nl + 2 {
		for i in [0, 1, 2, 3, 4, 5, 6, 7, 27, 63, 64, 90, 127, 128, 140] {
			keys << sfp_key(l * 1_000_000 + i)
			names << 'a/${l * 1_000_000 + i}'
		}
	}
	for i in 0 .. 300 {
		keys << sfp_addr(800_000_000 + i)
		names << 'a/none/${i}'
	}
	return keys, names
}

// every doc, alias and removal answers as the stack without a filter: keys
// held by covered levels, keys a covered level removes, keys above the cap,
// keys no level holds; then after a re-add of a removed key in a newer capped
// level, and after two covered levels merge into one (their names leave the
// stack, the merged level caps at their place)
fn test_the_precise_filter_answers_every_key_as_the_stack_without_it() {
	sfp_on(true)
	defer {
		sfp_on(false)
	}
	cap := 256
	nl := 40
	mut s := sfp_stack(cap, nl)
	s.sfilt_cover(cap)
	assert s.sfilt.pt != unsafe { nil }, 'the switch on: the precise table'
	keys, names := sfp_probe_keys(nl)
	sfp_answers_as_without(mut s, keys, names)
	// a newer capped level adds again keys an older one holds (and one the
	// stack removed): the newest answers
	mut levels := s.levels.clone()
	mut lnames := s.names.clone()
	mut sums := s.sums.clone()
	mut docs := []ColdDoc{}
	for l in [0, 3, 7, 11] {
		for i in 0 .. 40 {
			docs << ColdDoc{
				key:  sfp_key(l * 1_000_000 + i)
				root: []u8{len: 32, init: u8(200 + i)}
			}
		}
	}
	for i in 0 .. cap / 2 {
		docs << ColdDoc{
			key:  sfp_key(500 * 1_000_000 + i)
			root: []u8{len: 32, init: u8(i)}
		}
	}
	img := cold_refs_encode_level(docs, []ColdAlias{}, [][]string{}, []string{}, []string{},
		docs.len, 0)
	re := cold_refs_mem(img, 'sfp-re') or { panic(err) }
	levels.insert(nl, re)
	lnames.insert(nl, 'sfp-re')
	sums.insert(nl, 're')
	mut s2 := cold_stack_of(levels, lnames, sums)
	s2.sfilt = s.sfilt
	s2.sfilt_cover(cap)
	assert s2.sfilt_covered() == nl + 1
	sfp_answers_as_without(mut s2, keys, names)
	for l in [0, 3, 7, 11] {
		lv, _ := s2.doc_lookup(sfp_key(l * 1_000_000 + 5), s2.levels.len)
		assert lv == nl, 'the re-added key answers from the newer level'
	}
	// levels 10 and 11 merge into one at their place
	mut mdocs := []ColdDoc{}
	mut mals := []ColdAlias{}
	for l in [10, 11] {
		for i in 0 .. cap / 2 + (l % 5) {
			k := l * 1_000_000 + i
			mdocs << ColdDoc{
				key:  sfp_key(k)
				root: []u8{len: 32, init: u8(k)}
			}
			if i % 3 == 0 {
				mals << ColdAlias{
					name:  'a/${k}'
					value: sfp_addr(k)
				}
			}
		}
	}
	mimg := cold_refs_encode_level(mdocs, mals, [][]string{}, []string{}, []string{},
		mdocs.len, mals.len)
	merged := cold_refs_mem(mimg, 'sfp-m') or { panic(err) }
	mut l3 := []&ColdRefs{}
	mut n3 := []string{}
	mut u3 := []string{}
	for i, l in s2.levels {
		if i == 10 {
			l3 << merged
			n3 << 'sfp-m'
			u3 << 'm'
		} else if i != 11 {
			l3 << l
			n3 << s2.names[i]
			u3 << s2.sums[i]
		}
	}
	mut s3 := cold_stack_of(l3, n3, u3)
	s3.sfilt = s2.sfilt
	s3.sfilt_cover(cap)
	assert s3.sfilt_covered() == nl
	sfp_answers_as_without(mut s3, keys, names)
	// a key of the merged level answers from it (its old slot left: the walk
	// reads every covered level); a key of a level the merge left alone still
	// reads its own level alone
	lv, _ := s3.doc_lookup(sfp_key(11 * 1_000_000 + 50), s3.levels.len)
	assert lv == 10
	s3.stats_reset()
	lv2, _ := s3.doc_lookup(sfp_key(20 * 1_000_000 + 9), s3.levels.len)
	assert lv2 == 19
	assert s3.stats.capped_reads == 1, 'an untouched level key read ${s3.stats.capped_reads} capped levels'
	s3.stats = unsafe { nil }
	s.close()
}

// the table's memory is counted: bytes a key at most 2.5 (16-bit entries)
fn test_the_precise_table_counts_its_bytes() {
	sfp_on(true)
	// cx-private#2037 L2 (landing defaults): the 2.5 B a key is SFPREC's own
	// table (16-bit entries, unblocked); CX_2037_SFSMALL, on by default since
	// L2, blocks the sub-tables (2.85 B a key in memory here) and keeps a
	// stored table's entries in its file, read by pread — pinned off here
	small := os.getenv('CX_2037_SFSMALL')
	os.setenv('CX_2037_SFSMALL', '0', true)
	defer {
		sfp_on(false)
		os.setenv('CX_2037_SFSMALL', small, true)
	}
	cap := 4096
	nl := 20
	mut s := sfp_stack(cap, nl)
	defer {
		s.close()
	}
	s.sfilt_cover(cap)
	pt := s.sfilt.pt
	assert pt != unsafe { nil }
	b := sfp_bytes(pt)
	println('P8X table ${b} bytes for ${pt.nkeys} keys (${f64(b) / f64(pt.nkeys):.2f} B a key)')
	assert pt.nkeys > 0
	assert f64(b) / f64(pt.nkeys) <= 2.5, '${f64(b) / f64(pt.nkeys):.2f} B a key'
}

fn sfp_open(root string) (cx.Node, &MemStore) {
	caps_set_all()
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	id := store_handle_of(h) or { panic('handle') }
	mut ms := store_lookup(id) or { panic('store') }
	ms.durability = .nosync
	ms.refs_floor = 8
	ms.cold_cap = 64
	return h, ms
}

fn sfp_put(h cx.Node, i int) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row n="${i}"]')]) or {
		panic('put')
	}
	assert !is_err_value(r), render_canonical(r)
	return store_arg_str(r) or { panic('hash') }
}

fn sfp_call(h cx.Node, verb string, args []cx.Node) {
	mut a := [h]
	a << args
	r := store_stdlib_builtin_inner(verb, a) or { panic(verb) }
	assert !is_err_value(r), '${verb}: ${render_canonical(r)}'
}

fn sfp_switch_off(mut ms MemStore, off bool) {
	if ms.cold != unsafe { nil } {
		mut c := ms.cold
		c.sfilt_off = off
	}
	if ms.lin_cold != unsafe { nil } {
		mut l := ms.lin_cold
		l.sfilt_off = off
	}
}

fn sfp_heads(mut ms MemStore, off bool) map[string]i64 {
	sfp_switch_off(mut ms, off)
	mut out := map[string]i64{}
	for k, _ in store_adv_heads(ms) {
		out[k] = store_adv_head(ms, k)
	}
	return out
}

// a file store with the switch on: eight thousand random puts, deletes, alias
// sets and removals across many cap events (merges of capped levels among
// them) — every doc, alias and lineage head answers as with no filter, and
// again after a close and reopen (the table built level by level at open)
fn test_random_writes_on_a_store_answer_as_without_a_filter_with_the_switch_on() {
	sfp_on(true)
	defer {
		sfp_on(false)
	}
	root := os.join_path(os.temp_dir(), 'cx_sfp_rand_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut live := map[string]bool{}
	mut hashes := []string{}
	mut alias := map[string]string{}
	mut names := []string{}
	rand.seed([u32(2037), u32(88)])
	for round in 0 .. 2 {
		h, mut ms := sfp_open(root)
		for i in 0 .. 4000 {
			op := rand.intn(10) or { 0 }
			if op < 5 || hashes.len == 0 {
				k := sfp_put(h, round * 100_000 + i)
				hashes << k
				live[k] = true
			} else if op < 6 {
				k := hashes[rand.intn(hashes.len) or { 0 }]
				if live[k] {
					sfp_call(h, 'store-delete-doc', [store_str(k)])
					live[k] = false
				}
			} else if op < 9 {
				n := 'a/${rand.intn(400) or { 0 }}'
				k := hashes[rand.intn(hashes.len) or { 0 }]
				if live[k] {
					sfp_call(h, 'store-set-alias', [store_str(n), store_str(k)])
					alias[n] = k
					if n !in names {
						names << n
					}
				}
			} else if names.len > 0 {
				n := names[rand.intn(names.len) or { 0 }]
				if n in alias {
					sfp_call(h, 'store-delete-alias', [store_str(n)])
					alias.delete(n)
				}
			}
		}
		store_fold_quiesce_root(ms.root)
		assert ms.cold != unsafe { nil } && ms.cold.sfilt != unsafe { nil }
		assert ms.cold.sfilt.pt != unsafe { nil }, 'the switch on: the refs stack keeps the precise table'
		assert ms.cold.sfilt_covered() >= 3, 'capped levels ${ms.cold.sfilt_covered()}'
		if ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil } {
			assert ms.lin_cold.sfilt.pt != unsafe { nil }
		}
		heads_off := sfp_heads(mut ms, true)
		for pass in [false, true] {
			sfp_switch_off(mut ms, pass)
			for k, want in live {
				assert store_has_root(ms, k) == want, 'round ${round} filter off=${pass}: ${k}'
			}
			for n in names {
				got := store_alias(ms, n) or { '' }
				assert got == alias[n] or { '' }, 'round ${round} filter off=${pass}: alias ${n}'
			}
			assert sfp_heads(mut ms, pass) == heads_off, 'round ${round} filter off=${pass}: lineage heads'
		}
		sfp_switch_off(mut ms, false)
		// present keys read about one capped level
		mut s := ms.cold
		s.stats_reset()
		mut np := 0
		for k, want in live {
			if want {
				store_has_root(ms, k)
				np++
			}
		}
		println('P8X store round ${round}: capped levels ${s.sfilt_covered()} capped reads a present doc ${f64(s.stats.capped_reads) / f64(np):.3f} (${np}) table slots ${s.sfilt.pt.sname.len} keys ${s.sfilt.pt.nkeys} subs ${s.sfilt.pt.subs.len}')
		s.stats = unsafe { nil }
		sfp_call(h, 'store-close', [])
	}
}

// four writer and four reader threads, the switch on: no lookup ever reads
// absent for a key that is present
fn test_four_writers_and_four_readers_never_read_a_present_key_absent_with_the_switch_on() {
	sfp_on(true)
	defer {
		sfp_on(false)
	}
	root := os.join_path(os.temp_dir(), 'cx_sfp_thr_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, mut ms := sfp_open(root)
	mut present := []string{}
	for i in 0 .. 800 {
		present << sfp_put(h, i)
	}
	store_fold_quiesce_root(ms.root)
	mut ths := []thread int{}
	for w in 0 .. 4 {
		ths << spawn fn (h cx.Node, w int) int {
			for i in 0 .. 600 {
				sfp_put(h, 10_000 * (w + 1) + i)
			}
			return 0
		}(h, w)
	}
	for _ in 0 .. 4 {
		ths << spawn fn (h cx.Node, present []string) int {
			mut misses := 0
			for _ in 0 .. 20 {
				for k in present {
					r := store_stdlib_builtin_inner('store-exists', [h, store_str(k)]) or {
						cx.mk_null()
					}
					if render_canonical(r) != 'true' {
						misses++
					}
				}
			}
			return misses
		}(h, present)
	}
	r := ths.wait()
	assert r.all(it == 0), 'reads of a present key that answered absent: ${r}'
	assert ms.cold.sfilt.pt != unsafe { nil }
	assert ms.cold.sfilt_covered() >= 3
}

// (b) the arm CX_2037_SFOFF=1: no stack filter is built or probed (refs and
// lineage), and a store's random writes answer as its model
fn test_the_sfoff_arm_builds_no_stack_filter_and_answers_as_the_model() {
	os.setenv('CX_2037_SFOFF', '1', true)
	cold_ddf_reset()
	defer {
		os.setenv('CX_2037_SFOFF', '0', true)
		cold_ddf_reset()
	}
	root := os.join_path(os.temp_dir(), 'cx_sfp_off_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, mut ms := sfp_open(root)
	mut live := map[string]bool{}
	mut hashes := []string{}
	mut alias := map[string]string{}
	rand.seed([u32(2037), u32(89)])
	for i in 0 .. 3000 {
		op := rand.intn(10) or { 0 }
		if op < 6 || hashes.len == 0 {
			k := sfp_put(h, i)
			hashes << k
			live[k] = true
		} else if op < 7 {
			k := hashes[rand.intn(hashes.len) or { 0 }]
			if live[k] {
				sfp_call(h, 'store-delete-doc', [store_str(k)])
				live[k] = false
			}
		} else {
			n := 'a/${rand.intn(200) or { 0 }}'
			k := hashes[rand.intn(hashes.len) or { 0 }]
			if live[k] {
				sfp_call(h, 'store-set-alias', [store_str(n), store_str(k)])
				alias[n] = k
			}
		}
	}
	store_fold_quiesce_root(ms.root)
	assert ms.cold != unsafe { nil }
	assert ms.cold.sfilt == unsafe { nil }, 'SFOFF: the refs stack carries no filter'
	assert ms.cold.capped_idx(store_cold_cap(ms)).len >= 3, 'capped levels exist'
	if ms.lin_cold != unsafe { nil } {
		assert ms.lin_cold.sfilt == unsafe { nil }, 'SFOFF: the lineage carries no filter'
	}
	for k, want in live {
		assert store_has_root(ms, k) == want, k
	}
	for n, v in alias {
		got := store_alias(ms, n) or { '' }
		assert got == v, n
	}
	sfp_call(h, 'store-close', [])
}

// (1) the walk of a stack with no stack filter (SFOFF) asks each level that
// removes anything whether it removes the key: with the switch, a filter over
// the level's removals answers first, so an absent key searches no removal
// list (40 of 160 levels remove keys: 40 searches a lookup without it), and
// every key still answers as before (removed keys included)
fn test_an_absent_key_searches_no_removal_list_with_the_removal_filters() {
	cap := 256
	nl := 160
	mut s := sfp_stack(cap, nl)
	defer {
		s.close()
	}
	keys, names := sfp_probe_keys(nl)
	mut want_d := [][]int{}
	mut want_a := [][]int{}
	for k in keys {
		lv, rec := s.doc_lookup(k, s.levels.len)
		want_d << [lv, rec]
	}
	for nm in names {
		lv, rec := s.alias_lookup(nm, s.levels.len)
		want_a << [lv, rec]
	}
	g_sfp_count = true
	defer {
		g_sfp_count = false
	}
	mut per := []f64{}
	for on in [false, true] {
		os.setenv('CX_2037_SFOFF', if on { '1' } else { '0' }, true)
		cold_ddf_reset()
		n0 := g_cold_dead_searches
		for i in 0 .. 2000 {
			lv, _ := s.doc_lookup(sfp_addr(700_000_000 + i), s.levels.len)
			assert lv == -1
			alv, _ := s.alias_lookup('a/none2/${i}', s.levels.len)
			assert alv == -1
		}
		per << f64(g_cold_dead_searches - n0) / 4000.0
		for i, k in keys {
			lv, rec := s.doc_lookup(k, s.levels.len)
			assert [lv, rec] == want_d[i], '${k} switch ${on}'
		}
		for i, nm in names {
			lv, rec := s.alias_lookup(nm, s.levels.len)
			assert [lv, rec] == want_a[i], '${nm} switch ${on}'
		}
	}
	os.setenv('CX_2037_SFOFF', '0', true)
	cold_ddf_reset()
	println('P8X removal-list searches an absent lookup: off ${per[0]:.3f} on ${per[1]:.3f}')
	assert per[0] >= 30.0, 'the base walk searches the removal lists (${per[0]:.3f})'
	assert per[1] <= 0.5, 'removal-list searches an absent lookup ${per[1]:.3f} (bar 0.5)'
}

// (2) the open's adopt with SFPREC lets go of the filters C1 pinned before it
// for the levels the table covers
fn test_the_open_adopt_unpins_the_covered_levels() {
	mut ims := []&ColdImage{}
	mut cov := []bool{}
	for i in 0 .. 3 {
		ims << &ColdImage{
			nopin: i < 2
		}
		cov << (i != 1)
	}
	for i in 0 .. 3 {
		mut im := ims[i]
		im.fpin_p[0] = u64(voidptr(unsafe { C.malloc(64) }))
		im.fpin_n[0] = 64
		im.fpin_at[0] = 8
		stdatomic.add_u64(&g_cold_fpin_bytes, 64)
	}
	b0 := cold_filter_pinned_bytes()
	sfp_open_unpin(ims, cov)
	assert ims[0].fpin_p[0] == 0, 'a covered nopin level is unpinned'
	assert ims[1].fpin_p[0] != 0, 'a level the table does not cover keeps its pin'
	assert ims[2].fpin_p[0] != 0, 'a level not marked keeps its pin'
	assert cold_filter_pinned_bytes() == b0 - 64
	for i in 1 .. 3 {
		mut im := ims[i]
		im.fpin_release()
	}
}
