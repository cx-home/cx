module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os
import rand
import sync.stdatomic
import time

// store.md §10.1 "The stack filter" (cx-platform-store#26; owner decisions
// 107 (a) and 112 (a)). Levels that reached the merge cap never merge again,
// so a key no level holds paid one probe per capped level. One Bloom filter
// over every capped level's doc keys, alias names and removals is probed once
// before the covered levels; it never rules out a key a covered level holds
// or removes, and it is stored beside the levels (CXSFLT01), used at open when
// its digest names a prefix of the capped levels, else rebuilt.

fn sft_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn sft_level(seed int, n int, dead_docs []string, dead_alias []string) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  if k % 7 == 0 { 'ref/${k}' } else { sft_addr(k) }
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: sft_addr(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, dead_docs, dead_alias, docs.len,
		als.len)
	return cold_refs_mem(img, 'sft-${seed}') or { panic(err) }
}

fn sflt_key(k int) string {
	return if k % 7 == 0 { 'ref/${k}' } else { sft_addr(k) }
}

// twenty capped levels (each at least half the cap) and three small ones above
fn sft_stack(cap int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. 23 {
		n := if l < 20 { cap / 2 + l } else { 40 }
		// every fourth capped level removes two keys of the level below it
		mut dd := []string{}
		mut da := []string{}
		if l > 0 && l % 4 == 0 {
			dd << sflt_key((l - 1) * 1_000_000 + 1)
			dd << sflt_key((l - 1) * 1_000_000 + 2)
			da << 'a/${(l - 1) * 1_000_000 + 3}'
		}
		levels << sft_level(l, n, dd, da)
		names << 'sft-${l}'
		sums << '${l}'
	}
	return cold_stack_of(levels, names, sums)
}

// test 2: a new key against 20 capped levels reads the stack filter once and
// no capped level
fn test_a_new_key_reads_the_stack_filter_once_and_no_capped_level() {
	cap := 512
	mut s := sft_stack(cap)
	defer {
		s.close()
	}
	s.sfilt_cover(cap)
	assert s.sfilt != unsafe { nil }, 'the stack keeps a filter over its capped levels'
	assert s.sfilt_covered() == 20, 'the twenty levels at half the cap or more are covered, not the three above'
	mut ruled_out := 0
	for i in 0 .. 2000 {
		s.stats_reset()
		lv, _ := s.doc_lookup(sft_addr(900_000_000 + i), s.levels.len)
		assert lv == -1
		assert s.stats.sfilt_probes == 1, 'one stack filter probe a lookup, not ${s.stats.sfilt_probes}'
		if s.stats.capped_reads == 0 {
			ruled_out++
		}
		s.stats_reset()
		assert !s.alias_has('a/new/${i}')
		assert s.stats.sfilt_probes == 1
	}
	// 10 bits a key, 7 probes: about 1 % of the absent keys pass the filter
	assert ruled_out >= 1940, 'the stack filter ruled out ${ruled_out} of 2000 new keys'
	// the three small levels above the cap are read with their own filters,
	// as before
	s.stats_reset()
	s.doc_lookup(sft_addr(900_000_001), s.levels.len)
	assert s.stats.level_reads == 3
}

// test 1 at the stack: every doc, alias and removal answers as it does with
// the filter switched off — keys held by covered levels, keys a covered level
// removes, keys above the cap and keys no level holds
fn test_the_stack_filter_answers_every_key_as_the_stack_without_it() {
	cap := 512
	mut s := sft_stack(cap)
	defer {
		s.close()
	}
	mut keys := []string{}
	mut names := []string{}
	for l in 0 .. 23 {
		for i in [0, 1, 2, 3, 4, 5, 6, 7, 100, 255, 256, 270] {
			keys << sflt_key(l * 1_000_000 + i)
			names << 'a/${l * 1_000_000 + i}'
		}
	}
	for _ in 0 .. 10_000 {
		k := (rand.intn(23) or { 0 }) * 1_000_000 + (rand.intn(600) or { 0 })
		keys << sflt_key(k)
		names << 'a/${k}'
	}
	mut want_d := [][]int{}
	mut want_a := [][]int{}
	for k in keys {
		lv, rec := s.doc_lookup(k, s.levels.len)
		want_d << [lv, rec]
	}
	for n in names {
		lv, rec := s.alias_lookup(n, s.levels.len)
		want_a << [lv, rec]
	}
	s.sfilt_cover(cap)
	for i, k in keys {
		lv, rec := s.doc_lookup(k, s.levels.len)
		assert [lv, rec] == want_d[i], '${k}'
	}
	for i, n in names {
		lv, rec := s.alias_lookup(n, s.levels.len)
		assert [lv, rec] == want_a[i], '${n}'
	}
	// a key a covered level removes reads absent with the filter on
	lv, _ := s.doc_lookup(sflt_key(3_000_000 + 1), s.levels.len)
	assert lv == -1
	assert !s.alias_has('a/${7_000_000 + 3}')
}

// test 3: the image round-trips; deleted, truncated, one byte flipped, or
// naming capped levels that are not a prefix of the stack's, the open
// rebuilds and answers the same
//
// cx-private#2037 L1-B: this image is the Bloom filter's (CXSFLT01), the
// store's image only with the precise table off — sfilt_adopt_at opens it
// under !sfp_switch(); with CX_2037_SFPREC=1 the stack's filter is a precise
// table (f.pt, no Bloom words: sfilt_encode writes zero bits, which
// sfilt_decode refuses) and sfilt_write hands it to sfs_write (CXSFLT02/04).
// So the test pins that switch set; its twin below asserts the same contract
// of the stored precise table under the landing switches (SFPREC + SFSMALL).
fn test_a_stale_or_damaged_filter_image_is_rebuilt_and_answers_the_same() {
	prev := sft_pin('0', '0')
	defer {
		sft_pin(prev[0], prev[1])
	}
	cap := 512
	mut s := sft_stack(cap)
	defer {
		s.close()
	}
	s.sfilt_cover(cap)
	img := sfilt_encode(s.sfilt)
	assert img.len > 8 && img[..8].bytestr() == 'CXSFLT01'
	capped := s.names[..20].clone()
	// whole and current: used as stored
	sf := sfilt_decode(img, capped) or { panic('a whole image naming the capped levels opens') }
	assert sf.covered.len == 20
	// a prefix: used, the later capped levels inserted at the open
	s5 := sfilt_build(s.levels[..15], s.names[..15])
	pimg := sfilt_encode(s5)
	pf := sfilt_decode(pimg, capped) or { panic('an image over a prefix of the capped levels opens') }
	assert pf.covered.len == 15
	// damaged or stale: refused, so the open rebuilds from the levels
	mut flipped := img.clone()
	flipped[img.len / 2] ^= 0x40
	assert sfilt_decode(flipped, capped) == none, 'a flipped byte fails its block CRC'
	assert sfilt_decode(img[..img.len - 9], capped) == none, 'a truncated image'
	mut magic := img.clone()
	magic[7] = `2`
	assert sfilt_decode(magic, capped) == none, 'another magic'
	mut other := capped.clone()
	other[3] = 'sft-x'
	assert sfilt_decode(img, other) == none, 'an image naming a list that is not a prefix'
	// the store-level round trip: the file beside the levels, rebuilt when
	// missing or damaged, every lookup the same
	root := os.join_path(os.temp_dir(), 'cx_sft_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	for case in ['whole', 'missing', 'truncated', 'flipped'] {
		path := os.join_path(root, cxpack_sfilt_prefix + '00000001')
		os.write_file_array(path, img) or { panic(err) }
		match case {
			'missing' { os.rm(path) or {} }
			'truncated' { os.write_file_array(path, img[..img.len / 3]) or { panic(err) } }
			'flipped' { os.write_file_array(path, flipped) or { panic(err) } }
			else {}
		}

		got := sfilt_open(root, capped, s.levels[..20])
		assert got.covered.len == 20, case
		assert got.rebuilt == (case != 'whole'), case
		for i in 0 .. 500 {
			k := sflt_key((i % 20) * 1_000_000 + i % 256)
			assert sfilt_has(got, cold_key_hash(k, cxstore.address_digest(k) or { []u8{} })), '${case}: ${k}'
		}
	}
}

// sft_pin sets CX_2037_SFPREC / CX_2037_SFSMALL and answers the values they
// had (read at each use, so a test can pin its switch set and restore it)
fn sft_pin(prec string, small string) []string {
	prev := [os.getenv('CX_2037_SFPREC'), os.getenv('CX_2037_SFSMALL')]
	os.setenv('CX_2037_SFPREC', prec, true)
	os.setenv('CX_2037_SFSMALL', small, true)
	return prev
}

fn sft_clear(root string) {
	for e in os.ls(root) or { []string{} } {
		os.rm(os.join_path(root, e)) or {}
	}
}

// sft_sfs_image — the stored precise table an open of the first `n` levels
// of the stack writes beside them: its file name and bytes
fn sft_sfs_image(root string, cap int, n int) (string, []u8) {
	sft_clear(root)
	mut s := sft_stack(cap)
	defer {
		s.close()
	}
	mut sub := cold_stack_of(s.levels[..n], s.names[..n], s.sums[..n])
	sfilt_adopt_at(root, cxpack_sfilt_prefix, cap, unsafe { nil }, sub)
	sfilt_bg_wait()
	if sub.sfilt != unsafe { nil } {
		sfilt_job_wait(sub.sfilt.job)
	}
	imgs := (os.ls(root) or { []string{} }).filter(it.starts_with(cxpack_sfilt_prefix + sfs_tag)
		&& !it.contains('.tmp'))
	assert imgs.len == 1, 'one stored table beside ${n} capped levels: ${os.ls(root) or {
		[]string{}
	}}'
	b := os.read_bytes(os.join_path(root, imgs[0])) or { panic(err) }
	assert b.len > 8 && (b[..8].bytestr() == sfs_magic || b[..8].bytestr() == sfs_magic_blk)
	return imgs[0], b
}

// test 3 under the landing switches (CX_2037_SFPREC=1 CX_2037_SFSMALL=1;
// cx-private#2037 L1-B): the stored precise table beside the levels — whole
// and current: used, no key of a level it names hashed; over a prefix of the
// capped levels: used, only the later capped levels hashed; missing,
// truncated, one byte flipped, or naming capped levels that are not a
// prefix: not used, the open walks every capped level — and every lookup
// answers as the stack without a filter
fn test_a_stale_or_damaged_stored_table_is_walked_and_answers_the_same_sfsmall() {
	prev := sft_pin('1', '1')
	defer {
		sft_pin(prev[0], prev[1])
	}
	cap := 512
	root := os.join_path(os.temp_dir(), 'cx_sft_sfs_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	wname, whole := sft_sfs_image(root, cap, 20)
	pname, pre := sft_sfs_image(root, cap, 15)
	mut flipped := whole.clone()
	flipped[flipped.len - 100] ^= 0x5a
	mut keys := []string{}
	mut names := []string{}
	for l in 0 .. 23 {
		for i in [0, 1, 2, 3, 4, 5, 6, 7, 100, 255, 256, 270] {
			keys << sflt_key(l * 1_000_000 + i)
			names << 'a/${l * 1_000_000 + i}'
		}
	}
	for _ in 0 .. 2000 {
		k := (rand.intn(23) or { 0 }) * 1_000_000 + (rand.intn(600) or { 0 })
		keys << sflt_key(k)
		names << 'a/${k}'
	}
	for case in ['whole', 'prefix', 'missing', 'truncated', 'flipped', 'other'] {
		sft_clear(root)
		match case {
			'whole', 'other' { os.write_file_array(os.join_path(root, wname), whole) or {
					panic(err)
				} }
			'prefix' { os.write_file_array(os.join_path(root, pname), pre) or { panic(err) } }
			'truncated' { os.write_file_array(os.join_path(root, wname), whole[..whole.len / 3]) or {
					panic(err)
				} }
			'flipped' { os.write_file_array(os.join_path(root, wname), flipped) or { panic(err) } }
			else {}
		}

		mut s := sft_stack(cap)
		if case == 'other' {
			s.names[3] = 'sft-x'
		}
		mut want := u64(0)
		for l in 0 .. 20 {
			if case == 'whole' || (case == 'prefix' && l < 15) {
				continue
			}
			want += u64(s.levels[l].size())
		}
		k0 := stdatomic.load_u64(&g_sfp_key_scans)
		r0 := stdatomic.load_u64(&g_sfs_rejects)
		sfilt_adopt_at(root, cxpack_sfilt_prefix, cap, unsafe { nil }, s)
		scans := stdatomic.load_u64(&g_sfp_key_scans) - k0
		rejects := stdatomic.load_u64(&g_sfs_rejects) - r0
		println('L1-B sfsmall ${case}: keys hashed ${scans} (want ${want}) rejects ${rejects} rebuilt ${s.sfilt.rebuilt}')
		assert s.sfilt != unsafe { nil } && s.sfilt.pt != unsafe { nil }, '${case}: the precise table'
		assert s.sfilt_covered() == 20, case
		assert scans == want, '${case}: hashed ${scans} keys, want ${want}'
		used := case in ['whole', 'prefix']
		assert s.sfilt.rebuilt == !used, case
		if case in ['truncated', 'flipped', 'other'] {
			assert rejects >= 1, '${case}: the stored table is refused (${g_sfs_reject_why})'
		}
		for k in keys {
			s.sfilt_off = true
			lv0, rec0 := s.doc_lookup(k, s.levels.len)
			s.sfilt_off = false
			lv1, rec1 := s.doc_lookup(k, s.levels.len)
			assert [lv1, rec1] == [lv0, rec0], '${case}: ${k}'
		}
		for n in names {
			s.sfilt_off = true
			lv0, rec0 := s.alias_lookup(n, s.levels.len)
			s.sfilt_off = false
			lv1, rec1 := s.alias_lookup(n, s.levels.len)
			assert [lv1, rec1] == [lv0, rec0], '${case}: ${n}'
		}
		lv, _ := s.doc_lookup(sflt_key(3_000_000 + 1), s.levels.len)
		assert lv == -1, '${case}: a key a covered level removes'
		sfilt_bg_wait()
		s.close()
	}
}

// the store-level tests: a file store with the merge cap lowered so the
// history caps several times
fn sft_open(root string) (cx.Node, &MemStore) {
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

fn sft_put(h cx.Node, i int) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str('[row n="${i}"]')]) or {
		panic('put')
	}
	assert !is_err_value(r), render_canonical(r)
	return store_arg_str(r) or { panic('hash') }
}

fn sft_call(h cx.Node, verb string, args []cx.Node) {
	mut a := [h]
	a << args
	r := store_stdlib_builtin_inner(verb, a) or { panic(verb) }
	assert !is_err_value(r), '${verb}: ${render_canonical(r)}'
}

// test 1: ten thousand random puts, deletes and alias sets and removals
// across at least three cap events — every doc, alias and lineage-head answer
// equals the answer with the filter switched off, and the model's
fn test_ten_thousand_random_writes_answer_as_without_the_stack_filter() {
	root := os.join_path(os.temp_dir(), 'cx_sft_rand_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, mut ms := sft_open(root)
	mut live := map[string]bool{}
	mut hashes := []string{}
	mut alias := map[string]string{}
	mut names := []string{}
	rand.seed([u32(26), u32(112)])
	for i in 0 .. 10_000 {
		op := rand.intn(10) or { 0 }
		if op < 5 || hashes.len == 0 {
			k := sft_put(h, i)
			hashes << k
			live[k] = true
		} else if op < 6 {
			k := hashes[rand.intn(hashes.len) or { 0 }]
			if live[k] {
				sft_call(h, 'store-delete-doc', [store_str(k)])
				live[k] = false
			}
		} else if op < 9 {
			n := 'a/${rand.intn(400) or { 0 }}'
			k := hashes[rand.intn(hashes.len) or { 0 }]
			if live[k] {
				sft_call(h, 'store-set-alias', [store_str(n), store_str(k)])
				alias[n] = k
				if n !in names {
					names << n
				}
			}
		} else if names.len > 0 {
			n := names[rand.intn(names.len) or { 0 }]
			if n in alias {
				sft_call(h, 'store-delete-alias', [store_str(n)])
				alias.delete(n)
			}
		}
	}
	store_fold_quiesce_root(ms.root)
	assert ms.cold != unsafe { nil } && ms.cold.sfilt != unsafe { nil }, 'the store keeps a stack filter'
	assert ms.cold.sfilt_covered() >= 3, 'at least three capped levels (${ms.cold.sfilt_covered()})'
	heads_off := sft_heads(mut ms, true)
	for pass in [false, true] {
		sft_switch(mut ms, pass)
		for k, want in live {
			assert store_has_root(ms, k) == want, 'filter off=${pass}: ${k}'
		}
		for n in names {
			got := store_alias(ms, n) or { '' }
			assert got == alias[n] or { '' }, 'filter off=${pass}: alias ${n}'
		}
		assert sft_heads(mut ms, pass) == heads_off, 'filter off=${pass}: lineage heads'
	}
	sft_switch(mut ms, false)
}

// the filter switched off: every lookup reads every level, as before it
fn sft_switch(mut ms MemStore, off bool) {
	if ms.cold != unsafe { nil } {
		mut c := ms.cold
		c.sfilt_off = off
	}
	if ms.lin_cold != unsafe { nil } {
		mut l := ms.lin_cold
		l.sfilt_off = off
	}
}

fn sft_heads(mut ms MemStore, off bool) map[string]i64 {
	sft_switch(mut ms, off)
	mut out := map[string]i64{}
	for k, _ in store_adv_heads(ms) {
		out[k] = store_adv_head(ms, k)
	}
	return out
}

// test 5: an alias set, removed and set again continues its lineage at
// head + 1 through the lineage filter, after its stream's acts capped
fn test_an_alias_set_removed_and_set_again_continues_its_lineage_through_the_filter() {
	root := os.join_path(os.temp_dir(), 'cx_sft_lin_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, mut ms := sft_open(root)
	k0 := sft_put(h, 0)
	sft_call(h, 'store-set-alias', [store_str('kept'), store_str(k0)])
	sft_call(h, 'store-delete-alias', [store_str('kept')])
	// enough history after it that its acts sit in a capped segment
	for i in 1 .. 1500 {
		k := sft_put(h, i)
		sft_call(h, 'store-set-alias', [store_str('n/${i}'), store_str(k)])
	}
	store_fold_quiesce_root(ms.root)
	assert ms.lin_cold != unsafe { nil } && ms.lin_cold.sfilt != unsafe { nil }, 'the lineage keeps a stack filter'
	mut key := ''
	mut before := i64(-1)
	for k, v in store_adv_heads(ms) {
		if k.contains('kept') {
			key = k
			before = v
		}
	}
	assert key != '', 'the alias has a lineage stream'
	assert store_adv_head(ms, key) == before
	sft_call(h, 'store-set-alias', [store_str('kept'), store_str(k0)])
	assert store_adv_head(ms, key) == before + 1, 'the third act continues at head + 1'
}

// test 4: four writer and four reader threads on one root, the cap forced
// low: no lookup ever reads absent for a key that is present
fn test_four_writers_and_four_readers_never_read_a_present_key_absent() {
	root := os.join_path(os.temp_dir(), 'cx_sft_thr_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h, mut ms := sft_open(root)
	mut present := []string{}
	for i in 0 .. 800 {
		present << sft_put(h, i)
	}
	store_fold_quiesce_root(ms.root)
	mut ths := []thread int{}
	for w in 0 .. 4 {
		ths << spawn fn (h cx.Node, w int) int {
			for i in 0 .. 600 {
				sft_put(h, 10_000 * (w + 1) + i)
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
	assert ms.cold.sfilt_covered() >= 3
}

// store.md §10.1 Sizing and "Several writers": when the filter's keys pass its
// capacity, the adopt that passes it sets the newly capped levels' keys in the
// current filter (bits only added) and a background job builds one twice the
// size from a snapshot of the capped levels — the adopt builds nothing under
// the op-lock. A later adopt takes the finished build: it first inserts every
// level capped since the snapshot, then swaps. Every key answers as without
// the filter before, during and after.
fn sflt_capped_stack(cap int, ncapped int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. ncapped {
		levels << sft_level(l, cap / 2 + l, []string{}, []string{})
		names << 'sft-${l}'
		sums << '${l}'
	}
	levels << sft_level(900 + ncapped, 40, []string{}, []string{})
	names << 'sft-top-${ncapped}'
	sums << 'top'
	return cold_stack_of(levels, names, sums)
}

fn sflt_answers_as_without(mut s ColdStack, nlevels int) {
	mut keys := []string{}
	for l in 0 .. nlevels {
		for i in [0, 1, 2, 3, 5, 100, 255, 256, 270] {
			keys << sflt_key(l * 1_000_000 + i)
		}
	}
	for i in 0 .. 500 {
		keys << sft_addr(800_000_000 + i)
	}
	for k in keys {
		s.sfilt_off = true
		lv0, rec0 := s.doc_lookup(k, s.levels.len)
		s.sfilt_off = false
		lv1, rec1 := s.doc_lookup(k, s.levels.len)
		assert [lv1, rec1] == [lv0, rec0], '${k}'
	}
}

fn test_the_doubling_rebuild_runs_as_a_background_job_adopted_at_a_later_adopt() {
	// cx-private#2037 L1-B: pinned to the Bloom filter (CX_2037_SFPREC=0): the
	// Bloom filter's capacity doubling; the precise table has no capacity to pass
	// (sub-tables grow) — its adopt-path contract is store_sfprep_2037_test
	prev := sft_pin('0', '0')
	defer {
		sft_pin(prev[0], prev[1])
	}
	cap := 512
	mut s1 := sflt_capped_stack(cap, 4)
	mut s2 := sflt_capped_stack(cap, 12)
	mut s3 := sflt_capped_stack(cap, 14)
	defer {
		s1.close()
		s2.close()
		s3.close()
	}
	s1.sfilt_cover(cap)
	f1 := s1.sfilt
	assert f1 != unsafe { nil }
	mut rec4 := 0
	for i in 0 .. 4 {
		rec4 += s1.levels[i].size()
	}
	assert f1.capacity == 2 * rec4, 'the first build is sized for twice the capped records'
	assert f1.job == unsafe { nil }
	// the adopt that passes the capacity: the same filter takes the eight new
	// levels' keys and a doubling job starts; nothing is rebuilt inline
	s2.sfilt = s1.sfilt
	s2.sfilt_cover(cap)
	assert voidptr(s2.sfilt) == voidptr(f1), 'the adopt that passes the capacity keeps the current filter (no build under the op-lock)'
	assert f1.capacity == 2 * rec4, 'the current filter keeps its size until the doubled one is adopted'
	assert f1.nkeys > f1.capacity
	assert f1.job != unsafe { nil }, 'a background job builds the doubled filter'
	assert s2.sfilt_covered() == 12, 'every capped level is covered at once (bits only added)'
	sflt_answers_as_without(mut s2, 13)
	s2.stats_reset()
	lv, _ := s2.doc_lookup(sft_addr(700_000_001), s2.levels.len)
	assert lv == -1
	assert s2.stats.sfilt_probes == 1
	job := f1.job
	for stdatomic.load_u64(&job.done) == 0 {
		time.sleep(time.millisecond)
	}
	mut rec12 := 0
	for i in 0 .. 12 {
		rec12 += s2.levels[i].size()
	}
	assert job.out.capacity == 2 * rec12, 'the job builds one sized for twice the snapshot capped records'
	assert job.out.covered.len == 12
	// a later adopt with two more capped levels takes the finished build:
	// first the levels capped since the snapshot, then the swap
	s3.sfilt = s2.sfilt
	s3.sfilt_cover(cap)
	f3 := s3.sfilt
	assert voidptr(f3) != voidptr(f1), 'the finished build is adopted'
	assert voidptr(f3) == voidptr(job.out)
	assert f3.capacity == 2 * rec12
	assert f3.covered == ['sft-0', 'sft-1', 'sft-2', 'sft-3', 'sft-4', 'sft-5', 'sft-6', 'sft-7',
		'sft-8', 'sft-9', 'sft-10', 'sft-11', 'sft-12', 'sft-13'], 'the levels capped since the snapshot are inserted'
	assert s3.sfilt_covered() == 14
	assert f3.gen == f1.gen, 'the image generations continue'
	assert f3.written == 0, 'the adopted build is due for its image'
	assert f3.job == unsafe { nil }
	assert f1.job == unsafe { nil }
	sflt_answers_as_without(mut s3, 15)
	// readers on the older stack stay correct on the old filter
	sflt_answers_as_without(mut s2, 13)
}

// the process's resident set, KiB (ps answers it the same on macOS and Linux)
fn sflt_rss_kb() int {
	r := os.execute('ps -o rss= -p ${os.getpid()}')
	return r.output.trim_space().int()
}

// a capped level of `n` docs and `n` aliases, written to `dir` and mapped
// as a level is (cold_refs_open); keys and names long, so the image is large
// beside its key count
fn sflt_mapped_level(dir string, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	pad := 'x'.repeat(200)
	for i in 0 .. n {
		docs << ColdDoc{
			key:  'ref/${pad}/${i:08}'
			root: []u8{len: 32, init: u8(i)}
		}
		als << ColdAlias{
			name:  'a/${pad}/${i:08}'
			value: 'ref/${pad}/${i:08}'
		}
	}
	mut img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{},
		docs.len, als.len)
	path := os.join_path(dir, 'sflt-mapped-level')
	os.write_file_array(path, img) or { panic(err) }
	sum := '${u32(cold_u32(img, img.len - 4)):08x}'
	unsafe { img.free() }
	return cold_refs_open(path, sum) or { panic(err) }
}

// store.md §10.1 "The stack filter", Sizing (cx-platform-store#26: "Peak RSS
// is bounded by the batch size, not N"): the walk that sets a capped level's
// keys reads the level through a mapping of its own, released when the walk
// ends, and hashes each key where it lies — the level's pages do not stay in
// the process's resident set for the level's life, and the walk leaves no
// copy of the keys behind. Red on the branch before it: the walk read the
// level's own mapping (every page resident from then on) and copied every key.
fn test_the_key_walk_leaves_a_mapped_level_out_of_the_resident_set() {
	dir := os.join_path(os.temp_dir(), 'cx_sflt_rss_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := sflt_mapped_level(dir, 60_000)
	img_kb := int(os.file_size(os.join_path(dir, 'sflt-mapped-level')) / 1024)
	assert img_kb > 20_000, 'the level image is large (${img_kb} KiB)'
	mut s := cold_stack_of([lvl], ['sflt-mapped-level'], ['0'])
	defer {
		s.close()
	}
	cap := lvl.size()
	before := sflt_rss_kb()
	before_alloc := gc_total_allocated()
	assert before_alloc > 0, 'the tests run under the collector (-gc e)'
	s.sfilt_cover(cap)
	allocated := int((gc_total_allocated() - before_alloc) / 1024)
	after := sflt_rss_kb()
	assert s.sfilt_covered() == 1
	grew := after - before
	assert grew < img_kb / 4, 'the key walk grew the resident set by ${grew} KiB for a ${img_kb} KiB level (the level stays out of it)'
	assert allocated < img_kb / 4, 'the key walk allocated ${allocated} KiB for a ${img_kb} KiB level (no copy of a key)'
	// and the filter holds every key the level answers for
	pad := 'x'.repeat(200)
	for i in [0, 1, 777, 31_000, 59_999] {
		k := 'ref/${pad}/${i:08}'
		assert sfilt_has(s.sfilt, cold_key_hash(k, cxstore.address_digest(k) or { []u8{} }))
		assert sfilt_has(s.sfilt, cold_name_hash('a/${pad}/${i:08}'))
	}
}

// store.md §10.1 "The stack filter", Memory (cx-platform-store#26: "Peak RSS
// is bounded by the batch size, not N"): a level the stack keeps across a
// commit is renewed at the adopt once its mapping is a second old — mapped
// afresh over the same addresses — so the pages lookups touched over the
// level's life leave the process's resident set. Red on the branch before
// it: a capped level's own mapping kept every page a lookup touched for the
// level's life (3,000,000 rows: 98 MB of the levels' pages resident, the
// oldest levels the most).
fn test_an_adopt_renews_a_kept_level_so_the_pages_lookups_touched_leave_the_resident_set_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	dir := os.join_path(os.temp_dir(), 'cx_sflt_renew_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := sflt_mapped_level(dir, 60_000)
	img_kb := int(os.file_size(os.join_path(dir, 'sflt-mapped-level')) / 1024)
	assert img_kb > 20_000, 'the level image is large (${img_kb} KiB)'
	mut ms := &MemStore{}
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['sflt-mapped-level'], ['0']))
	before := sflt_rss_kb()
	// every block read through the level's own mapping, as lookups read it
	// over the level's life
	lvl.im.ensure(0, lvl.im.body)
	touched := sflt_rss_kb() - before
	assert touched > img_kb / 2, 'reading the level made ${touched} KiB of its ${img_kb} KiB resident'
	time.sleep(1100 * time.millisecond)
	// the next commit's stack keeps the level
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['sflt-mapped-level'], ['0']))
	kept := sflt_rss_kb() - before
	assert kept < img_kb / 4, 'after the adopt ${kept} KiB of the kept level stayed resident (${touched} KiB touched, a ${img_kb} KiB level)'
	// the level answers as before, through the renewed mapping
	pad := 'x'.repeat(200)
	for i in [0, 1, 777, 31_000, 59_999] {
		assert lvl.doc_find('ref/${pad}/${i:08}') >= 0
	}
	assert lvl.doc_find('ref/${pad}/${60_000:08}') < 0
	mut c := ms.cold
	c.close()
}

// store.md §10.1 "The stack filter", On disk: the image is written a block at
// a time, never as a copy of the whole filter in memory; the bytes are the
// CXSFLT01 image as before (sfilt_encode). Red on the branch before it: the
// write built the whole image in memory first.
fn test_the_filter_image_streams_to_its_file_without_a_copy_of_the_words() {
	// cx-private#2037 L1-B: pinned to the Bloom filter (CX_2037_SFPREC=0): the
	// CXSFLT01 words streamed; the precise table's image is sfs_stream's
	// (CXSFLT02/04) — store_sfsmall_2037_test and the SFSMALL twin of test 3 above
	prev := sft_pin('0', '0')
	defer {
		sft_pin(prev[0], prev[1])
	}
	dir := os.join_path(os.temp_dir(), 'cx_sflt_img_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut f := sfilt_new(24_000_000)
	for i in 0 .. f.words.len {
		f.words[i] = u64(i) * 0x9e3779b97f4a7c15
	}
	f.nkeys = 1234
	f.covered = ['l-1', 'l-2']
	f.cov = {
		'l-1': true
		'l-2': true
	}
	words_kb := f.words.len * 8 / 1024
	assert words_kb > 25_000
	// the collector's allocation meter (monotone: a collection does not dip it)
	before := gc_total_allocated()
	assert before > 0, 'the tests run under the collector (-gc e)'
	sfilt_write(mut f, dir, cxpack_sfilt_prefix)
	allocated := int((gc_total_allocated() - before) / 1024)
	assert allocated < words_kb / 4, 'writing the image allocated ${allocated} KiB for ${words_kb} KiB of words'
	got := os.read_bytes(os.join_path(dir, cxpack_sfilt_prefix + '${f.gen:08}')) or { panic(err) }
	assert got == sfilt_encode(f), 'the streamed image is the CXSFLT01 image byte for byte'
	back := sfilt_decode(got, ['l-1', 'l-2']) or { panic('the streamed image opens') }
	assert back.words == f.words
	assert back.nkeys == 1234
}

// cx-platform-store#26 (store.md §10.1 Memory: the filter's words are its one
// lasting cost, counted once). The words lived on the collector's heap, so
// the collector's goal — the live set plus as much again — grew by twice the
// words: at 10,000,000 rows 67 MB of words (keys 44.4 + lineage 22.2) took the
// marked set from about 20 to 85 MB and the goal to 170 MB, and the bulk
// load's peak RSS grew 383 -> 547 MB from 1M to 10M rows. A filter's words are
// held outside the collector's heap: building a 20 MB filter leaves the
// collector's committed heap where it was, and the filter answers as before.
fn test_the_stack_filter_words_are_held_outside_the_collectors_heap_26() {
	// cx-private#2037 L1-B: pinned to the Bloom filter (CX_2037_SFPREC=0): the
	// Bloom words' buffer; the precise table counts its sub-tables' bytes —
	// store_sfprec_2037_test 'the precise table counts its bytes'
	prev := sft_pin('0', '0')
	defer {
		sft_pin(prev[0], prev[1])
	}
	gc_collect()
	before := i64(gc_memory_use())
	mut f := sfilt_new(16_000_000) // 16 M keys x 10 bits = 20 MB of words
	assert f.words.len * 8 >= 19 * 1024 * 1024
	for i in 0 .. 100_000 {
		f.add(u64(i) * u64(0x9E3779B97F4A7C15))
	}
	gc_collect()
	grown := i64(gc_memory_use()) - before
	assert grown < 4 * 1024 * 1024, 'the collector heap grew ${grown / 1024 / 1024} MB for a filter of ${f.words.len * 8 / 1024 / 1024} MB of words'
	for i in 0 .. 100_000 {
		assert sfilt_has(f, u64(i) * u64(0x9E3779B97F4A7C15))
	}
	sfilt_words_release(mut f)
}

// store.md §10.1 "The stack filter", Memory (cx-platform-store#26: "Peak RSS
// is bounded by the batch size, not N"): a level the stack keeps is renewed
// at every adopt — each commit's batch — not once its mapping is a second
// old. Past the merge cap every capped level stays; a key the stack filter
// cannot rule out (about one in a thousand) probes each capped level's own
// filter, so in a second of a bulk load every capped level's filter blocks
// were touched and stayed resident: at 10,000,000 rows 77 levels and 77
// lineage segments, 28-98 MB of mapped pages, growing with the level count.
// Renewed at each adopt, what stays is what one batch touched. Red on 26-one
// before it: an adopt inside the second kept every page.
fn test_every_adopt_renews_a_kept_level_not_once_a_second_26() {
	// the mapped mode's renewals (cx-private#2037 M1: cold-cache-mb 0)
	ccm0 := cold_cache_set_mb(0)
	defer {
		cold_cache_set_mb(ccm0)
	}
	dir := os.join_path(os.temp_dir(), 'cx_sflt_renew_each_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lvl := sflt_mapped_level(dir, 60_000)
	img_kb := int(os.file_size(os.join_path(dir, 'sflt-mapped-level')) / 1024)
	assert img_kb > 20_000, 'the level image is large (${img_kb} KiB)'
	mut ms := &MemStore{}
	store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['sflt-mapped-level'], ['0']))
	base := sflt_rss_kb()
	mut kept_max := 0
	for batch in 0 .. 3 {
		// one batch's reads touch every block of the level
		lvl.im.ensure(0, lvl.im.body)
		if batch == 0 {
			touched := sflt_rss_kb() - base
			assert touched > img_kb / 2, 'reading the level made ${touched} KiB of its ${img_kb} KiB resident'
		}
		// the batch's commit adopts the next stack at once (no second passes)
		store_refs_adopt_cold(mut ms, cold_stack_of([lvl], ['sflt-mapped-level'], ['0']))
		kept := sflt_rss_kb() - base
		if kept > kept_max {
			kept_max = kept
		}
	}
	assert kept_max < img_kb / 4, 'after an adopt inside the second ${kept_max} KiB of the kept level stayed resident (a ${img_kb} KiB level)'
	pad := 'x'.repeat(200)
	for i in [0, 1, 777, 31_000, 59_999] {
		assert lvl.doc_find('ref/${pad}/${i:08}') >= 0
	}
	mut c := ms.cold
	c.close()
}

// store.md §10.1 "The stack filter", Memory (cx-platform-store#26): a filter's
// words, let go by their last holder, leave the process's resident set. They
// were C memory from calloc and went back with free, and the allocator kept
// freed blocks of this size for reuse, resident: at 10,000,000 rows 39 MB of
// freed filter words (the doubled builds' predecessors) stayed in the
// process beside the 57.6 MB in use. Red on 26-one before it: freeing a 20 MB
// filter left its pages resident.
fn test_a_filters_words_leave_the_resident_set_when_let_go_26() {
	// cx-private#2037 L1-B: pinned to the Bloom filter (CX_2037_SFPREC=0): the
	// Bloom words' buffer; the precise table counts its sub-tables' bytes —
	// store_sfprec_2037_test 'the precise table counts its bytes'
	prev := sft_pin('0', '0')
	defer {
		sft_pin(prev[0], prev[1])
	}
	for round in 0 .. 3 {
		// each round larger than any filter before it, so no freed block of
		// an earlier one can serve it
		before := sflt_rss_kb()
		mut f := sfilt_new(17_000_000 + round * 1_000_000)
		nbytes := f.words.len * 8
		assert nbytes >= 20 * 1024 * 1024
		// every word written, as a filter's keys spread over all its blocks
		for i in 0 .. f.words.len {
			f.words[i] = u64(i) | 1
		}
		filled := sflt_rss_kb()
		assert filled - before > nbytes / 1024 / 2, 'filling ${nbytes / 1024} KiB of words made ${filled - before} KiB resident'
		sfilt_words_release(mut f)
		left := sflt_rss_kb() - before
		assert left < nbytes / 1024 / 4, 'round ${round}: ${left} KiB of a ${nbytes / 1024} KiB filter stayed resident after its last holder let go'
	}
}
