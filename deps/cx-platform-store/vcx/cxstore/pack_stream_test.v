module cxstore

import os
import crypto.sha256
import hash.crc32

// pack_stream_test.v — cx-platform-store#17: the streamed pack writer writes
// the SAME BYTES the whole-in-memory writer did (pinned against a copy of it
// below), for plain, compressed, keyed and duplicate-carrying inputs, and a
// fold's merged pack holds each object once.

fn ref_write_pack_entries(path string, keys [][]u8, blobs [][]u8, compress bool, filter_kind u32, keyed bool) ! {
	version := if keyed { pack_version_keyed } else { pack_version_packed }
	mut buf := build_header(0, 0, []u8{}, version)
	mut recs := []IndexRecord{}
	mut seen := map[string]bool{}
	for i, p in blobs {
		h := keys[i]
		hk := h.hex()
		if hk in seen {
			continue
		}
		seen[hk] = true
		off := u64(buf.len)
		e := build_entry(kind_document, h, p, true, compress, keyed)
		recs << IndexRecord{
			hash:   h
			offset: off
			length: u32(e.len)
		}
		buf << e
	}
	recs.sort_with_compare(cmp_index)
	mut footer := []u8{}
	put_u32(mut footer, u32(recs.len)) // index_count
	for r in recs {
		footer << r.hash[..32]
		put_u64(mut footer, r.offset)
		put_u32(mut footer, r.length)
	}
	// Membership filter (#84) — fast-negative accelerator built from the object
	// set. The footer self-describes which KIND via the formerly-reserved
	// `bloom_seed` field, now `filter_kind`: 0 = Bloom (legacy), 1 = xor8. New
	// packs write the xor8 filter (xorfilter.v) — ~1.23 B/key at a lower FPR than
	// the Bloom — reusing the exact footer slots (no layout change): the
	// fingerprint array goes in the bits blob, `bloom_k` is 0, `filter_kind` = 1,
	// and the deterministic build seed rides the `bloom_m_log2` slot. A reader
	// dispatches on filter_kind, so packs written by either era still open.
	hashes := recs.map(it.hash)
	if filter_kind == pack_filter_kind_xor {
		xf := build_xor_filter(hashes)
		put_u32(mut footer, u32(xf.fingerprints.len)) // filter_length
		footer << xf.fingerprints
		footer << u8(0) // bloom_k (unused for xor8)
		put_u32(mut footer, pack_filter_kind_xor) // filter_kind (was bloom_seed)
		put_u32(mut footer, u32(xf.seed)) // build seed (was bloom_m_log2)
	} else {
		bloom := build_bloom(hashes)
		put_u32(mut footer, u32(bloom.bits.len)) // filter_length
		footer << bloom.bits
		footer << bloom.k // bloom_k
		put_u32(mut footer, pack_filter_kind_bloom) // filter_kind
		put_u32(mut footer, bloom.m_log2) // bloom_m_log2
	}
	put_u32(mut footer, 0) // manifest_hash_count
	// footer blocks (flags bit 2): a CRC-32 per 64 KiB of the footer body,
	// then the block count; footer_crc32 covers the table and the count.
	body_len := footer.len
	nb := (body_len + pack_footer_block - 1) / pack_footer_block
	tab_at := footer.len
	for i in 0 .. nb {
		lo := i * pack_footer_block
		hi := if lo + pack_footer_block < body_len { lo + pack_footer_block } else { body_len }
		put_u32(mut footer, crc32.sum(footer[lo..hi]))
	}
	put_u32(mut footer, u32(nb))
	put_u32(mut footer, crc32.sum(footer[tab_at..])) // footer_crc32
	buf << footer
	put_u64(mut buf, u64(footer.len)) // 8-byte footer length at EOF

	mut f := os.create(path)!
	f.write(buf)!
	// #624: durable-on-return — flush the stdio buffer to the kernel and
	// fsync to media before reporting the pack written. A journal receipt
	// implies durability; without the fsync a power loss after the ack could
	// drop an acked entry (process kill alone never could — the page cache
	// survives it — but the contract is power-loss durability).
	f.flush()
	C.fsync(f.fd)
	f.close()
}


fn ps_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_pack_stream_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn ps_inputs(n int, dup_every int) ([][]u8, [][]u8) {
	mut keys := [][]u8{}
	mut blobs := [][]u8{}
	for i in 0 .. n {
		j := if dup_every > 0 && i % dup_every == 0 && i > 0 { i / 2 } else { i }
		b := 'payload-${j}-'.repeat(1 + j % 7).bytes()
		keys << sha256.sum256(b)
		blobs << b
	}
	return keys, blobs
}

fn test_the_streamed_writer_writes_the_same_bytes() {
	dir := ps_dir('same')
	defer {
		os.rmdir_all(dir) or {}
	}
	for n in [0, 1, 7, 300, 5000] {
		for dup in [0, 3] {
			for comp in [false, true] {
				for keyed in [false, true] {
					keys, blobs := ps_inputs(n, dup)
					a := os.join_path(dir, 'a')
					b := os.join_path(dir, 'b')
					ref_write_pack_entries(a, keys, blobs, comp, pack_filter_kind_xor, keyed) or { panic(err) }
					write_pack_entries(b, keys, blobs, comp, pack_filter_kind_xor, keyed, false) or { panic(err) }
					assert os.read_bytes(a) or { panic(err) } == os.read_bytes(b) or { panic(err) }, 'n=${n} dup=${dup} comp=${comp} keyed=${keyed}'
				}
			}
		}
	}
	// and the legacy bloom footer
	keys, blobs := ps_inputs(400, 5)
	a := os.join_path(dir, 'a')
	b := os.join_path(dir, 'b')
	ref_write_pack_entries(a, keys, blobs, false, pack_filter_kind_bloom, false) or { panic(err) }
	write_pack_entries(b, keys, blobs, false, pack_filter_kind_bloom, false, false) or { panic(err) }
	assert os.read_bytes(a) or { panic(err) } == os.read_bytes(b) or { panic(err) }
	_ = crc32.sum([]u8{})
}

// https://github.com/cx-home/cx-platform-store/issues/158: entries the size of
// a seal's run objects (tens of KB) go through write_pack_entries' 64 KiB stage
// — ones that fill it, cross it and outgrow it — as the same bytes the
// reference writer builds
fn test_the_staged_writer_writes_large_entries_the_same() {
	dir := ps_dir('large')
	defer {
		os.rmdir_all(dir) or {}
	}
	sizes := [10, 70000, 65536 - 48, 65536 - 47, 65536 - 112, 30000, 40000, 200000, 1, 65536,
		131072, 64000, 3000]
	for keyed in [false, true] {
		for comp in [false, true] {
			mut keys := [][]u8{}
			mut blobs := [][]u8{}
			for i, sz in sizes {
				mut b := []u8{len: sz}
				for k in 0 .. sz {
					b[k] = u8((k * 31 + i * 7) % 251)
				}
				keys << sha256.sum256(b)
				blobs << b
			}
			a := os.join_path(dir, 'a')
			b := os.join_path(dir, 'b')
			ref_write_pack_entries(a, keys, blobs, comp, pack_filter_kind_xor, keyed) or { panic(err) }
			write_pack_entries(b, keys, blobs, comp, pack_filter_kind_xor, keyed, true) or { panic(err) }
			assert os.read_bytes(a) or { panic(err) } == os.read_bytes(b) or { panic(err) }, 'keyed=${keyed} comp=${comp}'
		}
	}
}

fn test_a_fold_holds_each_object_once() {
	dir := ps_dir('fold')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	for i in 0 .. 40 {
		be.put_object('lo-${i}'.bytes()) or { panic(err) }
	}
	be.put_object('shared'.bytes()) or { panic(err) }
	be.flush_segment() or { panic(err) }
	for i in 0 .. 30 {
		be.put_object('hi-${i}'.bytes()) or { panic(err) }
	}
	be.flush_segment() or { panic(err) }
	plan := be.fold_plan_of(be.segs[0].idx, be.segs[1].idx)
	merged := fold_perform(plan) or { panic(err) }
	assert merged == 71
	r := open_pack(plan.tmp) or { panic(err) }
	assert int(r.count) == 71
	assert r.get(object_name('shared'.bytes())) or { []u8{} } == 'shared'.bytes()
	be.release()
}

// cx-platform-store#17: the fold merges its sources' sorted indexes and
// streams each payload (write_pack_merge). Its pack holds exactly the
// objects the entries writer would keep from the same input — a key in
// both sources once, the lower segment's — with the same index keys in the
// same order and the same membership filter; only the entries' file order
// (key order now, input order before) differs.
fn test_the_streaming_fold_keeps_what_the_entries_writer_keeps() {
	dir := ps_dir('fold-merge')
	defer {
		os.rmdir_all(dir) or {}
	}
	// two segment packs whose key sets overlap (20 objects in both)
	mut lo_k := [][]u8{}
	mut lo_b := [][]u8{}
	mut hi_k := [][]u8{}
	mut hi_b := [][]u8{}
	for i in 0 .. 300 {
		b := 'lo-${i}-${'x'.repeat(i % 37)}'.bytes()
		lo_k << object_name(b)
		lo_b << b
	}
	for i in 0 .. 20 {
		b := 'both-${i}'.bytes()
		lo_k << object_name(b)
		lo_b << b
		hi_k << object_name(b)
		hi_b << b
	}
	for i in 0 .. 250 {
		b := 'hi-${i}'.bytes()
		hi_k << object_name(b)
		hi_b << b
	}
	lo_path := os.join_path(dir, 'lo')
	hi_path := os.join_path(dir, 'hi')
	write_pack_entries(lo_path, lo_k, lo_b, false, pack_filter_kind_xor, false, false) or { panic(err) }
	write_pack_entries(hi_path, hi_k, hi_b, false, pack_filter_kind_xor, false, false) or { panic(err) }
	plan := FoldPlan{
		lo_path: lo_path
		hi_path: hi_path
		tmp:     os.join_path(dir, 'merged')
	}
	// the entries writer over the same input, in input order
	mut keys := lo_k.clone()
	keys << hi_k
	mut blobs := lo_b.clone()
	blobs << hi_b
	ref := os.join_path(dir, 'ref')
	want := write_pack_entries(ref, keys, blobs, false, pack_filter_kind_xor, false, false) or {
		panic(err)
	}
	merged := fold_perform(plan) or { panic(err) }
	assert want == 570
	assert merged == want
	a := open_pack(ref) or { panic(err) }
	b := open_pack(plan.tmp) or { panic(err) }
	assert int(b.count) == merged
	assert a.hashes() == b.hashes()
	for h in a.hashes() {
		assert b.get(h) or { panic('merged pack lost ${h.hex()}') } == a.get(h) or { panic('') }
	}
	// the footers' index keys/lengths and the filter agree byte for byte
	ab := os.read_bytes(ref) or { panic(err) }
	bb := os.read_bytes(plan.tmp) or { panic(err) }
	assert ab.len == bb.len
	for i in 0 .. merged {
		ra := a.index_off + i * 44
		rb := b.index_off + i * 44
		assert ab[ra..ra + 32] == bb[rb..rb + 32]
		assert ab[ra + 40..ra + 44] == bb[rb + 40..rb + 44]
	}
	fa := a.index_off + merged * 44
	fb := b.index_off + merged * 44
	assert ab[fa..ab.len - 8 - 12] == bb[fb..bb.len - 8 - 12]
}

// cx-platform-store#17: the active log holds only its objects' keys and
// their places in the log file; a read of a not-yet-sealed object preads it,
// and the seal writes the payloads it maps from the file.
fn test_the_active_log_answers_its_objects_from_the_file() {
	dir := ps_dir('active-off-heap')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1000)
	mut keys := [][]u8{}
	mut blobs := [][]u8{}
	for round in 0 .. 3 {
		for i in 0 .. 7 {
			b := 'obj-${round}-${i}-${'y'.repeat(i * 13)}'.bytes()
			keys << be.put_object(b) or { panic(err) }
			blobs << b
		}
		be.flush_with_refs('') or { panic(err) }
	}
	assert be.active_count() == 21
	for i, k in keys {
		assert be.get_object(k) or { panic('active object ${i} unreadable') } == blobs[i]
	}
	be.active_seal_now() or { panic(err) }
	assert be.active_count() == 0
	for i, k in keys {
		assert be.get_object(k) or { panic('sealed object ${i} unreadable') } == blobs[i]
	}
	// a reopen replays the log's objects to the same places
	for i in 0 .. 5 {
		b := 'late-${i}'.bytes()
		keys << be.put_object(b) or { panic(err) }
		blobs << b
	}
	be.flush_with_refs('') or { panic(err) }
	be.release()
	mut be2 := open_pack_object_backend(dir)
	be2.set_active_seal(1000)
	be2.seed_index() or { panic(err) }
	assert be2.active_count() == 5
	for i, k in keys {
		assert be2.get_object(k) or { panic('reopened object ${i} unreadable') } == blobs[i]
	}
	be2.release()
}
