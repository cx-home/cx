module store

import crypto.sha256
import cxstore
import os

// cx-platform-store#26 (bulk writes): the level, lineage and digest writers
// reserve a field's bytes once and write them through the buffer, instead of one
// array push (and one collector write barrier) per byte. The byte layout is
// unchanged: every writer answers the bytes the per-byte writer answered, and a
// level image, a merged level and a lineage image read byte for byte as before
// (their sha2-256 recorded from the per-byte writers at store main 8278006).

// bwt_old_* are the per-byte writers as they were, kept here as the reference
fn bwt_old_put_u16(mut b []u8, v int) {
	b << u8(v & 0xff)
	b << u8((v >> 8) & 0xff)
}

fn bwt_old_put_u32(mut b []u8, v int) {
	b << u8(v & 0xff)
	b << u8((v >> 8) & 0xff)
	b << u8((v >> 16) & 0xff)
	b << u8((v >> 24) & 0xff)
}

fn bwt_old_put_u64(mut b []u8, v i64) {
	for i in 0 .. 8 {
		b << u8((v >> (8 * i)) & 0xff)
	}
}

fn bwt_old_set_u64(mut b []u8, at int, v i64) {
	for i in 0 .. 8 {
		b[at + i] = u8((v >> (8 * i)) & 0xff)
	}
}

fn bwt_old_digest(hex string) []u8 {
	mut out := []u8{}
	for k in 0 .. 32 {
		hi := hex[2 * k]
		lo := hex[2 * k + 1]
		n := fn (c u8) u8 {
			return if c <= `9` { c - `0` } else { c - `a` + 10 }
		}
		out << (n(hi) << 4) | n(lo)
	}
	return out
}

const bwt_ints = [0, 1, 2, 0x7f, 0x80, 0xff, 0x100, 0xffff, 0x10000, 0x7fffffff, -1, -2, -0x80000000,
	0x12345678, 0x0a0b0c0d]
const bwt_i64s = [i64(0), 1, 0xff, 0x100, 0x7fffffffffffffff, -1, -0x7fffffffffffffff - 1,
	0x0102030405060708, i64(0x9e3779b97f4a7c15 & 0x7fffffffffffffff), 4096, 65536]

fn bwt_addr(i int) string {
	return 'sha2-256:' + '${u64(i) * 0x9e3779b97f4a7c15:016x}'.repeat(4)
}

fn test_the_field_writers_answer_the_per_byte_bytes() {
	for v in bwt_ints {
		// onto an empty buffer, a buffer at its capacity, and a buffer with room
		for pre in [0, 3, 8, 15, 16] {
			mut a := []u8{len: pre, init: u8(index)}
			mut b := []u8{len: pre, cap: pre, init: u8(index)}
			bwt_old_put_u16(mut a, v)
			refs_put_u16(mut b, v)
			assert a == b, 'u16 ${v} after ${pre}'
			bwt_old_put_u32(mut a, v)
			refs_put_u32(mut b, v)
			assert a == b, 'u32 ${v} after ${pre}'
		}
	}
	for v in bwt_i64s {
		for pre in [0, 1, 7, 8, 31, 32] {
			mut a := []u8{len: pre, init: u8(index * 3)}
			mut b := []u8{len: pre, cap: pre, init: u8(index * 3)}
			bwt_old_put_u64(mut a, v)
			cold_put_u64(mut b, v)
			assert a == b, 'u64 ${v} after ${pre}'
			bwt_old_set_u64(mut a, pre / 2, v ^ 0x55)
			cold_set_u64(mut b, pre / 2, v ^ 0x55)
			assert a == b, 'set u64 ${v} at ${pre / 2}'
		}
	}
	// a slice of a larger buffer: the write lands in a buffer of its own and the
	// parent's bytes past the slice are untouched
	mut parent := []u8{len: 24, init: u8(0xaa)}
	mut s := parent[..8]
	cold_put_u64(mut s, 0x0102030405060708)
	assert s.len == 16 && s[8..] == [u8(8), 7, 6, 5, 4, 3, 2, 1]
	assert parent[8..16] == []u8{len: 8, init: u8(0xaa)}, 'the parent buffer past the slice is untouched'
}

fn test_the_digest_writers_answer_the_per_byte_bytes() {
	for i in 0 .. 500 {
		a := bwt_addr(i)
		want := bwt_old_digest(a[9..])
		got := cxstore.address_digest(a) or { panic('not an address: ${a}') }
		assert got == want, a
		assert cxstore.address_of_digest(got, 0) == a
		// a k16 field: 0xFFFF and the 32 bytes, onto a buffer with bytes before it
		mut b := [u8(1), 2, 3]
		cold_put_k16(mut b, a)
		mut w := [u8(1), 2, 3]
		bwt_old_put_u16(mut w, 0xffff)
		w << want
		assert b == w, a
	}
	// packed forms: addresses, 64-digit hex runs, literal 0xFE escapes and text,
	// packed and unpacked back to the bytes they stand for
	for i in 0 .. 200 {
		mut t := []u8{}
		t << 'x${i} '.bytes()
		t << bwt_addr(i).bytes()
		t << [u8(0xfe), `.`]
		t << '${u64(i + 7) * 0x2545f4914f6cdd1d:016x}'.repeat(4).bytes()
		t << ' ${i}'.bytes()
		p := cxstore.digest_pack_form(t)
		assert p.len < t.len, 'the address and the hex run pack'
		u := cxstore.digest_unpack(p) or { panic(err) }
		assert u == t, 'unpack(pack(t)) == t at ${i}'
	}
}

fn bwt_level(from int, n int, over bool) &ColdRefs {
	mut docs := []ColdDoc{}
	mut als := []ColdAlias{}
	for i in from .. from + n {
		docs << ColdDoc{
			key:  bwt_addr(i)
			root: []u8{len: 32, init: u8(i + index)}
			blob: i % 13 == 0
			over: over && i % 2 == 0
		}
		if i % 10 == 0 {
			docs << ColdDoc{
				key:  'ref/${i}'
				root: []u8{len: 32, init: u8(i + 1)}
			}
		}
		als << ColdAlias{
			name:  'orders/o-${i}'
			value: if i % 9 == 0 { 'text ${i}' } else { bwt_addr(i) }
			over:  over && i % 3 == 0
		}
	}
	img := cold_refs_encode_level(docs, als, [[bwt_addr(from + 1), 'tomb']], [
		bwt_addr(from + n + 5),
	], ['orders/o-${from + n + 6}'], docs.len, als.len)
	return cold_refs_mem(img, 'bwt-${from}') or { panic(err) }
}

fn bwt_sum(b []u8) string {
	return sha256.sum(b).hex()
}

// bwt_kidx sets CX_2037_KIDX to `v` ('' = unset) and answers what it was:
// the sums below are of the CXREFS05 / CXLIN004 layout the per-byte writers
// wrote, so the byte-for-byte reads pin the keyed index (cx-private#2037 P9X,
// on by default: CXREFS06 / CXLIN005) off; its images are read by the twin
// (cx-private#2037 L1-D)
fn bwt_kidx(v string) string {
	old := os.getenv('CX_2037_KIDX')
	if v == '' {
		os.unsetenv('CX_2037_KIDX')
	} else {
		os.setenv('CX_2037_KIDX', v, true)
	}
	kidx_switch_reset()
	return old
}

fn test_a_level_image_reads_byte_for_byte_as_the_per_byte_writers_wrote_it() {
	old := bwt_kidx('0')
	defer {
		bwt_kidx(old)
	}
	mut lo := bwt_level(0, 3000, false)
	mut hi := bwt_level(2000, 2500, true)
	defer {
		lo.close()
		hi.close()
	}
	assert bwt_sum(lo.im.data) == bwt_level_lo_sum, 'the lower level image'
	assert bwt_sum(hi.im.data) == bwt_level_hi_sum, 'the upper level image'
	mut s := cold_stack_of([lo, hi], ['lo', 'hi'], ['1', '2'])
	merged := cold_merge_join(s) or { panic(err) }
	assert bwt_sum(merged) == bwt_merge_sum, 'the merged level image'
}

fn bwt_lin(from int, n int, bump i64) &LinCold {
	mut acts := []StoreAdvance{}
	mut hd := map[string]i64{}
	for i in from .. from + n {
		acts << StoreAdvance{
			plane: if i % 7 == 0 { 'docs' } else { 'aliases' }
			kind:  if i % 11 == 0 { 'retract' } else { 'advance' }
			name:  if i % 7 == 0 { '' } else { 'orders/o-${i % 900}' }
			hash:  if i % 3 == 0 { bwt_addr(i) } else { 'h${i}' }
			root:  if i % 5 == 0 { []u8{len: 32, init: u8(i)} } else { []u8{} }
			pos:   i64(i + 1)
			ppos:  if i % 7 == 0 { i64(0) } else { i64(i + 1) }
		}
		if i % 7 != 0 {
			hd[store_feed_stream_key('aliases', 'orders/o-${i % 900}')] = i64(i + 1) + bump
		}
	}
	hd['docs'] = i64(from + n) + bump
	return lin_cold_mem(lin_encode(LinActs{ tail: acts }, hd), 'bwt-lin-${from}') or { panic(err) }
}

fn test_a_lineage_image_reads_byte_for_byte_as_the_per_byte_writers_wrote_it() {
	old := bwt_kidx('0')
	defer {
		bwt_kidx(old)
	}
	mut lo := bwt_lin(0, 2000, 0)
	mut hi := bwt_lin(2000, 1000, 5)
	defer {
		lo.close()
		hi.close()
	}
	assert bwt_sum(lo.im.data) == bwt_lin_lo_sum, 'the lower lineage image'
	assert bwt_sum(lin_merge(lo, hi)) == bwt_lin_merge_sum, 'the merged lineage image'
}

// the twin: with the keyed index on (CXREFS06 / CXLIN005) the same levels,
// their merge and the same lineage segments answer every key as the
// CXREFS05 / CXLIN004 images whose bytes are pinned above
fn test_the_keyed_index_images_answer_as_the_pinned_layout_2037() {
	old := bwt_kidx('0')
	defer {
		bwt_kidx(old)
	}
	mut lo0 := bwt_level(0, 3000, false)
	mut hi0 := bwt_level(2000, 2500, true)
	mut s0 := cold_stack_of([lo0, hi0], ['lo', 'hi'], ['1', '2'])
	mut m0 := cold_refs_mem(cold_merge_join(s0) or { panic(err) }, 'bwt-m0') or { panic(err) }
	mut llo0 := bwt_lin(0, 2000, 0)
	mut lhi0 := bwt_lin(2000, 1000, 5)
	mut lm0 := lin_cold_mem(lin_merge(llo0, lhi0), 'bwt-lm0') or { panic(err) }
	bwt_kidx('1')
	mut lo1 := bwt_level(0, 3000, false)
	mut hi1 := bwt_level(2000, 2500, true)
	mut s1 := cold_stack_of([lo1, hi1], ['lo', 'hi'], ['1', '2'])
	mut m1 := cold_refs_mem(cold_merge_join(s1) or { panic(err) }, 'bwt-m1') or { panic(err) }
	mut llo1 := bwt_lin(0, 2000, 0)
	mut lhi1 := bwt_lin(2000, 1000, 5)
	mut lm1 := lin_cold_mem(lin_merge(llo1, lhi1), 'bwt-lm1') or { panic(err) }
	defer {
		lo0.close()
		hi0.close()
		m0.close()
		lo1.close()
		hi1.close()
		m1.close()
		llo0.close()
		lhi0.close()
		lm0.close()
		llo1.close()
		lhi1.close()
		lm1.close()
	}
	assert lo1.im.data[..8].bytestr() == 'CXREFS06' && m1.im.data[..8].bytestr() == 'CXREFS06'
	assert lo0.im.data[..8].bytestr() == 'CXREFS05'
	assert llo1.im.data[..8].bytestr() == 'CXLIN005' && llo0.im.data[..8].bytestr() == 'CXLIN004'
	for pair in [[lo0, lo1], [hi0, hi1], [m0, m1]] {
		a, b := pair[0], pair[1]
		assert a.size() == b.size()
		for i in 0 .. 5000 {
			for k in [bwt_addr(i), 'ref/${i}'] {
				assert (a.doc_find(k) >= 0) == (b.doc_find(k) >= 0), 'doc ${k}'
				assert a.doc_dead(k) == b.doc_dead(k), 'dead doc ${k}'
			}
			n := 'orders/o-${i}'
			assert (a.alias_find(n) >= 0) == (b.alias_find(n) >= 0), 'alias ${n}'
			assert a.alias_dead(n) == b.alias_dead(n), 'dead alias ${n}'
		}
	}
	for pair in [[llo0, llo1], [lhi0, lhi1], [lm0, lm1]] {
		a, b := pair[0], pair[1]
		assert a.nheads == b.nheads
		for i in 0 .. 900 {
			k := store_feed_stream_key('aliases', 'orders/o-${i}')
			assert a.head(k) == b.head(k), 'head ${k}'
		}
		assert a.head('docs') == b.head('docs')
	}
}

// recorded from the per-byte writers (store main 8278006)
const bwt_level_lo_sum = 'a093f3c3490a39e771674067a7065b9ab6b1eb24e972b1f49c1ec795660c9019'
const bwt_level_hi_sum = 'ee2af956d4766e7e8a8167b887f521df3cdbc562eadb11619130e243eb66684d'
const bwt_merge_sum = '01de54921981b25d453953b38f1d18e1a2488bf573105ecc430dfa5db5154acd'
const bwt_lin_lo_sum = '856aa263ae9466b471d84ed4f743f3ea50d89d3a7a4fc1163c4cf58965228b62'
const bwt_lin_merge_sum = 'c1c960a918f0ca5253b0efc55a987bb4509be1d10acd399da9cec28b6eeec8a8'
