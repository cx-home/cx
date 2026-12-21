module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import rand
import sync.stdatomic

// cx-private#2037 P18X (pp2037-p18xa): the precise stack filter as a stored
// image, switch CX_2037_SFSMALL (=1 on, with CX_2037_SFPREC=1; unset or 0 =
// SFPREC as before: the table walked from the capped levels at every open).
// The table is written beside the stack (CXSFLT02) when its write is due and
// at a clean close, and an open maps it: the open hashes no key of a level
// the image covers, and every key answers as SFPREC's walked table and as
// the stack without a filter.

// helpers as store_sfprec_2037_test.v's (a test file sees no other test file)
fn sfs_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn sfs_key(k int) string {
	return if k % 7 == 0 { 'ref/${k}' } else { sfs_addr(k) }
}

fn sfs_level(seed int, n int, dead_docs []string, dead_alias []string) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  sfs_key(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: sfs_addr(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, dead_docs, dead_alias, docs.len,
		als.len)
	return cold_refs_mem(img, 'sfp-${seed}') or { panic(err) }
}

fn sfs_stack(cap int, n int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. n + 2 {
		sz := if l < n { cap / 2 + (l % 5) } else { 30 }
		mut dd := []string{}
		mut da := []string{}
		if l > 0 && l % 4 == 0 {
			dd << sfs_key((l - 1) * 1_000_000 + 1)
			dd << sfs_key((l - 1) * 1_000_000 + 2)
			da << 'a/${(l - 1) * 1_000_000 + 3}'
		}
		levels << sfs_level(l, sz, dd, da)
		names << 'sfp-${l}'
		sums << '${l}'
	}
	return cold_stack_of(levels, names, sums)
}

fn sfs_probe_keys(nl int) ([]string, []string) {
	mut keys := []string{}
	mut names := []string{}
	for l in 0 .. nl + 2 {
		for i in [0, 1, 2, 3, 4, 5, 6, 7, 27, 63, 64, 90, 127, 128, 140] {
			keys << sfs_key(l * 1_000_000 + i)
			names << 'a/${l * 1_000_000 + i}'
		}
	}
	for i in 0 .. 300 {
		keys << sfs_addr(800_000_000 + i)
		names << 'a/none/${i}'
	}
	return keys, names
}

fn sfs_store_open(root string) (cx.Node, &MemStore) {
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

fn sfs_put(h cx.Node, i int) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row n="${i}"]')]) or {
		panic('put')
	}
	assert !is_err_value(r), render_canonical(r)
	return store_arg_str(r) or { panic('hash') }
}

fn sfs_call(h cx.Node, verb string, args []cx.Node) {
	mut a := [h]
	a << args
	r := store_stdlib_builtin_inner(verb, a) or { panic(verb) }
	assert !is_err_value(r), '${verb}: ${render_canonical(r)}'
}

fn sfs_switch_off(mut ms MemStore, off bool) {
	if ms.cold != unsafe { nil } {
		mut c := ms.cold
		c.sfilt_off = off
	}
	if ms.lin_cold != unsafe { nil } {
		mut l := ms.lin_cold
		l.sfilt_off = off
	}
}

fn sfs_heads(mut ms MemStore, off bool) map[string]i64 {
	sfs_switch_off(mut ms, off)
	mut out := map[string]i64{}
	for k, _ in store_adv_heads(ms) {
		out[k] = store_adv_head(ms, k)
	}
	return out
}

fn sfs_on(on bool) {
	os.setenv('CX_2037_SFPREC', if on { '1' } else { '0' }, true)
	os.setenv('CX_2037_SFSMALL', if on { '1' } else { '0' }, true)
}

fn sfs_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_sfs_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn sfs_scans() u64 {
	return stdatomic.load_u64(&g_sfp_key_scans)
}

// present / absent answers and capped levels read, against the stack
// without a filter
fn sfs_check(mut s ColdStack, nl int, cap int, tag string) {
	keys, names := sfs_probe_keys(nl)
	for k in keys {
		s.sfilt_off = true
		lv0, rec0 := s.doc_lookup(k, s.levels.len)
		s.sfilt_off = false
		lv1, rec1 := s.doc_lookup(k, s.levels.len)
		assert [lv1, rec1] == [lv0, rec0], '${tag}: ${k}'
	}
	for n in names {
		s.sfilt_off = true
		lv0, rec0 := s.alias_lookup(n, s.levels.len)
		s.sfilt_off = false
		lv1, rec1 := s.alias_lookup(n, s.levels.len)
		assert [lv1, rec1] == [lv0, rec0], '${tag}: ${n}'
	}
	mut rng := rand.new_default()
	rng.seed([u32(2037), 18])
	mut pr := 0
	mut ar := 0
	n := 2000
	for j in 0 .. n {
		l := rng.intn(nl) or { 0 }
		i := 4 + (rng.intn(cap / 2 - 4) or { 0 })
		s.stats_reset()
		lv, _ := s.doc_lookup(sfs_key(l * 1_000_000 + i), s.levels.len)
		assert lv == l, '${tag}: present key of level ${l}'
		pr += s.stats.capped_reads
		s.stats_reset()
		alv, _ := s.doc_lookup(sfs_addr(700_000_000 + j), s.levels.len)
		assert alv == -1
		ar += s.stats.capped_reads
	}
	s.stats = unsafe { nil }
	present := f64(pr) / f64(n)
	absent := f64(ar) / f64(n)
	println('P18X ${tag}: capped levels read a present key ${present:.3f} absent ${absent:.3f}')
	assert present <= 1.2, '${tag}: present ${present:.3f} (SFPREC bar 1.2)'
	assert absent <= 0.2, '${tag}: absent ${absent:.3f} (SFPREC bar 0.2)'
}

// the red: a stack opened beside the image an earlier open wrote hashes no
// key of its capped levels, covers them all, and answers as SFPREC
fn test_an_open_beside_the_stored_table_hashes_no_key_and_answers_as_sfprec() {
	sfs_on(true)
	defer {
		sfs_on(false)
	}
	dir := sfs_dir('open')
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 256
	nl := 40
	// the first open walks the levels (no image yet) and writes the image
	mut s0 := sfs_stack(cap, nl)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	assert s0.sfilt_covered() == nl
	sfs_check(mut s0, nl, cap, 'walked')
	mut imgs := (os.ls(dir) or { []string{} }).filter(it.starts_with(cxpack_sfilt_prefix + sfs_tag))
	assert imgs.len == 1, 'one CXSFLT02 image beside the stack: ${os.ls(dir) or { []string{} }}'
	s0.close()
	// the second open: the image, no key hashed
	mut s1 := sfs_stack(cap, nl)
	defer {
		s1.close()
	}
	k0 := sfs_scans()
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s1)
	scans := sfs_scans() - k0
	println('P18X open beside the image: keys hashed ${scans}')
	assert scans == 0, 'the open hashed ${scans} keys of levels the image covers'
	assert s1.sfilt_covered() == nl
	assert s1.sfilt.pt != unsafe { nil } && s1.sfilt.pt.stored > 0, 'the table is the stored image, read by pread'
	// no stored entry is in memory: only the fresh sub-table for later adds
	owned := sfp_bytes(s1.sfilt.pt)
	println('P18X stored ${s1.sfilt.pt.stored} B in the file, ${owned} B owned')
	assert owned < 256 * 1024, 'the opened table owns ${owned} B'
	p0 := stdatomic.load_u64(&g_sfs_preads)
	sfs_check(mut s1, nl, cap, 'stored')
	assert stdatomic.load_u64(&g_sfs_preads) > p0, 'lookups read the stored buckets'
}

// levels capped after the image was written: the open takes the image for
// the levels it names and hashes only the newer ones
fn test_an_open_hashes_only_the_levels_capped_after_the_image() {
	sfs_on(true)
	defer {
		sfs_on(false)
	}
	dir := sfs_dir('newer')
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 256
	mut s0 := sfs_stack(cap, 30)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	s0.close()
	// remove the key files: the newer levels must be walked, and only those
	for e in os.ls(dir) or { []string{} } {
		if e.starts_with(cxpack_sfilt_prefix + sfilt_keys_tag) {
			os.rm(os.join_path(dir, e)) or {}
		}
	}
	mut s1 := sfs_stack(cap, 34)
	defer {
		s1.close()
	}
	mut want := 0
	for l in 30 .. 34 {
		want += s1.levels[l].size()
	}
	k0 := sfs_scans()
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s1)
	scans := sfs_scans() - k0
	assert scans == u64(want), 'hashed ${scans} keys, the 4 newer levels hold ${want}'
	assert s1.sfilt_covered() == 34
	sfs_check(mut s1, 34, cap, 'image + 4 newer')
}

// a damaged image is never used: the open walks the levels and answers right
fn test_a_damaged_image_is_rejected_and_the_open_walks() {
	sfs_on(true)
	defer {
		sfs_on(false)
	}
	dir := sfs_dir('bad')
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 256
	nl := 24
	mut s0 := sfs_stack(cap, nl)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	s0.close()
	imgs := (os.ls(dir) or { []string{} }).filter(it.starts_with(cxpack_sfilt_prefix + sfs_tag))
	assert imgs.len == 1
	p := os.join_path(dir, imgs[0])
	mut b := os.read_bytes(p) or { panic(err) }
	b[b.len - 100] ^= 0x5a
	os.write_file_array(p, b) or { panic(err) }
	mut s1 := sfs_stack(cap, nl)
	defer {
		s1.close()
	}
	k0 := sfs_scans()
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s1)
	assert sfs_scans() - k0 > 0, 'a damaged image is not used'
	assert s1.sfilt.pt != unsafe { nil } && s1.sfilt.pt.stored == 0
	sfs_check(mut s1, nl, cap, 'damaged image, walked')
}

// a file store: writes over many cap events, a clean close, a reopen — the
// reopen hashes no key (refs and lineage) and every doc, alias and lineage
// head answers as without a filter
fn test_a_store_reopened_with_the_switch_hashes_no_key_and_answers_as_without_a_filter() {
	sfs_on(true)
	defer {
		sfs_on(false)
	}
	root := os.join_path(os.temp_dir(), 'cx_sfs_store_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut live := map[string]bool{}
	mut alias := map[string]string{}
	mut names := []string{}
	mut hashes := []string{}
	rand.seed([u32(2037), u32(18)])
	for round in 0 .. 2 {
		k0 := sfs_scans()
		h, mut ms := sfs_store_open(root)
		if round == 1 {
			// the test's cold cap (64) is set after the open, which capped
			// nothing at the default cap: its adopts are redone at the test's
			// cap, as an open at that cap makes them
			assert ms.cold != unsafe { nil }
			k1 := sfs_scans()
			store_sfilt_adopt(mut ms, ms.cold)
			k2 := sfs_scans()
			if ms.lin_cold != unsafe { nil } {
				store_sfilt_adopt_lin(mut ms, ms.lin_cold)
			}
			k3 := sfs_scans()
			// a background rebuild (sfp_rebuild_due: slots of merged-away
			// levels past an eighth of the keys, or too many sub-tables)
			// hashes on its own thread: said apart from the open's own
			rj := ms.cold.sfilt != unsafe { nil } && ms.cold.sfilt.job != unsafe { nil }
			lj := ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil }
				&& ms.lin_cold.sfilt.job != unsafe { nil }
			mut why := ''
			if ms.cold.sfilt != unsafe { nil } && ms.cold.sfilt.pt != unsafe { nil } {
				pt := ms.cold.sfilt.pt
				why += 'refs: dead ${ms.cold.pv.dead_keys} keys ${pt.nkeys} subs ${pt.subs.len} slots ${pt.sname.len} covered ${ms.cold.sfilt_covered()} image-names ${ms.cold.sfilt.written}; '
			}
			if ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil }
				&& ms.lin_cold.sfilt.pt != unsafe { nil } {
				pt := ms.lin_cold.sfilt.pt
				why += 'lineage: dead ${ms.lin_cold.pv.dead_keys} keys ${pt.nkeys} subs ${pt.subs.len} slots ${pt.sname.len} covered ${ms.lin_cold.cov.filter(it).len} image-names ${ms.lin_cold.sfilt.written}'
			}
			opened := k3 - k0
			println('P18X store reopen: keys hashed ${opened} (open ${k1 - k0}, refs adopt ${k2 - k1}, lineage adopt ${k3 - k2}); rebuild jobs refs ${rj} lineage ${lj}; ${why}; ${sfs_stats_line()}; ${sfopen_stats_line()}; last reject: ${g_sfs_reject_why}')
			if !rj && !lj {
				assert opened == 0, 'the reopen hashed ${opened} keys'
			} else {
				// a job's keys race the counter: the open's own adopts only
				assert k1 - k0 == 0, 'the open hashed ${k1 - k0} keys'
			}
			assert ms.cold.sfilt != unsafe { nil }, 'the reopen gave the refs stack no filter'
			assert ms.cold.sfilt.pt.stored > 0, 'the refs table is the stored image'
			if ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil } {
				assert ms.lin_cold.sfilt.pt.stored > 0, 'the lineage table is the stored image'
			}
			println('P18X store reopen: capped refs levels ${ms.cold.sfilt_covered()} lineage ${if ms.lin_cold != unsafe { nil } {
				ms.lin_cold.cov.filter(it).len
			} else {
				0
			}}')
			assert ms.cold.sfilt_covered() >= 3
		}
		for pass in [false, true] {
			sfs_switch_off(mut ms, pass)
			for k, want in live {
				assert store_has_root(ms, k) == want, 'round ${round} off=${pass}: ${k}'
			}
			for n in names {
				got := store_alias(ms, n) or { '' }
				assert got == alias[n] or { '' }, 'round ${round} off=${pass}: alias ${n}'
			}
		}
		sfs_switch_off(mut ms, false)
		if round == 1 {
			assert sfs_heads(mut ms, false) == sfs_heads(mut ms, true), 'lineage heads'
			sfs_switch_off(mut ms, false)
			sfs_call(h, 'store-close', [])
			break
		}
		for i in 0 .. 4000 {
			op := rand.intn(10) or { 0 }
			if op < 6 || hashes.len == 0 {
				k := sfs_put(h, round * 100_000 + i)
				hashes << k
				live[k] = true
			} else if op < 7 {
				k := hashes[rand.intn(hashes.len) or { 0 }]
				if live[k] {
					sfs_call(h, 'store-delete-doc', [store_str(k)])
					live[k] = false
				}
			} else if op < 9 {
				n := 'a/${rand.intn(400) or { 0 }}'
				k := hashes[rand.intn(hashes.len) or { 0 }]
				if live[k] {
					sfs_call(h, 'store-set-alias', [store_str(n), store_str(k)])
					alias[n] = k
					if n !in names {
						names << n
					}
				}
			} else if names.len > 0 {
				n := names[rand.intn(names.len) or { 0 }]
				if n in alias {
					sfs_call(h, 'store-delete-alias', [store_str(n)])
					alias.delete(n)
				}
			}
		}
		store_fold_quiesce_root(ms.root)
		sfs_call(h, 'store-close', [])
		sfilt_bg_wait()
	}
}
