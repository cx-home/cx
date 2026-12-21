module store

import os

// store.md §10.1 Refs images (cx-platform-store#17): two adjacent CXREFS05
// levels merge by bytes — each surviving record's key and value fields copied
// as stored, the two sorted indexes merge-joined — and the merged image is the
// record-by-record merge's, byte for byte: the same records in the same order,
// the upper level's record winning a key both hold, a key the upper level
// removed gone, a removal of a ref a lower level still holds kept, and the
// erased set and live counts of the upper level.

fn rmt_addr(i int) string {
	return 'sha2-256:' + '${u64(i + 3) * 0xbf58476d1ce4e5b9:016x}'.repeat(4)
}

fn rmt_root(i int, salt int) []u8 {
	return []u8{len: 32, init: u8(i * 13 + salt + index)}
}

// keys of three shapes: addresses (stored as digests), text that sorts
// before them and text that sorts after them
fn rmt_key(i int) string {
	return match i % 11 {
		3 { '0doc/${i}' }
		7 { 'zz/${i}' }
		else { rmt_addr(i) }
	}
}

fn rmt_level(name string, docs []ColdDoc, als []ColdAlias, erased [][]string, dd []string, da []string, ld int, la int) &ColdRefs {
	img := cold_refs_encode_level(docs, als, erased, dd, da, ld, la)
	return cold_refs_mem(img, name) or { panic(err) }
}

fn rmt_stack() &ColdStack {
	// the base: keys 0 .. 600
	mut d0 := []ColdDoc{}
	mut a0 := []ColdAlias{}
	for i in 0 .. 600 {
		d0 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 0)
			blob: i % 5 == 0
		}
		a0 << ColdAlias{
			name:  'n/${i:04}'
			value: if i % 4 == 0 { 'text value ${i}' } else { rmt_addr(i + 5000) }
		}
	}
	base := rmt_level('base', d0, a0, [][]string{}, []string{}, []string{}, 600, 600)
	// level a: new keys 600 .. 900, overrides of base keys 0 .. 100, removals of
	// base keys 100 .. 110
	mut d1 := []ColdDoc{}
	mut a1 := []ColdAlias{}
	for i in 600 .. 900 {
		d1 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 1)
			blob: i % 6 == 0
		}
		a1 << ColdAlias{
			name:  'n/${i:04}'
			value: rmt_addr(i + 5000)
		}
	}
	for i in 0 .. 100 {
		d1 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 2)
			over: true
		}
		a1 << ColdAlias{
			name:  'n/${i:04}'
			value: 'override a ${i}'
			over:  true
		}
	}
	mut dd1 := []string{}
	mut da1 := []string{}
	for i in 100 .. 110 {
		dd1 << rmt_key(i)
		da1 << 'n/${i:04}'
	}
	la := rmt_level('a', d1, a1, [['sha2-256:' + 'cd'.repeat(32), 'old tomb']], dd1, da1, 890,
		890)
	// level b: new keys 900 .. 1000; overrides of a's new keys 600 .. 650 and of
	// base keys 50 .. 150 (some of which a overrode); re-adds of a's keys
	// 650 .. 660 as new (removed and re-added); removals of a's keys 660 .. 670
	// (gone from the pair) and of base keys 200 .. 205 (kept)
	mut d2 := []ColdDoc{}
	mut a2 := []ColdAlias{}
	for i in 900 .. 1000 {
		d2 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 3)
		}
		a2 << ColdAlias{
			name:  'n/${i:04}'
			value: rmt_addr(i + 5000)
		}
	}
	for i in 650 .. 660 {
		d2 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 4)
			blob: true
		}
		a2 << ColdAlias{
			name:  'n/${i:04}'
			value: 're-added ${i}'
		}
	}
	for i in 600 .. 650 {
		d2 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 5)
			over: true
			blob: i % 2 == 1
		}
		a2 << ColdAlias{
			name:  'n/${i:04}'
			value: rmt_addr(i + 9000)
			over:  true
		}
	}
	for i in 50 .. 150 {
		if i in [100, 101, 102, 103, 104, 105, 106, 107, 108, 109] {
			continue
		}
		d2 << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 6)
			over: true
		}
		a2 << ColdAlias{
			name:  'n/${i:04}'
			value: 'override b ${i}'
			over:  true
		}
	}
	mut dd2 := []string{}
	mut da2 := []string{}
	for i in 660 .. 670 {
		dd2 << rmt_key(i)
		da2 << 'n/${i:04}'
	}
	for i in 200 .. 205 {
		dd2 << rmt_key(i)
		da2 << 'n/${i:04}'
	}
	lb := rmt_level('b', d2, a2, [['sha2-256:' + 'ef'.repeat(32), 'tomb b'], ['k', 't']],
		dd2, da2, 975, 975)
	return cold_stack_of([base, la, lb], ['base', 'a', 'b'], ['0', '1', '2'])
}

fn test_the_byte_merge_is_the_record_merge_byte_for_byte() {
	mut s := rmt_stack()
	defer {
		s.close()
	}
	assert s.levels[1].v5 && s.levels[2].v5
	want := cold_merge_records(s) or { panic(err) }
	got := cold_merge_join(s) or { panic(err) }
	assert got.len == want.len, 'byte merge ${got.len} bytes, record merge ${want.len}'
	assert got == want, 'the byte merge writes the record merge image'
	// and cold_merge_top takes the byte path for two CXREFS05 levels
	top := cold_merge_top(s) or { panic(err) }
	assert top == want
}

fn test_the_merged_level_answers_as_the_pair_did() {
	mut s := rmt_stack()
	defer {
		s.close()
	}
	img := cold_merge_join(s) or { panic(err) }
	m := cold_refs_mem(img, 'merged') or { panic(err) }
	for i in 0 .. 1000 {
		key := rmt_key(i)
		lv, rec := s.doc_lookup(key, 3)
		mrec := m.doc_find(key)
		if lv >= 1 && rec >= 0 {
			// the pair answered: the merged level answers the same root
			assert mrec >= 0, 'key ${i} kept'
			assert m.doc_root_at(mrec) == s.levels[lv].doc_root_at(rec), 'key ${i} root'
			assert m.doc_blob_at(mrec) == s.levels[lv].doc_blob_at(rec), 'key ${i} blob'
		} else if i in [660, 661, 662, 663, 664, 665, 666, 667, 668, 669] {
			assert mrec == -1, 'key ${i}: removed in b, gone from the pair'
		}
	}
	for i in 200 .. 205 {
		assert m.doc_dead(rmt_key(i)), 'removal of base key ${i} kept'
	}
	for i in 0 .. 1000 {
		n := 'n/${i:04}'
		lv, rec := s.alias_lookup(n, 3)
		mrec := m.alias_find(n)
		if lv >= 1 && rec >= 0 {
			assert mrec >= 0, 'alias ${i} kept'
			assert m.alias_value_at(mrec) == s.levels[lv].alias_value_at(rec), 'alias ${i} value'
		}
	}
}

// cx-platform-store#17: a background job streams the merged image to its file
// while it merges, holding a chunk of it, not the whole image. The file is the
// in-memory merge's image byte for byte, whatever the chunk (one block, a few
// blocks, more than the whole image), its name is that image's name, and the
// level opens from it and answers as the in-memory image does.
fn test_a_streamed_merge_writes_the_in_memory_image_byte_for_byte() {
	mut s := rmt_stack()
	defer {
		s.close()
	}
	want := cold_merge_join(s) or { panic(err) }
	want_sum := '${u32(cold_u32(want, want.len - 4)):08x}'
	assert want.len > 8 * cold_block, 'the image spans many blocks (${want.len} bytes)'
	dir := os.join_path(os.temp_dir(), 'cx_refs_spill_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for chunk in [cold_block, 3 * cold_block, cold_spill_chunk] {
		path := os.join_path(dir, 'merged-${chunk}')
		mut sp := cold_spill_open(path, chunk) or { panic(err) }
		cold_merge_top_to(s, mut sp) or { panic(err) }
		sp.land() or { panic(err) }
		got := os.read_bytes(path) or { panic(err) }
		assert got.len == want.len, 'chunk ${chunk}: ${got.len} bytes, the in-memory image ${want.len}'
		assert got == want, 'chunk ${chunk}: the streamed file is the in-memory image'
		assert sp.sum == want_sum, 'chunk ${chunk}: the image name'
		mut m := cold_refs_open(path, sp.sum) or { panic(err) }
		for i in [0, 1, 99, 650, 899, 990] {
			key := rmt_key(i)
			lv, rec := s.doc_lookup(key, 3)
			if lv >= 1 && rec >= 0 {
				mrec := m.doc_find(key)
				assert mrec >= 0 && m.doc_root_at(mrec) == s.levels[lv].doc_root_at(rec), 'chunk ${chunk}: key ${i}'
			}
		}
		m.close()
	}
}

// ── group merges (cx-platform-store#26) ──────────────────────────────────────
// store.md §10.1 Refs images (cx-platform-store#26): the top k refs levels
// merge in ONE pass, each surviving record copied once, and the image is the
// image the pairwise merges write one after the other, byte for byte — so a
// commit can merge a group of levels where it joined pairs (each record was
// copied once per doubling of its level).

// rmg_level_c — a fourth level over rmt_stack's base, a and b: new keys
// 1000 .. 1100; overrides of b's new keys 900 .. 920, of keys a added and b
// overrode (600 .. 610), of a's own new keys 700 .. 710 and of base keys
// 0 .. 30 (some a and b overrode); re-adds of keys b removed (660 .. 665) as
// new; removals of b's new keys 950 .. 955 (gone from the group), of a's new
// keys 720 .. 725 and of base keys 300 .. 305 (kept)
fn rmg_level_c() &ColdRefs {
	mut d := []ColdDoc{}
	mut a := []ColdAlias{}
	for i in 1000 .. 1100 {
		d << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 7)
			blob: i % 3 == 0
		}
		a << ColdAlias{
			name:  'n/${i:04}'
			value: if i % 2 == 0 { 'c text ${i}' } else { rmt_addr(i + 7000) }
		}
	}
	for i in 660 .. 665 {
		d << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 8)
		}
		a << ColdAlias{
			name:  'n/${i:04}'
			value: 'c re-added ${i}'
		}
	}
	mut over := []int{}
	over << []int{len: 20, init: 900 + index}
	over << []int{len: 10, init: 600 + index}
	over << []int{len: 10, init: 700 + index}
	over << []int{len: 30, init: index}
	for i in over {
		d << ColdDoc{
			key:  rmt_key(i)
			root: rmt_root(i, 9)
			over: true
			blob: i % 4 == 1
		}
		a << ColdAlias{
			name:  'n/${i:04}'
			value: 'override c ${i}'
			over:  true
		}
	}
	mut dd := []string{}
	mut da := []string{}
	for r in [[950, 955], [720, 725], [300, 305]] {
		for i in r[0] .. r[1] {
			dd << rmt_key(i)
			da << 'n/${i:04}'
		}
	}
	return rmt_level('c', d, a, [['sha2-256:' + '12'.repeat(32), 'tomb c']], dd, da, 1080, 1080)
}

fn rmg_stack() &ColdStack {
	s := rmt_stack()
	mut levels := s.levels.clone()
	levels << rmg_level_c()
	return cold_stack_of(levels, ['base', 'a', 'b', 'c'], ['0', '1', '2', '3'])
}

// rmg_fold merges the levels g .. top of `s` pairwise, bottom first, as the
// commit did: the image of the last pairwise merge
fn rmg_fold(s &ColdStack, g int) []u8 {
	mut acc := s.levels[g]
	mut img := []u8{}
	for li in g + 1 .. s.levels.len {
		mut lv := s.levels[..g].clone()
		lv << acc
		lv << s.levels[li]
		mut names := []string{len: lv.len, init: 'l${index}'}
		mut sums := []string{len: lv.len, init: '${index}'}
		img = cold_merge_join(cold_stack_of(lv, names, sums)) or { panic(err) }
		acc = cold_refs_mem(img, 'fold-${li}') or { panic(err) }
	}
	return img
}

fn test_a_group_of_two_is_the_pair_merge_byte_for_byte() {
	mut s := rmt_stack()
	defer {
		s.close()
	}
	want := cold_merge_join(s) or { panic(err) }
	got := cold_merge_group(s, 1) or { panic(err) }
	assert got.len == want.len, 'group ${got.len} bytes, pair ${want.len}'
	assert got == want, 'a group of two writes the pair merge image'
}

fn test_a_group_merge_is_the_pairwise_merges_byte_for_byte() {
	mut s := rmg_stack()
	defer {
		s.close()
	}
	for g in [2, 1, 0] {
		want := rmg_fold(s, g)
		got := cold_merge_group(s, g) or { panic(err) }
		assert got.len == want.len, 'levels ${g}..3: group ${got.len} bytes, pairwise ${want.len}'
		assert got == want, 'levels ${g}..3: the group merge writes the pairwise merges image'
	}
}

fn test_the_group_merged_level_answers_as_the_group_did() {
	mut s := rmg_stack()
	defer {
		s.close()
	}
	img := cold_merge_group(s, 1) or { panic(err) }
	m := cold_refs_mem(img, 'merged') or { panic(err) }
	mut seen := 0
	for i in 0 .. 1100 {
		key := rmt_key(i)
		lv, rec := s.doc_lookup(key, 4)
		mrec := m.doc_find(key)
		if lv >= 1 && rec >= 0 {
			assert mrec >= 0, 'key ${i} kept'
			assert m.doc_root_at(mrec) == s.levels[lv].doc_root_at(rec), 'key ${i} root'
			assert m.doc_blob_at(mrec) == s.levels[lv].doc_blob_at(rec), 'key ${i} blob'
			seen++
		} else if lv == -1 {
			assert mrec == -1, 'key ${i}: removed in the group, gone'
		}
		n := 'n/${i:04}'
		alv, arec := s.alias_lookup(n, 4)
		marec := m.alias_find(n)
		if alv >= 1 && arec >= 0 {
			assert marec >= 0 && m.alias_value_at(marec) == s.levels[alv].alias_value_at(arec), 'alias ${i}'
		}
	}
	assert seen > 500
	for i in 300 .. 305 {
		assert m.doc_dead(rmt_key(i)), 'removal of base key ${i} kept'
		assert m.alias_dead('n/${i:04}'), 'removal of base alias ${i} kept'
	}
	for i in 950 .. 955 {
		assert !m.doc_dead(rmt_key(i)), 'removal of b key ${i} (new in the group) not kept'
	}
}

fn test_a_streamed_group_merge_writes_the_in_memory_image() {
	mut s := rmg_stack()
	defer {
		s.close()
	}
	want := cold_merge_group(s, 1) or { panic(err) }
	dir := os.join_path(os.temp_dir(), 'cx_refs_gspill_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'merged')
	mut sp := cold_spill_open(path, cold_block) or { panic(err) }
	cold_merge_group_to(s, 1, mut sp) or { panic(err) }
	sp.land() or { panic(err) }
	got := os.read_bytes(path) or { panic(err) }
	assert got == want, 'the streamed group merge is the in-memory image'
	assert sp.sum == '${u32(cold_u32(want, want.len - 4)):08x}'
}

// The commit's merge policy (store_columnar_merge_group): levels pushed one
// a commit and merged under the cold cap. Pairwise merges copied each record
// ~5.5 times at 10,000-record commits; group merges copy it about three times,
// and the stack stays within a quarter (final) and a half (deepest) of the
// pairwise policy's depth, for commits of one size and of mixed sizes.
fn rmg_pairwise(sizes []int, cap int) int {
	n := sizes.len
	return if n >= 2 && sizes[n - 2] <= 2 * sizes[n - 1] && sizes[n - 2] + sizes[n - 1] <= cap {
		2
	} else {
		0
	}
}

fn rmg_policy(commits []int, cap int, group bool) (f64, int, int) {
	mut sizes := []int{}
	mut written := i64(0)
	mut total := i64(0)
	mut deepest := 0
	for c in commits {
		sizes << c
		written += c
		total += c
		for {
			k := if group { store_columnar_merge_group(sizes, cap) } else { rmg_pairwise(sizes, cap) }
			if k < 2 {
				break
			}
			mut m := 0
			for x in sizes.len - k .. sizes.len {
				m += sizes[x]
			}
			sizes = sizes[..sizes.len - k].clone()
			sizes << m
			written += m
		}
		if sizes.len > deepest {
			deepest = sizes.len
		}
	}
	return f64(written) / f64(total), sizes.len, deepest
}

fn test_the_commit_merges_copy_each_record_about_three_times() {
	mut mixed := []int{}
	for i in 0 .. 3000 {
		mixed << [10, 10000, 200, 25000, 3000][(i * 7 + i / 3) % 5]
	}
	for name, commits in {
		'100 x 10,000':   []int{len: 100, init: 10000}
		'1,000 x 10,000': []int{len: 1000, init: 10000}
		'3,000 mixed':    mixed
	} {
		amp, depth, deepest := rmg_policy(commits, cold_merge_cap, true)
		pamp, pdepth, pdeepest := rmg_policy(commits, cold_merge_cap, false)
		if name != '3,000 mixed' {
			assert amp <= 3.1, '${name}: ${amp:.2} copies a record (pairwise ${pamp:.2})'
		}
		assert amp * 1.6 <= pamp, '${name}: ${amp:.2} copies a record against pairwise ${pamp:.2}'
		assert depth * 4 <= pdepth * 5 + 4, '${name}: ${depth} levels (pairwise ${pdepth})'
		assert deepest * 2 <= pdeepest * 3 + 6, '${name}: ${deepest} levels at the deepest (pairwise ${pdeepest})'
	}
	// nothing merges past the cap, a single level never does, a level bigger
	// than everything above it waits, and five of a size merge
	assert store_columnar_merge_group([cold_merge_cap], cold_merge_cap) == 0
	assert store_columnar_merge_group([100, 100, 100, 100, 100], 400) == 0
	assert store_columnar_merge_group([1000, 100, 100, 100, 100], 1 << 20) == 0
	assert store_columnar_merge_group([1000, 100, 100, 100, 100, 100], 1 << 20) == 5
	assert store_columnar_merge_group([400, 100, 100, 100, 100], 1 << 20) == 5
}
