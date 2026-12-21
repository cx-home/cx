module store

import os

// store.md §10.1 Lineage images, §6.3 (cx-platform-store#17): two adjacent
// sealed segments merge into one image — the older segment's acts, then the
// newer's, and every stream's head, the newer segment's winning. A merge of
// two CXLIN003/CXLIN004 segments copies their act records as they are and
// merge-joins their sorted head indexes; its image is the image the act-by-act
// encode writes, byte for byte.

fn lmt_seg(from int, n int, bump i64) &LinCold {
	mut acts := []StoreAdvance{}
	mut hd := map[string]i64{}
	for i in from .. from + n {
		acts << StoreAdvance{
			plane: if i % 7 == 0 { 'docs' } else { 'aliases' }
			kind:  if i % 11 == 0 { 'retract' } else { 'advance' }
			name:  if i % 7 == 0 { '' } else { 'orders/o-${i % 900}' }
			hash:  if i % 3 == 0 {
				'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
			} else {
				'h${i}'
			}
			root:  if i % 5 == 0 { []u8{len: 32, init: u8(i)} } else { []u8{} }
			pos:   i64(i + 1)
			ppos:  if i % 7 == 0 { i64(0) } else { i64(i + 1) }
		}
		if i % 7 != 0 {
			hd[store_feed_stream_key('aliases', 'orders/o-${i % 900}')] = i64(i + 1) + bump
		}
	}
	hd['docs'] = i64(from + n) + bump
	return lin_cold_mem(lin_encode(LinActs{ tail: acts }, hd), 'lmt-${from}') or { panic(err) }
}

fn test_a_merge_of_two_segments_is_the_act_by_act_image_byte_for_byte() {
	// streams 0..899 recur: the two segments share most heads, the newer wins
	mut lo := lmt_seg(0, 2000, 0)
	mut hi := lmt_seg(2000, 1000, 5)
	defer {
		lo.close()
		hi.close()
	}
	mut hd := lo.heads()
	for k, v in hi.heads() {
		hd[k] = v
	}
	want := lin_encode(LinActs{ lo: lo, hi: hi }, hd)
	got := lin_merge(lo, hi)
	assert got.len == want.len
	assert got == want, 'the merged image is the act-by-act encode, byte for byte'
	mut m := lin_cold_mem(got, 'merged') or { panic(err) }
	defer {
		m.close()
	}
	assert m.nacts == 3000
	for i in [0, 1, 7, 1999, 2000, 2999] {
		a := m.act(i)
		b := if i < 2000 { lo.act(i) } else { hi.act(i - 2000) }
		assert a.plane == b.plane && a.kind == b.kind && a.name == b.name && a.hash == b.hash
			&& a.root == b.root && a.pos == b.pos && a.ppos == b.ppos, 'act ${i}'
	}
	for k, v in hd {
		assert m.head(k) == v, k
	}
}

// a segment with no acts or no heads merges as well
fn test_a_merge_with_an_empty_segment_is_the_act_by_act_image() {
	mut lo := lin_cold_mem(lin_encode(LinActs{}, map[string]i64{}), 'empty') or { panic(err) }
	mut hi := lmt_seg(0, 50, 0)
	defer {
		lo.close()
		hi.close()
	}
	for pair in [[lo, hi], [hi, lo]] {
		mut hd := pair[0].heads()
		for k, v in pair[1].heads() {
			hd[k] = v
		}
		assert lin_merge(pair[0], pair[1]) == lin_encode(LinActs{ lo: pair[0], hi: pair[1] }, hd)
	}
}

// cx-platform-store#17: a background job streams the merged segment to its
// file (each act run a chunk at a time): the file is lin_merge's image byte
// for byte, whatever the chunk, and the segment opens from it under its name.
fn test_a_streamed_merge_writes_the_merged_image_byte_for_byte() {
	mut lo := lmt_seg(0, 2000, 0)
	mut hi := lmt_seg(2000, 1000, 5)
	defer {
		lo.close()
		hi.close()
	}
	want := lin_merge(lo, hi)
	want_sum := '${u32(cold_u32(want, want.len - 4)):08x}'
	assert want.len > 8 * cold_block, 'the image spans many blocks (${want.len} bytes)'
	dir := os.join_path(os.temp_dir(), 'cx_lin_spill_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for chunk in [cold_block, 5 * cold_block, cold_spill_chunk] {
		path := os.join_path(dir, 'merged-${chunk}')
		mut sp := cold_spill_open(path, chunk) or { panic(err) }
		lin_merge_to(lo, hi, mut sp) or { panic(err) }
		sp.land() or { panic(err) }
		got := os.read_bytes(path) or { panic(err) }
		assert got == want, 'chunk ${chunk}: the streamed file is the merged image'
		assert sp.sum == want_sum, 'chunk ${chunk}: the image name'
		mut m := lin_cold_open(path, sp.sum) or { panic(err) }
		assert m.nacts == 3000
		a := m.act(2999)
		b := hi.act(999)
		assert a.name == b.name && a.hash == b.hash && a.pos == b.pos, 'chunk ${chunk}: the last act'
		m.close()
	}
}

// cx-platform-store#26: a lineage seal merges its top segments in groups (the
// refs levels' group policy, store_columnar_merge_group): k adjacent CXLIN004
// segments merge in ONE pass, each act record copied once, to the image the
// pairwise merges write one after the other — merge(merge(merge(s0, s1), s2), …)
// — byte for byte: the acts oldest first, every stream's head with the newest
// segment's winning.
fn lmt_pairwise(segs []&LinCold) []u8 {
	mut img := lin_merge(segs[0], segs[1])
	for i in 2 .. segs.len {
		mut acc := lin_cold_mem(img, 'acc-${i}') or { panic(err) }
		img = lin_merge(acc, segs[i])
		acc.close()
	}
	return img
}

fn test_a_group_of_segments_merges_to_the_pairwise_image_byte_for_byte() {
	// streams 0..899 recur across every segment: each later segment wins a shared head
	mut segs := []&LinCold{}
	mut from := 0
	for i, n in [4000, 2000, 1000, 1000, 500, 300] {
		segs << lmt_seg(from, n, i64(i) * 7)
		from += n
	}
	defer {
		for mut s in segs {
			s.close()
		}
	}
	for k in [2, 3, 5, 6] {
		g := segs[..k]
		want := lmt_pairwise(g)
		got := lin_merge_group(g)
		assert got.len == want.len, 'group of ${k}: length'
		assert got == want, 'group of ${k}: the pairwise image, byte for byte'
	}
	// an empty segment (no acts, no heads) inside the group
	mut e := lin_cold_mem(lin_encode(LinActs{}, map[string]i64{}), 'empty') or { panic(err) }
	defer {
		e.close()
	}
	g2 := [segs[0], e, segs[1], segs[2]]
	assert lin_merge_group(g2) == lmt_pairwise(g2), 'an empty segment in the group'
	// the merged segment answers every act and head as the group did
	mut m := lin_cold_mem(lin_merge_group(segs), 'merged') or { panic(err) }
	defer {
		m.close()
	}
	assert m.nacts == 8800
	mut hd := map[string]i64{}
	for s in segs {
		for k, v in s.heads() {
			hd[k] = v
		}
	}
	for k, v in hd {
		assert m.head(k) == v, k
	}
	a := m.act(8799)
	b := segs[5].act(299)
	assert a.name == b.name && a.hash == b.hash && a.pos == b.pos, 'the last act'
}

// a streamed group merge writes the in-memory image, whatever the chunk
fn test_a_streamed_group_merge_writes_the_merged_image_byte_for_byte() {
	mut segs := []&LinCold{}
	mut from := 0
	for i, n in [3000, 1500, 1500, 800, 700] {
		segs << lmt_seg(from, n, i64(i) * 3)
		from += n
	}
	defer {
		for mut s in segs {
			s.close()
		}
	}
	want := lin_merge_group(segs)
	dir := os.join_path(os.temp_dir(), 'cx_lin_gspill_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	for chunk in [cold_block, cold_spill_chunk] {
		path := os.join_path(dir, 'g-${chunk}')
		mut sp := cold_spill_open(path, chunk) or { panic(err) }
		lin_merge_group_to(segs, mut sp) or { panic(err) }
		sp.land() or { panic(err) }
		got := os.read_bytes(path) or { panic(err) }
		assert got == want, 'chunk ${chunk}: the streamed file is the group image'
	}
}

// a seal's segments merge by the group policy: at 10,000-act seals a merged
// act is copied about three times under the cap, where pairs copied it once
// per doubling; the stack of segments stays shallow
fn test_a_seal_merges_its_segments_in_groups() {
	cap := 1_000_000
	mut pair_copies := i64(0)
	mut group_copies := i64(0)
	mut pairs := []int{}
	mut groups := []int{}
	mut deepest := 0
	for _ in 0 .. 100 {
		pairs << 10_000
		for pairs.len >= 2 && pairs[pairs.len - 2] <= 2 * pairs[pairs.len - 1]
			&& pairs[pairs.len - 2] + pairs[pairs.len - 1] <= cap {
			s := pairs[pairs.len - 2] + pairs[pairs.len - 1]
			pair_copies += s
			pairs = pairs[..pairs.len - 2].clone()
			pairs << s
		}
		groups << 10_000
		for {
			k := lin_seal_merge_group(groups, cap)
			if k < 2 {
				break
			}
			mut s := 0
			for x in groups[groups.len - k..] {
				s += x
			}
			group_copies += s
			groups = groups[..groups.len - k].clone()
			groups << s
		}
		if groups.len > deepest {
			deepest = groups.len
		}
	}
	assert group_copies * 3 < pair_copies * 2, 'groups copy fewer acts (${group_copies} vs ${pair_copies})'
	assert deepest <= 12, 'the stack of segments stays shallow (${deepest})'
}
