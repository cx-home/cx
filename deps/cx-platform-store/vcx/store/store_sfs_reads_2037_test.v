module store

import os
import sync.stdatomic

// cx-private#2037 P25X (pp2037-p25xa): the stored stack filter (CX_2037_SFSMALL
// with CX_2037_SFPREC, slice F3) read 28.7 stored-table reads an append on W2
// (ops 0.933x of the in-memory side). A key's two candidate buckets of a stored
// cuckoo sub-table were two preads; here they come from ONE read (the second
// bucket in the first one's block), and every key answers as without a filter.

fn p25_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn p25_key(k int) string {
	return if k % 7 == 0 { 'ref/${k}' } else { p25_addr(k) }
}

fn p25_level(seed int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  p25_key(k)
			root: []u8{len: 32, init: u8(k)}
		}
		if i % 3 == 0 {
			als << ColdAlias{
				name:  'a/${k}'
				value: p25_addr(k)
			}
		}
	}
	img := cold_refs_encode_level(docs, als, [][]string{}, []string{}, []string{}, docs.len,
		als.len)
	return cold_refs_mem(img, 'sfp-${seed}') or { panic(err) }
}

fn p25_stack(cap int, n int) &ColdStack {
	mut levels := []&ColdRefs{}
	mut names := []string{}
	mut sums := []string{}
	for l in 0 .. n + 2 {
		sz := if l < n { cap / 2 + (l % 5) } else { 30 }
		levels << p25_level(l, sz)
		names << 'sfp-${l}'
		sums << '${l}'
	}
	return cold_stack_of(levels, names, sums)
}

fn p25_on(on bool) {
	os.setenv('CX_2037_SFPREC', if on { '1' } else { '0' }, true)
	os.setenv('CX_2037_SFSMALL', if on { '1' } else { '0' }, true)
}

// the red: a stack opened beside its stored table reads each stored cuckoo
// sub-table ONCE a key (both candidate buckets in one read), and answers
// every present and absent key as the stack without a filter
fn test_a_key_reads_a_stored_sub_table_once_2037() {
	p25_on(true)
	g_sfp_count = true
	defer {
		p25_on(false)
		g_sfp_count = false
	}
	dir := os.join_path(os.temp_dir(), 'cx_p25_once_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 256
	nl := 40
	mut s0 := p25_stack(cap, nl)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	s0.close()
	mut s1 := p25_stack(cap, nl)
	defer {
		s1.close()
	}
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s1)
	assert s1.sfilt != unsafe { nil } && s1.sfilt.pt != unsafe { nil } && s1.sfilt.pt.stored > 0, 'the table is the stored image'
	nc := s1.sfilt.pt.subs.filter(!it.wide && it.sf != unsafe { nil } && it.nbk > 0).len
	assert nc >= 1, 'no stored cuckoo sub-table'
	mut keys := []string{}
	for l in 0 .. nl + 2 {
		for i in [0, 1, 2, 3, 5, 7, 27, 63, 90, 127] {
			keys << p25_key(l * 1_000_000 + i)
		}
	}
	for i in 0 .. 2000 {
		keys << p25_addr(900_000_000 + i)
	}
	// answers: as without a filter
	for k in keys {
		s1.sfilt_off = true
		lv0, rec0 := s1.doc_lookup(k, s1.levels.len)
		s1.sfilt_off = false
		lv1, rec1 := s1.doc_lookup(k, s1.levels.len)
		assert [lv1, rec1] == [lv0, rec0], k
	}
	// reads: one a key a stored cuckoo sub-table
	sfr_reset()
	for k in keys {
		s1.doc_lookup(k, s1.levels.len)
	}
	plans := sfr_plans_total()
	base := sfr_sub_reads(0)
	per := f64(base) / f64(plans) / f64(nc)
	println('P25X stored sub-tables ${nc} (cuckoo): ${base} base reads over ${plans} plans = ${per:.3f} a key a sub-table; ${sfr_line()}; preads ${stdatomic.load_u64(&g_sfs_preads)}')
	assert plans >= u64(keys.len) - 30, 'plans ${plans} for ${keys.len} lookups'
	assert per <= 1.0, 'a key read a stored cuckoo sub-table ${per:.3f} times (bar 1)'
}

// p25_opened — a stack of `nl` capped levels opened beside the stored table an
// earlier open of the same levels wrote in `dir`
fn p25_opened(dir string, cap int, nl int) &ColdStack {
	mut s0 := p25_stack(cap, nl)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	s0.close()
	mut s1 := p25_stack(cap, nl)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s1)
	assert s1.sfilt != unsafe { nil } && s1.sfilt.pt != unsafe { nil } && s1.sfilt.pt.stored > 0, 'the table is the stored image'
	return s1
}

// the red: an append asks its keys off the store lock first (the walk that
// prepares the answer) and again under it (only checked) — the second ask
// reads no stored table, and answers as the first
fn test_a_key_asked_off_the_lock_reads_no_stored_table_under_it_2037() {
	p25_on(true)
	g_sfp_count = true
	defer {
		p25_on(false)
		g_sfp_count = false
	}
	dir := os.join_path(os.temp_dir(), 'cx_p25_under_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	nl := 40
	mut s1 := p25_opened(dir, 256, nl)
	defer {
		s1.close()
	}
	mut keys := []string{}
	mut names := []string{}
	for l in 0 .. nl {
		for i in [0, 3, 5, 27, 90] {
			keys << p25_key(l * 1_000_000 + i)
			names << 'a/${l * 1_000_000 + i}'
		}
	}
	for i in 0 .. 1000 {
		keys << p25_addr(910_000_000 + i)
		names << 'a/none/${i}'
	}
	sfr_reset()
	for k in keys {
		lv0, rec0 := s1.doc_lookup(k, s1.levels.len)
		g_sfr_locked++ // the thread holds a store op-lock
		lv1, rec1 := s1.doc_lookup(k, s1.levels.len)
		g_sfr_locked--
		assert [lv1, rec1] == [lv0, rec0], k
	}
	for n in names {
		lv0, rec0 := s1.alias_lookup(n, s1.levels.len)
		g_sfr_locked++
		lv1, rec1 := s1.alias_lookup(n, s1.levels.len)
		g_sfr_locked--
		assert [lv1, rec1] == [lv0, rec0], n
	}
	under := sfr_under()
	total := sfr_total()
	println('P25X asked off the lock then under it: stored-table reads ${total}, under the lock ${under}; ${sfr_line()}')
	assert total > 0, 'the walks off the lock read the stored table'
	assert under == 0, '${under} stored-table reads under the store lock (bar 0)'
}

fn p25_named(levels []&ColdRefs, n int, tail []&ColdRefs) &ColdStack {
	mut lv := []&ColdRefs{}
	mut nm := []string{}
	mut sm := []string{}
	for i in 0 .. n {
		lv << levels[i]
		nm << 'sfp-${i}'
		sm << '${i}'
	}
	for j, t in tail {
		lv << t
		nm << 'sfp-tail-${j}'
		sm << 'tail-${j}'
	}
	return cold_stack_of(lv, nm, sm)
}

// the red: levels capped after the stored table went to the in-memory wide
// overflow, and the image write stored them APART from the base (F3): a key
// read the base block and then the overflow window — two reads a table. With
// the overflow folded into the base's own blocks a key reads ONE block a
// table, and answers as without a filter
fn test_levels_capped_after_the_stored_table_read_one_block_a_key_2037() {
	p25_on(true)
	g_sfp_count = true
	g_sfs_mem_due = 64 * 1024
	defer {
		p25_on(false)
		g_sfp_count = false
		g_sfs_mem_due = 0
	}
	dir := os.join_path(os.temp_dir(), 'cx_p25_fold_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 1024
	base := 40
	more := 4
	mut levels := []&ColdRefs{}
	for l in 0 .. base + more {
		levels << p25_level(l, cap / 2 + l % 5)
	}
	tail := [p25_level(9000, 30), p25_level(9001, 30)]
	mut s0 := p25_named(levels, base, tail)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	mut prev := p25_named(levels, base, tail)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, prev)
	assert prev.sfilt.pt.stored > 0, 'the open took the stored table'
	for k in 1 .. more + 1 {
		mut s := p25_named(levels, base + k, tail)
		sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, prev, s)
		sfilt_bg_wait()
		prev = s
	}
	// a clean-close write of what is still in memory, then a reopen: every
	// capped key is in the stored table
	mut pf := prev.sfilt
	sfs_write(mut pf, dir, cxpack_sfilt_prefix)
	mut last := p25_named(levels, base + more, tail)
	defer {
		last.close()
	}
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, last)
	pt := last.sfilt.pt
	assert pt.stored > 0
	assert last.sfilt_covered() == base + more
	stored := pt.subs.filter(it.sf != unsafe { nil } && it.nbk > 0).len
	mut keys := []string{}
	for l in 0 .. base + more {
		for i in [0, 1, 3, 5, 27, 90, 200] {
			keys << p25_key(l * 1_000_000 + i)
		}
	}
	for i in 0 .. 1500 {
		keys << p25_addr(920_000_000 + i)
	}
	for k in keys {
		last.sfilt_off = true
		lv0, rec0 := last.doc_lookup(k, last.levels.len)
		last.sfilt_off = false
		lv1, rec1 := last.doc_lookup(k, last.levels.len)
		assert [lv1, rec1] == [lv0, rec0], k
	}
	g_sfm = unsafe { nil } // the thread's memo forgets: every ask reads
	sfr_reset()
	for k in keys {
		last.doc_lookup(k, last.levels.len)
		g_sfm = unsafe { nil }
	}
	plans := sfr_plans_total()
	reads := sfr_total()
	per := f64(reads) / f64(plans)
	println('P25X ${more} levels capped after the stored table: stored sub-tables ${stored}, ${reads} stored reads over ${plans} plans = ${per:.3f} a key a table; ${sfr_line()}')
	assert per <= 1.0, 'a key read the stored table ${per:.3f} times (bar 1)'
}

// the red: between an append's walk off the lock and its commit under it the
// thread asks its other keys (40 here, as W2's ~20 stored asks an append and
// margin) — the commit's ask still reads no stored table
fn test_a_key_asked_off_the_lock_reads_none_under_it_after_the_appends_other_asks_2037() {
	p25_on(true)
	g_sfp_count = true
	defer {
		p25_on(false)
		g_sfp_count = false
	}
	dir := os.join_path(os.temp_dir(), 'cx_p25_ring_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut s1 := p25_opened(dir, 256, 40)
	defer {
		s1.close()
	}
	sfr_reset()
	for i in 0 .. 1000 {
		k := p25_addr(930_000_000 + i)
		lv0, _ := s1.doc_lookup(k, s1.levels.len)
		for j in 0 .. 40 {
			s1.doc_lookup(p25_addr(940_000_000 + i * 40 + j), s1.levels.len)
		}
		g_sfr_locked++
		lv1, _ := s1.doc_lookup(k, s1.levels.len)
		g_sfr_locked--
		assert lv1 == lv0
	}
	under := sfr_under()
	println('P25X a key asked off the lock, 40 other asks, then under it: under the lock ${under}; ${sfr_line()}')
	assert under == 0, '${under} stored-table reads under the store lock (bar 0)'
}
