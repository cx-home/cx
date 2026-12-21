module store

import os

// cx-private#2037 P18X-REGROW (pp2037-p18xa2): with CX_2037_SFSMALL the
// stored table is read by pread, but the levels capped after it went to
// in-memory sub-tables that stayed in the process for its life, and a
// sub-table past its stash was sized from ALL the table's keys (stored ones
// too): 54.4 MB of precise table for 2.63 M keys hashed under a 60 s W2.
// The table may only hold in memory the keys capped since its last image:
// a fresh sub-table is sized to those keys, the image is written once they
// pass sfs_mem_due bytes, and the next adopt reads them from that image.

fn rg_level(seed int, n int) &ColdRefs {
	mut docs := []ColdDoc{}
	for i in 0 .. n {
		k := seed * 1_000_000 + i
		docs << ColdDoc{
			key:  'sha2-256:' + '${u64(k) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
			root: []u8{len: 32, init: u8(k)}
		}
	}
	img := cold_refs_encode_level(docs, []ColdAlias{}, [][]string{}, []string{}, []string{},
		docs.len, 0)
	return cold_refs_mem(img, 'rg-${seed}') or { panic(err) }
}

fn rg_on(on bool) {
	os.setenv('CX_2037_SFPREC', if on { '1' } else { '0' }, true)
	os.setenv('CX_2037_SFSMALL', if on { '1' } else { '0' }, true)
}

fn rg_stack(all []&ColdRefs, tail []&ColdRefs, n int) &ColdStack {
	mut lv := []&ColdRefs{}
	mut nm := []string{}
	mut sm := []string{}
	for i in 0 .. n {
		lv << all[i]
		nm << 'rg-${i}'
		sm << '${i}'
	}
	for j, t in tail {
		lv << t
		nm << 'rg-tail-${j}'
		sm << 'tail-${j}'
	}
	return cold_stack_of(lv, nm, sm)
}

fn test_levels_capped_beside_the_stored_table_stay_out_of_the_process() {
	rg_on(true)
	defer {
		rg_on(false)
	}
	g_sfs_mem_due = 200 * 1024
	defer {
		g_sfs_mem_due = 0
	}
	dir := os.join_path(os.temp_dir(), 'cx_sfregrow_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 8192
	base := 40
	more := 60
	mut all := []&ColdRefs{}
	for l in 0 .. base + more {
		all << rg_level(l, cap / 2 + l % 5)
	}
	tail := [rg_level(9000, 30), rg_level(9001, 30)]
	// the stored table: the first open walks `base` levels and writes it
	mut s0 := rg_stack(all, tail, base)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	mut prev := rg_stack(all, tail, base)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, prev)
	assert prev.sfilt.pt.stored > 0, 'the open took the stored table'
	stored0 := prev.sfilt.pt.stored
	// writers: one more level capped at each adopt
	mut owned_max := sfp_bytes(prev.sfilt.pt)
	for k in 1 .. more + 1 {
		mut s := rg_stack(all, tail, base + k)
		sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, prev, s)
		sfilt_bg_wait()
		o := sfp_bytes(s.sfilt.pt)
		if o > owned_max {
			owned_max = o
		}
		prev = s
	}
	// one more adopt (no new level) takes the last image
	mut last := rg_stack(all, tail, base + more)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, prev, last)
	sfilt_bg_wait()
	pt := last.sfilt.pt
	owned := sfp_bytes(pt)
	mut mem_subs := 0
	for s in pt.subs {
		if s.sf == unsafe { nil } {
			mem_subs++
		}
	}
	println('P18X-REGROW: ${more} levels (${more * cap / 2} keys) capped beside a stored table of ${stored0} B: owned max ${owned_max} B, owned after ${owned} B, stored ${pt.stored} B, subs ${pt.subs.len} (in memory ${mem_subs}), job ${last.sfilt.job != unsafe { nil }}')
	assert last.sfilt_covered() == base + more
	assert last.sfilt.job == unsafe { nil }, 'no in-memory rebuild of the whole table'
	assert owned_max <= 768 * 1024, 'the table held ${owned_max} B in the process (bound 768 KiB at a 256 KiB write threshold)'
	assert owned <= 256 * 1024, 'after the image the table still holds ${owned} B'
	assert pt.stored > stored0, 'the newer levels are read from the newer image'
	// answers as the stack without a filter
	for l in [0, 1, 39, 40, 41, 70, 99] {
		for i in [0, 1, 7, 100, 4000] {
			key := 'sha2-256:' + '${u64(l * 1_000_000 + i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
			last.sfilt_off = true
			lv0, rec0 := last.doc_lookup(key, last.levels.len)
			last.sfilt_off = false
			lv1, rec1 := last.doc_lookup(key, last.levels.len)
			assert [lv1, rec1] == [lv0, rec0], 'level ${l} key ${i}'
			assert lv1 == l
		}
	}
	// capped levels read (each in-memory or stored sub-table answers a wrong
	// level for ~3 % of absent keys: the write is rare, so are sub-tables)
	mut ar := 0
	for i in 0 .. 2000 {
		key := 'sha2-256:' + '${u64(800_000_000 + i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
		last.stats_reset()
		lv1, _ := last.doc_lookup(key, last.levels.len)
		assert lv1 == -1
		ar += last.stats.capped_reads
	}
	mut pr := 0
	for i in 0 .. 2000 {
		l := i % (base + more)
		key := 'sha2-256:' + '${u64(l * 1_000_000 + 4 + i % 4000) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
		last.stats_reset()
		lv1, _ := last.doc_lookup(key, last.levels.len)
		assert lv1 == l
		pr += last.stats.capped_reads
	}
	last.stats = unsafe { nil }
	println('P18X-REGROW: capped levels read a present key ${f64(pr) / 2000:.3f} absent ${f64(ar) / 2000:.3f} over ${pt.subs.len} sub-tables')
	assert f64(pr) / 2000 <= 1.2
	assert f64(ar) / 2000 <= 0.2
}

// cx-private#2037 slice F3 (design-private2037r 22:16 ET 12-04): a stored
// table must not only gain sub-tables. Each full sub-table written adds ~2 %
// wrong-level reads and two bucket preads a probe (4f9156aa: absent 0.030 at
// 2 sub-tables, 0.114 at 6; W2 cold misses 11.5-13.8 vs 8.6-8.8 an append).
// Over 8 image writes the table keeps at most 2 stored sub-tables (the base
// and ONE overflow, merged at each write from stored hash bits, no key read)
// and the absent-key answer grows by at most 0.01 over the base alone.
fn rg_absent(mut s ColdStack) f64 {
	mut ar := 0
	for i in 0 .. 4000 {
		key := 'sha2-256:' + '${u64(810_000_000 + i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
		s.stats_reset()
		lv, _ := s.doc_lookup(key, s.levels.len)
		assert lv == -1
		ar += s.stats.capped_reads
	}
	s.stats = unsafe { nil }
	return f64(ar) / 4000
}

fn test_eight_writes_keep_two_stored_sub_tables_and_add_no_wrong_level_reads() {
	rg_on(true)
	defer {
		rg_on(false)
	}
	g_sfs_mem_due = 200 * 1024
	defer {
		g_sfs_mem_due = 0
	}
	dir := os.join_path(os.temp_dir(), 'cx_sff3_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cap := 8192
	base := 40
	more := 120
	mut all := []&ColdRefs{}
	for l in 0 .. base + more {
		all << rg_level(l, cap / 2 + l % 5)
	}
	tail := [rg_level(9000, 30), rg_level(9001, 30)]
	mut s0 := rg_stack(all, tail, base)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, s0)
	sfilt_bg_wait()
	mut prev := rg_stack(all, tail, base)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, unsafe { nil }, prev)
	assert prev.sfilt.pt.stored > 0, 'the open took the stored table'
	a0 := rg_absent(mut prev)
	w0 := g_sfs_writes
	mut stored_max := 0
	for k in 1 .. more + 1 {
		mut s := rg_stack(all, tail, base + k)
		sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, prev, s)
		sfilt_bg_wait()
		mut ns := 0
		for sb in s.sfilt.pt.subs {
			if sb.sf != unsafe { nil } {
				ns++
			}
		}
		if ns > stored_max {
			stored_max = ns
		}
		prev = s
	}
	mut last := rg_stack(all, tail, base + more)
	sfilt_adopt_at(dir, cxpack_sfilt_prefix, cap, prev, last)
	sfilt_bg_wait()
	writes := g_sfs_writes - w0
	a1 := rg_absent(mut last)
	println('P18X-F3: ${writes} writes over ${more} levels: stored sub-tables max ${stored_max}, subs now ${last.sfilt.pt.subs.len}; absent-key capped reads ${a0:.4f} (base) -> ${a1:.4f}')
	assert writes >= 8, 'only ${writes} image writes'
	assert last.sfilt_covered() == base + more
	assert stored_max <= 2, '${stored_max} stored sub-tables (bound 2: the base + one merged overflow)'
	assert a1 - a0 <= 0.01, 'absent-key answer ${a0:.4f} -> ${a1:.4f} (bound +0.01)'
	for l in [0, 39, 40, 41, 100, 159] {
		for i in [0, 7, 4000] {
			key := 'sha2-256:' + '${u64(l * 1_000_000 + i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
			lv, _ := last.doc_lookup(key, last.levels.len)
			assert lv == l, 'level ${l} key ${i}'
		}
	}
}
