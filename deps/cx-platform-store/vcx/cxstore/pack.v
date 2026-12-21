module cxstore

// CXStore pack-file engine — writer + reader for the append-only,
// content-addressed pack format (docs-src/canonical/cxstore/pack_format.md,
// object_model.md Appendix A). Issue #83.
//
// This increment implements the on-disk pack atom: 64-byte header, an
// append-only entry stream of self-verifying (SHA-256-named) objects, and a
// footer index sorted by hash for O(log n) point lookup. Objects here carry
// opaque byte payloads; the cx ast_bin / B+tree subtree layer (A.2) lands on
// top of this in a later increment.
//
// CRC: uses hash.crc32 for header/footer integrity. pack_format.md targets
// CRC32C (hardware-accelerated) — switching is an isolated change once locked
// (pack_format open question #2). Bloom filter (#84) is written empty here;
// the reader falls through to index binary-search, so it is purely additive.
import crypto.sha256
import compress.zlib
import os
import sync.stdatomic

pub const pack_magic = [u8(`C`), `X`, `P`, `A`, `C`, `K`, 0, 0]
pub const pack_version = u16(1)
// pack_version_keyed — format v2 (#229): every entry is KEYED — its index key
// (the doc_hash slot) is a CALLER-SUPPLIED key rather than the SHA-256 of the
// stored bytes, so the stored bytes need not (and do not) hash to the key. The
// canonical use is encryption-at-rest: the key is the PLAINTEXT content hash and
// the stored bytes are an AEAD envelope (encryption.v layout). Readers of v1
// packs self-verify payloads against the key; v2 entries carry a CRC32 that is
// verified instead (bit-rot detection at the pack layer — end-to-end integrity
// moves to the layer that owns the key↔bytes relation, e.g. the AEAD tag + the
// post-decrypt plaintext-hash check in EncryptingWrapper). A v1-era reader
// REFUSES a v2 pack (unsupported version), never misreads it — that is the
// format-versioning: keyed packs are invisible to old binaries, not silently
// empty.
pub const pack_version_keyed = u16(2)

// pack_version_packed — format v3 (cx-private#784; store.md §10.1, "Digests
// are stored as 32 bytes"): v1 whose entries may carry flag bit 3, a payload in
// the packed byte form (digest_pack.v). Every unkeyed pack this engine writes
// is v3; keyed (v2) packs hold ciphertext and are never packed. A reader that
// knows only v1 and v2 refuses a v3 pack by its version, never misreads it.
pub const pack_version_packed = u16(3)

// pack_entry_packed — entry flag bit 3: the stored payload is in the packed
// byte form; doc_hash still names the unpacked bytes.
const pack_entry_packed = u8(8)
pub const header_size = 64

// Header `flags` bits past bit 0 (pack_format.md "Header", cx-platform-store#15):
// bit 1 — STAMPED: every entry's hash-multicodec slot is 0x0012 (an I1-era
// writer), so the open needs no per-entry walk for v0.15's zero slots (CO-1)
// and an entry's slot is checked when it is read; bit 2 — FOOTER BLOCKS: the
// footer body is covered by a CRC-32 per 64 KiB block, checked on first
// touch, and footer_crc32 covers that table — the open reads the header,
// the trailer and the table, never the whole index. Both are set by every
// pack this engine writes; a pack without them opens as before.
pub const pack_flag_stamped = u16(2)
pub const pack_flag_footer_blocks = u16(4)
pub const pack_footer_block = 65536

// pack_hash_mh_code — the multicodec code stamped into every entry's
// formerly-reserved u16 at entry offset 6 (I1 crypto-agility §4, L34): the
// 32-byte hash slot is self-describing. sha2-256 (0x12) is the registry's
// required default and the only algorithm this engine implements; all 1.0
// algorithms are 32-byte — a non-32-byte digest requires pack v3. Readers
// FAIL CLOSED on every code outside the accept set below. Must match
// cx.cx_hash_registry — pinned by pack_multicodec_test.v.
pub const pack_hash_mh_code = u16(0x12)

// pack_hash_mh_code_legacy_zero — RULED: CO-1 (#974,
// ledger/rulings_2026_08_25_0170_closeout.md). The slot was RESERVED before
// the I1 epoch and v0.15's writer emitted a literal `0` into it. Zero
// therefore MEANS sha2-256 for every pack that can legally exist: v0.15 had
// exactly one hash algorithm, so no zero-slot pack anywhere is named by
// anything else. Reading it as sha2-256 is not a dual-accept of two live
// encodings — it is naming the one algorithm the byte always stood for. The
// accept set is EXACTLY {0x0000, 0x0012}; every other code (including
// registered-but-unimplemented ones like blake3 0x1e) still fails closed,
// because for those the byte would be a claim the engine cannot verify.
//
// Zero is a READ-side compatibility code only: the writer never emits it,
// and the first durable write to a store holding zero-slot entries stamps
// them forward (stamp_pack_hash_slots below), so the zero era ends at the
// first write rather than living on as a second encoding.
pub const pack_hash_mh_code_legacy_zero = u16(0x0000)

// entry_kind enum (pack_format.md)
pub const kind_document = u8(0)
pub const kind_tombstone = u8(1)
pub const kind_meta = u8(2)

// footer membership-filter kind (the formerly-reserved `bloom_seed` u32 slot).
// 0 = legacy Bloom (bloom.v); 1 = xor8 (xorfilter.v). The footer self-describes
// so a reader opens packs from either era — see write_pack_opts / parse_pack.
pub const pack_filter_kind_bloom = u32(0)
pub const pack_filter_kind_xor = u32(1)

// ── little-endian helpers ─────────────────────────────────────────────

fn put_u16(mut b []u8, v u16) {
	b << u8(v)
	b << u8(v >> 8)
}

fn put_u32(mut b []u8, v u32) {
	b << u8(v)
	b << u8(v >> 8)
	b << u8(v >> 16)
	b << u8(v >> 24)
}

fn put_u64(mut b []u8, v u64) {
	for i in 0 .. 8 {
		b << u8(v >> (u64(i) * 8))
	}
}

fn read_u16(b []u8, off int) u16 {
	return u16(b[off]) | (u16(b[off + 1]) << 8)
}

fn read_u32(b []u8, off int) u32 {
	return u32(b[off]) | (u32(b[off + 1]) << 8) | (u32(b[off + 2]) << 16) | (u32(b[off + 3]) << 24)
}

fn read_u64(b []u8, off int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(b[off + i]) << (u64(i) * 8)
	}
	return v
}

fn compare_bytes(a []u8, b []u8) int {
	n := if a.len < b.len { a.len } else { b.len }
	for i in 0 .. n {
		if a[i] != b[i] {
			return int(a[i]) - int(b[i])
		}
	}
	return a.len - b.len
}

// ── object naming ─────────────────────────────────────────────────────

// object_name is the content address of a payload: SHA-256 of the bytes.
pub fn object_name(payload []u8) []u8 {
	// cx-platform-store#60 cut 11: SHA-256 on the stack (object_name_sha256.v)
	return object_name_sum(payload)
}

// ── header ────────────────────────────────────────────────────────────

fn build_header(created_at_ns u64, producer_cap u64, pack_id []u8, version u16) []u8 {
	mut h := []u8{cap: header_size}
	h << pack_magic // 8
	put_u16(mut h, version) // 2
	put_u16(mut h, u16(1) | pack_flag_stamped | pack_flag_footer_blocks) // flags: bit0 = little-endian, bit1 stamped, bit2 footer blocks
	put_u64(mut h, created_at_ns) // 8
	put_u64(mut h, producer_cap) // 8
	mut id := pack_id.clone()
	for id.len < 16 {
		id << u8(0)
	}
	h << id[..16] // 16
	put_u64(mut h, 0) // reserved_0
	put_u64(mut h, 0) // reserved_1
	// h is now 60 bytes (offsets 0..60)
	put_u32(mut h, crc32_ieee(h)) // header_crc32 over bytes 0..60
	return h
}

// ── entry ─────────────────────────────────────────────────────────────

fn build_entry(kind u8, hash []u8, payload []u8, with_crc bool, do_compress bool, keyed bool) []u8 {
	// doc_hash is always over the ORIGINAL payload (identity/dedup unchanged);
	// the stored bytes may be a zlib-compressed image, flagged in entry_flags.
	// keyed (v2, #229): `hash` is a caller-supplied key — the payload does NOT
	// hash to it, so the reader verifies the CRC instead of the hash.
	mut flags := if with_crc { u8(1) } else { u8(0) } // bit0 = crc present
	if keyed {
		flags |= u8(4) // bit2 = keyed (doc_hash is a caller key, not sha256(payload))
	}
	body, pflag := pack_entry_body(payload, keyed)
	flags |= pflag
	c := if do_compress { zlib.compress(body) or { []u8{} } } else { []u8{} }
	use_comp := c.len > 0 && c.len < body.len
	if use_comp {
		flags |= u8(2) // bit1 = payload compressed
	}
	plen := u32(if use_comp { c.len } else { body.len })
	mut elen := u32(44) + plen
	if with_crc {
		elen += 4
	}
	mut e := []u8{cap: int(elen)}
	put_u32(mut e, elen) // entry_length (incl. this prefix)
	e << kind // entry_kind
	e << flags // entry_flags (bit0 crc, bit1 compressed)
	put_u16(mut e, pack_hash_mh_code) // hash-slot multicodec code (was reserved)
	e << hash[..32] // doc_hash (of original payload)
	put_u32(mut e, plen) // payload_length (stored, possibly compressed)
	if use_comp {
		e << c
	} else {
		e << body
	}
	if with_crc {
		put_u32(mut e, if use_comp { crc32_ieee(c) } else { crc32_ieee(body) }) // crc over stored bytes
	}
	return e
}

// ── writer ────────────────────────────────────────────────────────────

struct IndexRecord {
	hash   []u8
	offset u64
	length u32
}

fn cmp_index(a &IndexRecord, b &IndexRecord) int {
	return compare_bytes(a.hash, b.hash)
}

// write_pack seals a new pack file containing the given payloads as Document
// entries. Identical payloads are deduplicated (logical dedup, §5). The file
// is immutable once written.
pub fn write_pack(path string, payloads [][]u8) ! {
	write_pack_opts(path, payloads, false)!
}

// write_pack_opts seals a pack, optionally zlib-compressing each entry payload
// (stored compressed only when it actually shrinks; the doc_hash stays over the
// original bytes, so identity and dedup are unaffected).
pub fn write_pack_opts(path string, payloads [][]u8, compress bool) ! {
	write_pack_kind(path, payloads, compress, pack_filter_kind_xor)!
}

// write_pack_kind is write_pack_opts parameterized by the footer membership-filter
// kind. Production always writes xor8 (pack_filter_kind_xor); the bloom path
// (pack_filter_kind_bloom) exists so the back-compat reader can be exercised
// against a genuine legacy footer in tests.
fn write_pack_kind(path string, payloads [][]u8, compress bool, filter_kind u32) ! {
	mut keys := [][]u8{cap: payloads.len}
	for p in payloads {
		keys << sha256.sum256(p)
	}
	_ := write_pack_entries(path, keys, payloads, compress, filter_kind, false, false)!
}

// write_pack_named seals a v1 content-addressed pack from entries whose keys
// are already their object_name (a pack backend's staged and active-log
// entries: put_object/put_named name them, and an active-log replay verifies
// every record's key against its bytes) — write_pack without hashing every
// payload a second time (cx-platform-store#17). Same bytes on disk.
pub fn write_pack_named(path string, entries []KeyedPayload) ! {
	mut keys := [][]u8{cap: entries.len}
	mut blobs := [][]u8{cap: entries.len}
	for e in entries {
		keys << e.key
		blobs << e.blob
	}
	_ := write_pack_entries(path, keys, blobs, false, pack_filter_kind_xor, false, false)!
}

// KeyedPayload — one keyed pack entry: a caller-supplied 32-byte key plus the
// bytes stored under it (v2 format, #229). For encryption-at-rest the key is the
// PLAINTEXT content hash and blob is the AEAD envelope.
pub struct KeyedPayload {
pub:
	key  []u8
	blob []u8
}

// write_pack_keyed seals a v2 KEYED pack: each entry is indexed by its
// caller-supplied key, and the stored bytes are NOT required to hash to it
// (integrity at this layer = per-entry CRC32; the key↔bytes relation is owned by
// the caller, e.g. EncryptingWrapper's AEAD tag + post-decrypt hash check).
// Entries with a duplicate key are deduplicated (first wins — keys are
// content-derived, so duplicates carry equivalent envelopes). No compression:
// the canonical payloads are ciphertext envelopes, which do not shrink.
pub fn write_pack_keyed(path string, entries []KeyedPayload) ! {
	mut keys := [][]u8{cap: entries.len}
	mut blobs := [][]u8{cap: entries.len}
	for e in entries {
		if e.key.len != 32 {
			return error('cxstore: keyed pack entry key must be 32 bytes (got ${e.key.len})')
		}
		keys << e.key
		blobs << e.blob
	}
	_ := write_pack_entries(path, keys, blobs, false, pack_filter_kind_xor, true, false)!
}

// write_pack_entries is the shared writer core: parallel keys/blobs arrays, one
// entry per distinct key. keyed=false ⇒ v1 (keys are the payload hashes, entries
// self-verify); keyed=true ⇒ v2 (caller keys, flag bit2 on every entry).
fn write_pack_entries(path string, keys [][]u8, blobs [][]u8, compress bool, filter_kind u32, keyed bool, image bool) !int {
	mut src := PackBlobsHeld{
		blobs: blobs
	}
	return write_pack_entries_src(path, keys, mut src, compress, filter_kind, keyed, image)
}

// PackBlobs — where write_pack_entries_src reads entry i's bytes: a slice it
// copies into the staging buffer before it asks for the next entry, so a
// source may hand out a view of a buffer it refills (the seal's log window,
// cx-platform-store#194).
interface PackBlobs {
mut:
	blob(i int) ![]u8
}

// PackBlobsHeld — the entries' bytes held whole by the caller.
struct PackBlobsHeld {
	blobs [][]u8
}

fn (mut h PackBlobsHeld) blob(i int) ![]u8 {
	return h.blobs[i]
}

// write_pack_entries_src is write_pack_entries with entry i's bytes read from
// `src`, in input order, one entry at a time.
fn write_pack_entries_src(path string, keys [][]u8, mut src PackBlobs, compress bool, filter_kind u32, keyed bool, image bool) !int {
	// cx-platform-store#17: STREAMED. The pack used to be built whole in the
	// heap — every entry as its own allocation appended to one growing
	// buffer, a hex-string map for the dedup, an index record per entry — so
	// a fold of two 64 Ki-object segments held ~800 bytes per object at once
	// and the merged image twice over while the buffer doubled: the 30-90 MB
	// spikes of a single writer's heap. Now the dedup is a sort of entry
	// indices by key (first occurrence wins, as before), entries go to the
	// file through a staging buffer in input order, and only the footer
	// (44 bytes per entry plus the filter) is built in memory. Same bytes on
	// disk.
	version := if keyed { pack_version_keyed } else { pack_version_packed }
	n := keys.len
	mut ki := []PackKeyIdx{cap: n}
	for i in 0 .. n {
		ki << PackKeyIdx{
			key: keys[i]
			idx: i
		}
	}
	ki.sort_with_compare(cmp_pack_key_idx)
	mut order := []int{cap: n}
	mut keep := []bool{len: n}
	for k, e in ki {
		order << e.idx
		keep[e.idx] = k == 0 || compare_bytes(ki[k - 1].key, e.key) != 0
	}
	mut offs := []u64{len: n}
	mut lens := []u32{len: n}
	mut f := os.create(path)!
	defer {
		f.close()
	}
	mut buf := []u8{cap: pack_write_stage}
	// https://github.com/cx-home/cx-platform-store/issues/207: the staging buffer goes back to
	// the collector's pool when the pack is written, so the next pack write takes its span
	// again instead of a fresh 64 KiB one (a sweep's second compaction carved its own)
	defer {
		unsafe { buf.free() }
	}
	buf << build_header(0, 0, []u8{}, version)
	mut at := u64(buf.len)
	mut scratch := []u8{cap: 4096}
	for i in 0 .. n {
		if !keep[i] {
			continue
		}
		l := pack_stage_entry(mut f, mut buf, kind_document, keys[i], src.blob(i)!, true,
			compress, keyed, mut scratch)!
		offs[i] = at
		lens[i] = l
		at += u64(l)
	}
	mut footer := []u8{cap: 4 + 44 * n + 64}
	mut uniq := 0
	for i in order {
		if keep[i] {
			uniq++
		}
	}
	put_u32(mut footer, u32(uniq)) // index_count
	for i in order {
		if !keep[i] {
			continue
		}
		footer << keys[i][..32]
		put_u64(mut footer, offs[i])
		put_u32(mut footer, lens[i])
	}
	// Membership filter (#84) — fast-negative accelerator built from the object
	// set. The footer self-describes which KIND via the formerly-reserved
	// `bloom_seed` field, now `filter_kind`: 0 = Bloom (legacy), 1 = xor8. New
	// packs write the xor8 filter (xorfilter.v) — ~1.23 B/key at a lower FPR than
	// the Bloom — reusing the exact footer slots (no layout change): the
	// fingerprint array goes in the bits blob, `bloom_k` is 0, `filter_kind` = 1,
	// and the deterministic build seed rides the `bloom_m_log2` slot. A reader
	// dispatches on filter_kind, so packs written by either era still open.
	// Footer blocks (flags bit 2): a CRC-32 per 64 KiB of the footer body, then
	// the block count; footer_crc32 covers the table and the count.
	pack_footer_finish(mut footer, uniq, filter_kind)
	if buf.len > 0 {
		f.write(buf)!
		buf.clear()
	}
	f.write(footer)!
	mut tail := []u8{cap: 8}
	put_u64(mut tail, u64(footer.len)) // 8-byte footer length at EOF
	f.write(tail)!
	// #624: durable-on-return — flush the stdio buffer to the kernel and
	// fsync to media before reporting the pack written. A journal receipt
	// implies durability; without the fsync a power loss after the ack could
	// drop an acked entry (process kill alone never could — the page cache
	// survives it — but the contract is power-loss durability).
	// A background seal's segment (`image`) is synced plain: the seal's
	// manifest append, flushed `full` before the adoption names the segment,
	// drains it (image_sync).
	f.flush()
	synced := if image { image_sync(f.fd) } else { durable_sync(f.fd, .full) }
	if !synced {
		return error('cxstore: pack ${path}: fsync failed')
	}
	return uniq
}

// write_pack_merge writes the fold of sorted packs `srcs` (lowest segment
// first) to `path`: a k-way merge of their footer indexes, which are sorted
// by key, so the output's entries are in key order and a key present in
// several sources is taken from the FIRST (the lower segment's — the rule
// write_pack_entries applies by input order). cx-platform-store#17: nothing
// per object is held but its 44-byte footer record; each payload is a view
// of its source's mapped pages, verified as a read verifies it and copied
// straight into the 1 MiB staging buffer. The fold used to collect a cloned
// payload and two slices per object first (a 131k-object fold held ~40 MB of
// a single writer's heap). Returns the merged entry count.
fn write_pack_merge(path string, srcs []PackReader, filter_kind u32, keyed bool) !int {
	mut sc := FoldScratch{}
	return write_pack_merge_held(path, srcs, filter_kind, keyed, false, mut sc)
}

// write_pack_merge_held is write_pack_merge; with `lean` (cx-private#2037
// P28X M5, CX_2037_FOLDLEAN=1) through the driver's held FoldScratch: the
// staging buffer, the footer (sized for its filter and block table up front),
// the record windows and the filter's build arrays are the scratch's, and an
// entry of a source read by descriptor is read ONCE into the held entry
// buffer (the base reads it twice, each into a fresh copy). The bytes
// written are the same.
fn write_pack_merge_held(path string, srcs []PackReader, filter_kind u32, keyed bool, lean bool, mut sc FoldScratch) !int {
	version := if keyed { pack_version_keyed } else { pack_version_packed }
	mut total := 0
	for r in srcs {
		total += int(r.count)
	}
	mut pos := []int{len: srcs.len}
	// cx-private#2037 P10X: a source read by pread reads its index a window
	// of whole records at a time (rec_at); a mapped one is read in place
	mut curs := if lean { unsafe { sc.curs } } else { []PackRecCur{len: srcs.len} }
	if lean {
		for curs.len < srcs.len {
			curs << PackRecCur{}
		}
		for mut c in curs {
			c.first = 0
			c.n = 0
		}
	}
	defer {
		if lean {
			sc.curs = curs
		}
	}
	mut f := os.create(path)!
	defer {
		f.close()
	}
	mut buf := if lean && sc.stage.cap >= pack_write_stage {
		unsafe { sc.stage }
	} else {
		[]u8{cap: pack_write_stage}
	}
	// a held buffer is emptied in place: clear() drops a buffer that has
	// been sliced (the footer is, by its filter build and CRC blocks)
	unsafe {
		buf.len = 0
	}
	buf << build_header(0, 0, []u8{}, version)
	mut at := u64(buf.len)
	mut scratch := if lean && sc.scratch.cap > 0 { unsafe { sc.scratch } } else { []u8{cap: 4096} }
	mut unpacked := if lean && sc.unpacked.cap > 0 {
		unsafe { sc.unpacked }
	} else {
		[]u8{cap: 4096}
	}
	// lean: the footer's whole size up front — the index, the xor8 filter
	// (1.23·n + 32 + its 13 header bytes), the block CRC table — so the
	// filter's append never moves it
	fcap := if lean {
		4 + 44 * total + int(1.23 * f64(total)) + 64 +
			4 * ((4 + 46 * total + 128) / pack_footer_block + 2) + 64
	} else {
		4 + 44 * total + 64
	}
	mut footer := if lean && sc.footer.cap >= fcap { unsafe { sc.footer } } else { []u8{cap: fcap} }
	unsafe {
		footer.len = 0
	}
	defer {
		if lean {
			sc.stage = buf
			sc.scratch = scratch
			sc.unpacked = unpacked
			sc.footer = footer
		}
	}
	put_u32(mut footer, 0) // index_count, set below
	mut uniq := 0
	for {
		// the smallest key at any source's cursor; ties go to the lowest source
		mut pick := -1
		for s in 0 .. srcs.len {
			if pos[s] >= int(srcs[s].count) {
				continue
			}
			if pick < 0 {
				pick = s
				continue
			}
			kr := srcs[s].rec_at(mut curs[s], pos[s])
			pr := srcs[pick].rec_at(mut curs[pick], pos[pick])
			if kr.len < 44 || pr.len < 44 {
				return error('cxpack fold: a source footer index is unreadable')
			}
			if compare_bytes(kr[..32], pr[..32]) < 0 {
				pick = s
			}
		}
		if pick < 0 {
			break
		}
		r := srcs[pick]
		rb := r.rec_at(mut curs[pick], pos[pick])
		if rb.len < 44 {
			return error('cxpack fold: a source footer index is unreadable')
		}
		key := rb[..32]
		// the same key at a later source's cursor is the duplicate dropped
		for s in pick + 1 .. srcs.len {
			if pos[s] < int(srcs[s].count) {
				kr := srcs[s].rec_at(mut curs[s], pos[s])
				if kr.len < 44 {
					return error('cxpack fold: a source footer index is unreadable')
				}
				if compare_bytes(kr[..32], key) == 0 {
					pos[s]++
				}
			}
		}
		mut eoff := i64(read_u64(rb, 32)) // https://github.com/cx-home/cx-platform-store/issues/223: a source past 2 GiB
		mut l := u32(0)
		mut er := r
		if lean && r.fd >= 0 {
			// the entry read once into the held buffer (an image of its own,
			// as fd_entry's); the checks below read it at 0
			er = r.fd_entry_held(eoff, mut sc.entry) or {
				return error('cxpack fold: object ${key.hex()} unreadable')
			}
			eoff = 0
		}
		if stored := er.entry_packed_checked(eoff, mut unpacked) {
			// cx-private#784: an entry already packed is copied as stored,
			// verified as a read verifies it — never unpacked and packed again
			l = pack_stage_stored(mut f, mut buf, key, stored)!
		} else {
			payload := er.entry_payload_view(eoff) or {
				return error('cxpack fold: object ${key.hex()} unreadable')
			}
			l = pack_stage_entry(mut f, mut buf, kind_document, key, payload, true, false,
				keyed, mut scratch)!
		}
		footer << key
		put_u64(mut footer, at)
		put_u32(mut footer, l)
		at += u64(l)
		uniq++
		pos[pick]++
	}
	footer[0] = u8(uniq) // index_count, little-endian as put_u32 writes it
	footer[1] = u8(uniq >> 8)
	footer[2] = u8(uniq >> 16)
	footer[3] = u8(uniq >> 24)
	if lean {
		pack_footer_finish_held(mut footer, uniq, filter_kind, mut sc)
	} else {
		pack_footer_finish(mut footer, uniq, filter_kind)
	}
	if buf.len > 0 {
		f.write(buf)!
		buf.clear()
	}
	f.write(footer)!
	mut tail := []u8{cap: 8}
	put_u64(mut tail, u64(footer.len))
	f.write(tail)!
	f.flush()
	if !durable_sync(f.fd, .full) {
		return error('cxstore: pack ${path}: fsync failed')
	}
	return uniq
}

// pack_footer_finish appends the membership filter over the footer's own
// index records (4 + 44·i), the manifest-hash count and the CRC block table
// to `footer` — write_pack_entries' footer tail, for a writer that built the
// index records as it went.
fn pack_footer_finish(mut footer []u8, uniq int, filter_kind u32) {
	if filter_kind == pack_filter_kind_xor {
		xf := build_xor_filter_keys(XorKeys{
			flat:   footer
			off:    4
			stride: 44
			n:      uniq
		})
		put_u32(mut footer, u32(xf.fingerprints.len)) // filter_length
		footer << xf.fingerprints
		footer << u8(0) // bloom_k (unused for xor8)
		put_u32(mut footer, pack_filter_kind_xor) // filter_kind (was bloom_seed)
		put_u32(mut footer, u32(xf.seed)) // build seed (was bloom_m_log2)
	} else {
		mut hashes := [][]u8{cap: uniq}
		for i in 0 .. uniq {
			hashes << footer[4 + 44 * i..4 + 44 * i + 32]
		}
		bloom := build_bloom(hashes)
		put_u32(mut footer, u32(bloom.bits.len)) // filter_length
		footer << bloom.bits
		footer << bloom.k // bloom_k
		put_u32(mut footer, pack_filter_kind_bloom) // filter_kind
		put_u32(mut footer, bloom.m_log2) // bloom_m_log2
	}
	put_u32(mut footer, 0) // manifest_hash_count
	body_len := footer.len
	nb := (body_len + pack_footer_block - 1) / pack_footer_block
	tab_at := footer.len
	for i in 0 .. nb {
		lo := i * pack_footer_block
		hi := if lo + pack_footer_block < body_len { lo + pack_footer_block } else { body_len }
		put_u32(mut footer, crc32_ieee(footer[lo..hi]))
	}
	put_u32(mut footer, u32(nb))
	put_u32(mut footer, crc32_ieee(footer[tab_at..])) // footer_crc32
}

// pack_footer_finish_held is pack_footer_finish building the xor8 filter in
// the fold driver's held arrays (cx-private#2037 P28X M5, CX_2037_FOLDLEAN)
fn pack_footer_finish_held(mut footer []u8, uniq int, filter_kind u32, mut sc FoldScratch) {
	if filter_kind == pack_filter_kind_xor {
		xf := build_xor_filter_keys_held(XorKeys{
			flat:   footer
			off:    4
			stride: 44
			n:      uniq
		}, mut sc)
		put_u32(mut footer, u32(xf.fingerprints.len)) // filter_length
		footer << xf.fingerprints
		footer << u8(0) // bloom_k (unused for xor8)
		put_u32(mut footer, pack_filter_kind_xor) // filter_kind (was bloom_seed)
		put_u32(mut footer, u32(xf.seed)) // build seed (was bloom_m_log2)
	} else {
		mut hashes := [][]u8{cap: uniq}
		for i in 0 .. uniq {
			hashes << footer[4 + 44 * i..4 + 44 * i + 32]
		}
		bloom := build_bloom(hashes)
		put_u32(mut footer, u32(bloom.bits.len)) // filter_length
		footer << bloom.bits
		footer << bloom.k // bloom_k
		put_u32(mut footer, pack_filter_kind_bloom) // filter_kind
		put_u32(mut footer, bloom.m_log2) // bloom_m_log2
	}
	put_u32(mut footer, 0) // manifest_hash_count
	body_len := footer.len
	nb := (body_len + pack_footer_block - 1) / pack_footer_block
	tab_at := footer.len
	for i in 0 .. nb {
		lo := i * pack_footer_block
		hi := if lo + pack_footer_block < body_len { lo + pack_footer_block } else { body_len }
		put_u32(mut footer, crc32_ieee(footer[lo..hi]))
	}
	put_u32(mut footer, u32(nb))
	put_u32(mut footer, crc32_ieee(footer[tab_at..])) // footer_crc32
}

// PackKeyIdx — an entry's key and input index, sorted by (key, index) so the
// first occurrence of a key is the one kept.
struct PackKeyIdx {
	key []u8
	idx int
}

fn cmp_pack_key_idx(a &PackKeyIdx, b &PackKeyIdx) int {
	c := compare_bytes(a.key, b.key)
	if c != 0 {
		return c
	}
	return if a.idx < b.idx {
		-1
	} else if a.idx > b.idx {
		1
	} else {
		0
	}
}

// pack_write_stage — the pack writers' staging buffer (bytes;
// https://github.com/cx-home/cx-platform-store/issues/158). A seal or a fold
// writes run objects (tens of KB each) through it. It was 1 MiB, and an entry
// that pushed it past its cap doubled it to 2 MiB: 3 MB of new collector spans
// at a process's first seal and ~1.9 MB at its first fold, held for good on
// 16 KB pages. 64 KiB is a size the collector's pool serves, and the stage
// never grows (pack_stage_entry, pack_stage_stored): a fold's stage does not
// follow its pack's size.
const pack_write_stage = 64 * 1024

// pack_stage_entry puts one entry — pack_put_entry's bytes — to `f` through
// the stage `buf` and answers its length. The stage never grows past its cap:
// it is written out first when the entry would not fit, and the stored bytes
// of an entry longer than the stage go to the file in place (its 44-byte head
// and its CRC are staged).
fn pack_stage_entry(mut f os.File, mut buf []u8, kind u8, hash []u8, payload []u8, with_crc bool, do_compress bool, keyed bool, mut scratch []u8) !u32 {
	mut flags := if with_crc { u8(1) } else { u8(0) }
	if keyed {
		flags |= u8(4)
	}
	body, pflag := pack_entry_body_into(payload, keyed, mut scratch)
	flags |= pflag
	c := if do_compress { zlib.compress(body) or { []u8{} } } else { []u8{} }
	use_comp := c.len > 0 && c.len < body.len
	if use_comp {
		flags |= u8(2)
	}
	stored := if use_comp { c } else { body }
	plen := u32(stored.len)
	mut elen := u32(44) + plen
	if with_crc {
		elen += 4
	}
	if buf.len > 0 && buf.len + int(elen) > buf.cap {
		f.write(buf)!
		unsafe {
			buf.len = 0
		}
	}
	put_u32(mut buf, elen)
	buf << kind
	buf << flags
	put_u16(mut buf, pack_hash_mh_code)
	buf << hash[..32]
	put_u32(mut buf, plen)
	if buf.len + stored.len + 4 > buf.cap {
		f.write(buf)!
		unsafe {
			buf.len = 0
		}
		f.write(stored)!
	} else {
		buf << stored
	}
	if with_crc {
		put_u32(mut buf, crc32_ieee(stored))
	}
	return elen
}

// pack_put_entry appends one entry to `buf` — build_entry's bytes, without
// the per-entry allocation — and answers its length.
fn pack_put_entry(mut buf []u8, kind u8, hash []u8, payload []u8, with_crc bool, do_compress bool, keyed bool, mut scratch []u8) u32 {
	mut flags := if with_crc { u8(1) } else { u8(0) }
	if keyed {
		flags |= u8(4)
	}
	body, pflag := pack_entry_body_into(payload, keyed, mut scratch)
	flags |= pflag
	c := if do_compress { zlib.compress(body) or { []u8{} } } else { []u8{} }
	use_comp := c.len > 0 && c.len < body.len
	if use_comp {
		flags |= u8(2)
	}
	plen := u32(if use_comp { c.len } else { body.len })
	mut elen := u32(44) + plen
	if with_crc {
		elen += 4
	}
	put_u32(mut buf, elen)
	buf << kind
	buf << flags
	put_u16(mut buf, pack_hash_mh_code)
	buf << hash[..32]
	put_u32(mut buf, plen)
	if use_comp {
		buf << c
	} else {
		buf << body
	}
	if with_crc {
		put_u32(mut buf, if use_comp { crc32_ieee(c) } else { crc32_ieee(body) })
	}
	return elen
}

// pack_stage_stored puts pack_put_stored's entry to `f` through the stage
// `buf` (pack_stage_entry's rules: the stage never grows) and answers its length
fn pack_stage_stored(mut f os.File, mut buf []u8, hash []u8, stored []u8) !u32 {
	elen := u32(44 + stored.len + 4)
	if buf.len > 0 && buf.len + int(elen) > buf.cap {
		f.write(buf)!
		unsafe {
			buf.len = 0
		}
	}
	put_u32(mut buf, elen)
	buf << kind_document
	buf << u8(1) | pack_entry_packed
	put_u16(mut buf, pack_hash_mh_code)
	buf << hash[..32]
	put_u32(mut buf, u32(stored.len))
	if buf.len + stored.len + 4 > buf.cap {
		f.write(buf)!
		unsafe {
			buf.len = 0
		}
		f.write(stored)!
	} else {
		buf << stored
	}
	put_u32(mut buf, crc32_ieee(stored))
	return elen
}

// pack_put_stored appends an unkeyed document entry whose payload is ALREADY
// in the packed form (`stored`, from a verified source entry): flag bits 0 and
// 3, the CRC over the stored bytes. Answers its length.
fn pack_put_stored(mut buf []u8, hash []u8, stored []u8) u32 {
	elen := u32(44 + stored.len + 4)
	put_u32(mut buf, elen)
	buf << kind_document
	buf << u8(1) | pack_entry_packed
	put_u16(mut buf, pack_hash_mh_code)
	buf << hash[..32]
	put_u32(mut buf, u32(stored.len))
	buf << stored
	put_u32(mut buf, crc32_ieee(stored))
	return elen
}

// pack_entry_body answers the bytes an entry stores for `payload`: the packed
// form (flag bit 3) when it is shorter and the entry is not keyed, else the
// payload itself (cx-private#784).
@[inline]
fn pack_entry_body(payload []u8, keyed bool) ([]u8, u8) {
	if !keyed {
		if p := digest_pack(payload) {
			return p, pack_entry_packed
		}
	}
	return payload, u8(0)
}

// pack_entry_body_into is pack_entry_body packing through `scratch` (one
// buffer for a whole pack write): the answer is a view of `scratch` or of
// `payload`, valid until the next call.
@[inline]
// https://github.com/cx-home/v/issues/125 P4: the packing runs in a GC-safe region
// (digest_pack_into_safe), so a stop does not mach-suspend a fold or seal inside it.
fn pack_entry_body_into(payload []u8, keyed bool, mut scratch []u8) ([]u8, u8) {
	if !keyed && digest_pack_into_safe(payload, mut scratch) {
		return scratch, pack_entry_packed
	}
	return payload, u8(0)
}

fn C.fsync(fd int) int

// ── forward-stamp migration (RULED: CO-1, #974) ───────────────────────

// stamp_pack_hash_slots migrates a SEALED pack forward in place: every entry
// whose hash-multicodec slot still reads v0.15's zero is rewritten to
// sha2-256 (0x0012). Returns the number of slots stamped (0 when the pack is
// already current — the case for every pack this engine wrote).
//
// In-place is sound because the slot is covered by NOTHING that names the
// pack's contents. Verified against this file's four integrity computations:
//
//   header_crc32  — crc32_ieee(data[..60]); the slot lives at entry+6, and
//                   entries start at header_size (64). Outside.
//   footer_crc32  — crc32_ieee(footer[..len-4]); the slot is in the ENTRY
//                   stream, which the footer only points AT. Outside.
//   entry crc32   — crc32_ieee(stored), the stored payload bytes at
//                   entry+44..+44+plen. Outside (bytes 4..44 of an entry —
//                   kind, flags, this slot, doc_hash, payload_length — are
//                   covered by no checksum at all).
//   doc_hash      — sha256 over the ORIGINAL payload, never over entry bytes.
//
// There is no signature anywhere in this module. entry_length is untouched,
// so the entry chain and every footer offset stay valid. This is the same
// property the I1 in-repo stamp migration of the committed registry packs
// relied on.
//
// Crash-safe without a temp-file dance: each slot is one 2-byte positional
// write, and BOTH the pre-state (0x0000) and the post-state (0x0012) are
// accepted by the reader as sha2-256. Any interruption therefore leaves a
// pack that opens and reads exactly as it did before — the migration is
// idempotent and every intermediate state is legal. Rewriting the whole file
// would be strictly worse: it would put a torn/truncated pack in the window
// the atomic-rename paths (#302/#624) exist to prevent.
pub fn stamp_pack_hash_slots(path string) !int {
	pack_whole_size_ok(path)!
	data := os.read_bytes(path)!
	r := parse_pack(data)!
	if r.legacy_hash_slots == 0 {
		return 0
	}
	mut slots := []u64{cap: r.legacy_hash_slots}
	for i in 0 .. int(r.count) {
		rec_off := int(r.index_off) + i * 44
		eoff := read_u64(data, rec_off + 32)
		if read_u16(data, int(eoff) + 6) == pack_hash_mh_code_legacy_zero {
			slots << eoff + 6
		}
	}
	mut stamp := []u8{cap: 2}
	put_u16(mut stamp, pack_hash_mh_code)
	mut f := os.open_file(path, 'r+')!
	for off in slots {
		f.write_to(off, stamp) or {
			f.close()
			return error('cxstore: hash-multicodec stamp failed at offset ${off} in ${path}: ${err.msg()}')
		}
	}
	// Durable-on-return, matching write_pack_entries: a migration that is
	// acked but not on media would silently re-run (harmlessly) — but the
	// contract here is the same power-loss durability the writer gives.
	f.flush()
	durable_sync(f.fd, .full)
	f.close()
	return slots.len
}

// ── reader ────────────────────────────────────────────────────────────

pub struct PackReader {
mut:
	data    []u8
	map_ptr voidptr // non-nil when `data` is an mmap view (see open_pack_mapped)
	map_len usize
	// cx-private#2037 LEVERS P10X (CX_2037_PACKFD): a held pack read by
	// pread (open_pack_fd) — `data` is empty, `fd` its descriptor in the
	// held-pack table, (fdev, fino) the file's identity the warm read finds
	// it by, ftabb its footer block table; -1 for every other reader
	fd    int = -1
	fdev  u64
	fino  u64
	fsize i64
	ftabb []u8
pub:
	count     u32
	index_off i64 // byte offset of the first index record
	// keyed — true for a v2 pack (#229): entry keys are caller-supplied (not the
	// payload hash). A backend opened in the wrong mode rejects the pack rather
	// than misreading it (an encrypted store opened without its key must error,
	// never appear empty/corrupt).
	keyed bool
	// Exactly one membership filter is populated per the footer's filter_kind;
	// the other stays empty. r.maybe_has dispatches. Both empty (no/garbage
	// filter) → maybe_has conservatively true (the index stays authoritative).
	bloom Bloom     // populated for legacy (filter_kind == 0) packs
	xor   XorFilter // populated for xor8 (filter_kind == 1) packs
	// legacy_hash_slots — how many indexed entries still carry v0.15's zero
	// hash-multicodec slot (RULED: CO-1, #974). Zero for every pack this
	// engine has ever written. A non-zero count is the migration signal the
	// write path reads: the owning backend records the path and the next
	// durable write stamps those slots to 0x0012 via stamp_pack_hash_slots.
	legacy_hash_slots int
	// cx-platform-store#15 — flags bit 1 (stamped) and bit 2 (footer blocks):
	// the footer body [fbody, fbody + fbody_len) is checked block by block
	// on first touch against the table at `ftab`; fok marks checked blocks.
	stamped   bool
	fblocks   bool
	fbody     i64
	fbody_len int
	ftab      i64
	fok       []u8
	xor_at    i64 // absolute offset of the xor8 fingerprints (fblocks packs)
	// cx-platform-store#17 — an fblocks xor pack's probe state, shared by the
	// reader's copies: [probes so far, 0 = checking slot by slot | 1 = whole
	// fingerprint range checked | 2 = a fingerprint block failed its CRC]
	xck []int
}

// pack_xor_whole_after — the probe after which an fblocks pack checks its whole
// fingerprint range once and then reads slots without a per-probe block check.
// A reader that answers a few lookups never pays the whole check.
const pack_xor_whole_after = 64

// fchk checks every footer block [off, off+n) touches (absolute offsets),
// once; false = a block fails its CRC (corruption) or the range is outside
// the footer body. Always true for a pack without footer blocks (its whole
// footer was checked at open).
pub fn (r &PackReader) fchk(off i64, n int) bool {
	if !r.fblocks {
		return true
	}
	// the footer body is at most max_int bytes (refused at open past it): a
	// footer-relative offset is an int once it is inside the body
	// (https://github.com/cx-home/cx-platform-store/issues/223)
	rel64 := off - r.fbody
	if rel64 < 0 || n < 0 || rel64 + n > i64(r.fbody_len) {
		return false
	}
	rel := int(rel64)
	last := if n > 0 { (rel + n - 1) / pack_footer_block } else { rel / pack_footer_block }
	for b in rel / pack_footer_block .. last + 1 {
		if r.fok[b] == 1 {
			continue
		}
		lo := r.fbody + b * pack_footer_block
		hi := if b * pack_footer_block + pack_footer_block < r.fbody_len {
			lo + pack_footer_block
		} else {
			r.fbody + r.fbody_len
		}
		if r.fd >= 0 {
			if !r.fd_block_ok(b, lo, hi) {
				return false
			}
		} else if crc32_ieee(r.data[int(lo)..int(hi)]) != read_u32(r.data, int(r.ftab) + 4 * b) {
			return false
		}
		unsafe {
			mut ok := r.fok
			ok[b] = 1
		}
	}
	return true
}

// fchk_held is fchk reading a held pack's blocks into `blk`, a buffer the fold
// driver holds (cx-private#2037 P28X M5, CX_2037_FOLDLEAN)
fn (r &PackReader) fchk_held(off i64, n int, mut blk []u8) bool {
	if !r.fblocks {
		return true
	}
	// the footer body is at most max_int bytes (refused at open past it): a
	// footer-relative offset is an int once it is inside the body
	// (https://github.com/cx-home/cx-platform-store/issues/223)
	rel64 := off - r.fbody
	if rel64 < 0 || n < 0 || rel64 + n > i64(r.fbody_len) {
		return false
	}
	rel := int(rel64)
	last := if n > 0 { (rel + n - 1) / pack_footer_block } else { rel / pack_footer_block }
	for b in rel / pack_footer_block .. last + 1 {
		if r.fok[b] == 1 {
			continue
		}
		lo := r.fbody + b * pack_footer_block
		hi := if b * pack_footer_block + pack_footer_block < r.fbody_len {
			lo + pack_footer_block
		} else {
			r.fbody + r.fbody_len
		}
		if r.fd >= 0 {
			if !r.fd_block_ok_held(b, lo, hi, mut blk) {
				return false
			}
		} else if crc32_ieee(r.data[int(lo)..int(hi)]) != read_u32(r.data, int(r.ftab) + 4 * b) {
			return false
		}
		unsafe {
			mut ok := r.fok
			ok[b] = 1
		}
	}
	return true
}

// maybe_has returns false only if the object is DEFINITELY absent from this
// pack, dispatching to whichever membership filter the footer carried.
pub fn (r &PackReader) maybe_has(hash []u8) bool {
	if r.xor.fingerprints.len > 0 {
		return r.maybe_has_words(xor_words(hash), hash)
	}
	return r.bloom.maybe_has(hash)
}

// maybe_has_words is maybe_has for a key whose digest words the caller read
// once: PackObjectBackend.packs_have asks every held pack about one key
// (cx-platform-store#17). An fblocks pack's fingerprints are a view of the
// mapped footer, so their blocks are checked before they are read: the three
// slots' blocks per probe until the pack's whole fingerprint range has been
// checked once (xor_whole_ok), and then the slots are read directly.
pub fn (r &PackReader) maybe_has_words(w XorWords, hash []u8) bool {
	if r.xor.fingerprints.len == 0 {
		return r.bloom.maybe_has(hash)
	}
	h := xor_mix_words(w, r.xor.seed)
	s0, s1, s2 := xor_slots_of(h, r.xor.block_len)
	if r.fblocks && !r.xor_whole_ok() {
		if !r.fchk(r.xor_at + int(s0), 1) || !r.fchk(r.xor_at + int(s1), 1)
			|| !r.fchk(r.xor_at + int(s2), 1) {
			return true // unverifiable → the index decides (and refuses)
		}
	}
	fp := r.xor.fingerprints
	return (fp[s0] ^ fp[s1] ^ fp[s2]) == xor_fp(h)
}

// xor_whole_ok — the pack's whole fingerprint range has passed its block CRCs.
// Counted per reader; at the pack_xor_whole_after-th probe the range is checked
// once, and a failing block keeps the reader on the per-slot check for good.
fn (r &PackReader) xor_whole_ok() bool {
	if r.xck.len < 2 {
		return false
	}
	match r.xck[1] {
		1 {
			return true
		}
		2 {
			return false
		}
		else {}
	}

	unsafe {
		mut c := r.xck
		c[0]++
		if c[0] < pack_xor_whole_after {
			return false
		}
		c[1] = if r.fchk(r.xor_at, r.xor.fingerprints.len) { 1 } else { 2 }
	}
	return r.xck[1] == 1
}

// open_pack mmaps-equivalently loads and validates a sealed pack.
pub fn open_pack(path string) !PackReader {
	pack_whole_size_ok(path)!
	data := os.read_bytes(path)!
	return parse_pack(data)!
}

// pack_whole_size_ok refuses, typed, a pack a reader would hold whole in one
// []u8 (read_bytes, a map): a V array's length is an int, so past max_int it
// would wrap (https://github.com/cx-home/cx-platform-store/issues/223). Such a
// pack is read by descriptor (open_pack_fd), which holds no whole image.
fn pack_whole_size_ok(path string) ! {
	size := os.file_size(path)
	if size > u64(max_int) {
		return error('cxstore: pack over 2 GiB needs the descriptor reader: ${path} (${size} B)')
	}
}

// close releases an mmap-backed pack (no-op for read_bytes-backed packs). After
// close the reader's bytes are invalid and must not be used.
pub fn (r &PackReader) close() {
	$if linux || macos {
		if r.fd >= 0 {
			pack_fd_let_go(r.fd)
			return
		}
		r.unmap()
	}
}

// parse_pack validates a pack byte image (from read_bytes or an mmap view) and
// builds the reader (header/footer CRC, index offset, bloom).
fn parse_pack(data []u8) !PackReader {
	if data.len < header_size + 8 {
		return error('cxstore: pack too small')
	}
	for i in 0 .. 8 {
		if data[i] != pack_magic[i] {
			return error('cxstore: bad magic')
		}
	}
	ver := read_u16(data, 8)
	if ver != pack_version && ver != pack_version_keyed && ver != pack_version_packed {
		return error('cxstore: unsupported version')
	}
	if crc32_ieee(data[..60]) != read_u32(data, 60) {
		return error('cxstore: header crc mismatch')
	}
	flen := read_u64(data, data.len - 8)
	footer_start := data.len - 8 - int(flen)
	if footer_start < header_size || footer_start > data.len - 8 {
		return error('cxstore: bad footer length')
	}
	full_footer := data[footer_start..data.len - 8]
	if full_footer.len < 4 {
		return error('cxstore: footer too small')
	}
	hflags := read_u16(data, 10)
	fblocks := hflags & pack_flag_footer_blocks != 0
	stamped := hflags & pack_flag_stamped != 0
	mut footer := unsafe { full_footer }
	mut nb := 0
	mut fok := []u8{}
	if fblocks {
		// cx-platform-store#15: footer_crc32 covers the block table and its
		// count; the body's blocks are checked on first touch (fchk).
		if full_footer.len < 12 {
			return error('cxstore: footer too small')
		}
		nb = int(read_u32(full_footer, full_footer.len - 8))
		tab_rel := full_footer.len - 8 - 4 * nb
		if nb < 1 || tab_rel < 4 || nb != (tab_rel + pack_footer_block - 1) / pack_footer_block {
			return error('cxstore: footer block table malformed')
		}
		if crc32_ieee(full_footer[tab_rel..full_footer.len - 4]) != read_u32(full_footer,
			full_footer.len - 4) {
			return error('cxstore: footer crc mismatch')
		}
		// a view, never a copy: a mut slice assignment clones, and the
		// footer is 44 bytes per object (cx-platform-store#15)
		footer = unsafe { full_footer[..tab_rel] }
		fok = []u8{len: nb}
	} else if crc32_ieee(full_footer[..full_footer.len - 4]) != read_u32(full_footer,
		full_footer.len - 4) {
		return error('cxstore: footer crc mismatch')
	}
	mut probe := PackReader{
		data:      data
		fblocks:   fblocks
		fbody:     footer_start
		fbody_len: footer.len
		ftab:      footer_start + footer.len
		fok:       fok
	}
	if !probe.fchk(footer_start, 4) {
		return error('cxstore: footer crc mismatch (block 0)')
	}
	count := read_u32(footer, 0)
	// #624: the index record area must FIT the footer — a corrupt count would
	// otherwise send reads past the buffer (a V bounds panic at best, never a
	// typed refusal). 44 bytes per record: 32 hash + 8 offset + 4 length.
	if i64(4) + i64(count) * 44 > i64(footer.len) {
		return error('cxstore: pack index count ${count} exceeds footer (corrupt/truncated pack)')
	}
	if fblocks && !stamped && !probe.fchk(footer_start, footer.len) {
		// a pack that needs the open walk has its footer checked whole first
		return error('cxstore: footer crc mismatch')
	}
	// I1 (crypto-agility §4, L34): every entry's u16 multicodec slot must
	// name an algorithm this engine implements — sha2-256 only. Fail closed
	// at open on any other code (a pack hashed with an algorithm we cannot
	// verify must error, never appear empty or self-verify vacuously).
	// RULED: CO-1 (#974) — the accept set is exactly {0x0000, 0x0012}: the
	// pre-epoch zero is v0.15's literal write of a then-RESERVED slot and
	// means sha2-256 (see pack_hash_mh_code_legacy_zero). Counted, not just
	// tolerated, so the first durable write can stamp those entries forward.
	mut legacy_slots := 0
	// cx-platform-store#15: a STAMPED pack's entries carry 0x0012 by
	// construction — no walk at open; entry_payload checks the slot it reads.
	walk := if stamped { 0 } else { int(count) }
	for i in 0 .. walk {
		rec_off := footer_start + 4 + i * 44
		eoff := read_u64(data, rec_off + 32)
		if eoff + 8 > u64(footer_start) {
			return error('cxstore: pack index offset out of range (corrupt pack)')
		}
		code := read_u16(data, int(eoff) + 6)
		if code == pack_hash_mh_code_legacy_zero {
			legacy_slots++
		} else if code != pack_hash_mh_code {
			return error('cxstore: unsupported hash multicodec 0x${code:04x} in pack entry (sha2-256 = 0x0012 is the only implemented algorithm)')
		}
	}
	// Parse the membership filter (sits after the index records in the footer).
	// `filter_kind` (the formerly-reserved bloom_seed slot) selects the kind: a
	// kind-0 pack carries a Bloom, kind-1 an xor8 — the bytes blob, the k slot,
	// and the seed/m_log2 slot are reinterpreted accordingly.
	mut bloom := Bloom{}
	mut xor := XorFilter{}
	mut boff := 4 + int(count) * 44
	mut xor_at := 0
	if boff + 4 <= footer.len && probe.fchk(footer_start + boff, 4) {
		filt_len := int(read_u32(footer, boff))
		boff += 4
		if filt_len > 0 && boff + filt_len + 9 <= footer.len
			&& probe.fchk(footer_start + boff + filt_len, 9) {
			// a footer-blocks pack keeps the fingerprints as a view of the
			// mapping (checked per lookup, maybe_has); the others copy them
			blob := if fblocks {
				footer[boff..boff + filt_len]
			} else {
				footer[boff..boff + filt_len].clone()
			}
			xor_at = footer_start + boff
			boff += filt_len
			fk := footer[boff] // bloom_k (unused for xor8)
			boff += 1
			kind := read_u32(footer, boff)
			boff += 4
			param := read_u32(footer, boff) // bloom_m_log2 | xor build seed
			if kind == pack_filter_kind_xor {
				xor = XorFilter{
					seed:         u64(param)
					block_len:    u32(blob.len) / 3
					fingerprints: blob
				}
			} else {
				bloom = Bloom{
					bits:   blob
					m_log2: param
					k:      fk
				}
			}
		}
	}
	if fblocks && bloom.bits.len > 0 && !probe.fchk(xor_at, bloom.bits.len) {
		return error('cxstore: footer crc mismatch (filter)')
	}
	return PackReader{
		data:              data
		count:             count
		index_off:         footer_start + 4
		keyed:             ver == pack_version_keyed
		bloom:             bloom
		xor:               xor
		legacy_hash_slots: legacy_slots
		stamped:           stamped
		fblocks:           fblocks
		fbody:             footer_start
		fbody_len:         footer.len
		ftab:              footer_start + footer.len
		fok:               fok
		xor_at:            xor_at
		xck:               if fblocks && xor.fingerprints.len > 0 { []int{len: 2} } else { []int{} }
	}
}

// get returns the payload for a content hash, or none if absent. The returned
// payload is verified against its hash before being handed back.
pub fn (r &PackReader) get(hash []u8) ?[]u8 {
	if !r.maybe_has(hash) {
		return none // fast negative — definitely not in this pack
	}
	i := r.index_find(hash)
	if i < 0 {
		return none // absent, or a corrupt index block: the caller's integrity error
	}
	if r.fd >= 0 {
		rec := r.fd_rec(r.index_off + i * 44)
		if rec.len < 44 {
			return none
		}
		return r.entry_payload(i64(read_u64(rec, 32)))
	}
	return r.entry_payload(i64(read_u64(r.data, int(r.index_off) + i * 44 + 32)))
}

// get_z is get answering the caller's own bytes with a zero byte after them in their
// allocation, so a caller may take them as a string without copying them again
// (https://github.com/cx-home/cx-platform-store/issues/200: a get-blob read copied each
// fresh object once more, 2 x its bytes)
pub fn (r &PackReader) get_z(hash []u8) ?[]u8 {
	if !r.maybe_has(hash) {
		return none
	}
	i := r.index_find(hash)
	if i < 0 {
		return none
	}
	if r.fd >= 0 {
		rec := r.fd_rec(r.index_off + i * 44)
		if rec.len < 44 {
			return none
		}
		return r.entry_payload_z(i64(read_u64(rec, 32)))
	}
	return r.entry_payload_z(i64(read_u64(r.data, int(r.index_off) + i * 44 + 32)))
}

// get_held is get reading into `held`, a buffer the caller keeps and reuses for each read:
// the answer is a view of `held` (a pread pack) or of the mapped pack, valid until the next
// read into `held`; a compressed entry answers its own decompressed bytes. Not verified
// against its hash: the caller verifies (https://github.com/cx-home/cx-platform-store/issues/200,
// a compaction read each live object into a fresh copy, and the copies piled up between
// collections).
pub fn (r &PackReader) get_held(hash []u8, mut held []u8) ?[]u8 {
	if !r.maybe_has(hash) {
		return none
	}
	i := r.index_find(hash)
	if i < 0 {
		return none
	}
	if r.fd >= 0 {
		rec := r.fd_rec(r.index_off + i * 44)
		if rec.len < 44 {
			return none
		}
		e := r.fd_entry_held(i64(read_u64(rec, 32)), mut held)?
		return e.entry_payload_view(0)
	}
	return r.entry_payload_view(i64(read_u64(r.data, int(r.index_off) + i * 44 + 32)))
}

// index_has answers whether the pack's sorted footer index carries `hash` —
// the membership filter first, then a binary search; no payload is read or
// verified (cx-platform-store#15: the held-open packs ARE the durable index).
pub fn (r &PackReader) index_has(hash []u8) bool {
	if !r.maybe_has(hash) {
		return false
	}
	return r.index_search(hash)
}

// index_search — a search of the sorted footer index for `hash`, with no
// filter probe (the caller asked the filter already).
pub fn (r &PackReader) index_search(hash []u8) bool {
	return r.index_find(hash) >= 0
}

// pack_index_guesses — how many steps of a footer-index search interpolate
// before the rest bisect
const pack_index_guesses = 4

// index_find answers the footer-index record holding `hash`, or -1 when none
// does or a block the search reads fails its CRC. The records are sorted by
// key and a content address is uniform, so the search first guesses where the
// key falls between the bounds it has narrowed to, by the keys' leading eight
// bytes (store.md §10.1: about four records read, not log2 of the count). A
// key set that is not uniform — named or keyed entries — costs at most
// pack_index_guesses more steps than a bisection, which takes over after them.
pub fn (r &PackReader) index_find(hash []u8) int {
	at, _ := r.index_find_n(hash)
	return at
}

// index_find_n is index_find that also answers how many records it read
fn (r &PackReader) index_find_n(hash []u8) (int, int) {
	if hash.len < 8 {
		return r.index_bisect(hash, 0, int(r.count) - 1, 0)
	}
	want := pack_key_u64(hash, 0)
	mut lo := 0
	mut hi := int(r.count) - 1
	mut lk := u64(0) // lo's key lies at or above lk
	mut hk := max_u64 // hi's key lies at or below hk
	mut reads := 0
	for reads < pack_index_guesses && lo <= hi {
		mid := if hk > lk {
			lo + int(f64(want - lk) / f64(hk - lk) * f64(hi - lo))
		} else {
			(lo + hi) / 2
		}
		at := if mid < lo {
			lo
		} else if mid > hi {
			hi
		} else {
			mid
		}
		rec_off := r.index_off + at * 44
		reads++
		if !r.fchk(rec_off, 44) {
			return -1, reads
		}
		rb, ro := r.rec_view(rec_off)
		if rb.len == 0 {
			return -1, reads
		}
		c := compare_bytes(rb[ro..ro + 32], hash)
		if c == 0 {
			return at, reads
		} else if c < 0 {
			lo = at + 1
			lk = pack_key_u64(rb, ro)
		} else {
			hi = at - 1
			hk = pack_key_u64(rb, ro)
		}
	}
	return r.index_bisect(hash, lo, hi, reads)
}

// PackReads — lookups the pack backend made in its held-open packs (tests read
// it through pack_reads: a first touch whose entry was read off the lock makes
// none). This module is built without globals.
@[heap]
struct PackReads {
mut:
	n u64
}

const pack_reads_count = unsafe { &PackReads(counter_struct_noscan(sizeof(PackReads))) }

@[inline]
fn pack_reads_note() {
	unsafe { stdatomic.add_u64(&pack_reads_count.n, 1) }
}

// pack_reads — the pack backend's lookups in its held-open packs so far
pub fn pack_reads() u64 {
	unsafe {
		return stdatomic.load_u64(&pack_reads_count.n)
	}
}

// pack_guess_reach — how far either side of its first guess a footer-index
// search for a uniformly distributed key lands: the keys are SHA-256 names, so
// the record sits within a few hundred records of n x key / 2^64 (the square
// root of the pack's count), and 16 KB is 372 records either side
const pack_guess_reach = 16 * 1024

// index_guess — the stretch of the pack FILE a footer-index search for `hash`
// reads: the footer blocks around the search's first guess, whole (fchk checks
// a block's CRC on its first touch, the whole block), as (offset, length).
// Nothing of the index is read to answer it — the stretch is what
// warm_pack_object reads through a descriptor of its own, off the store's
// lock (cx-private#2037 W2). (0, 0) for an empty pack, a short key, or a pack
// that is not mapped.
pub fn (r &PackReader) index_guess(hash []u8) (i64, int) {
	n := int(r.count)
	if n == 0 || hash.len < 8 || (r.map_len == 0 && r.fd < 0) {
		return 0, 0
	}
	want := pack_key_u64(hash, 0)
	mut at := int(f64(want) / f64(max_u64) * f64(n - 1))
	if at < 0 {
		at = 0
	} else if at > n - 1 {
		at = n - 1
	}
	rec_off := r.index_off + at * 44
	mut lo := rec_off - pack_guess_reach
	mut hi := rec_off + 44 + pack_guess_reach
	if lo < r.index_off {
		lo = r.index_off
	}
	if hi > r.index_off + n * 44 {
		hi = r.index_off + n * 44
	}
	if r.fblocks && lo >= r.fbody && hi <= r.fbody + r.fbody_len {
		lo = r.fbody + (lo - r.fbody) / pack_footer_block * pack_footer_block
		hi = r.fbody +
			((hi - r.fbody + pack_footer_block - 1) / pack_footer_block) * pack_footer_block
		if hi > r.fbody + r.fbody_len {
			hi = r.fbody + r.fbody_len
		}
	}
	if hi <= lo {
		return 0, 0
	}
	return lo, int(hi - lo)
}

// index_bisect — a binary search of footer-index records lo..hi for `hash`
fn (r &PackReader) index_bisect(hash []u8, lo0 int, hi0 int, reads0 int) (int, int) {
	mut lo := lo0
	mut hi := hi0
	mut reads := reads0
	for lo <= hi {
		mid := (lo + hi) / 2
		rec_off := r.index_off + mid * 44
		reads++
		if !r.fchk(rec_off, 44) {
			return -1, reads
		}
		rb, ro := r.rec_view(rec_off)
		if rb.len == 0 {
			return -1, reads
		}
		c := compare_bytes(rb[ro..ro + 32], hash)
		if c == 0 {
			return mid, reads
		} else if c < 0 {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	return -1, reads
}

// rec_view — the footer-index record at `rec_off` as (bytes, offset of the
// record in them): the pack's own bytes for a mapped or read-whole pack, a
// read through the descriptor for a held pack read by pread (empty when its
// block fails its CRC)
@[inline]
fn (r &PackReader) rec_view(rec_off i64) ([]u8, int) {
	if r.fd >= 0 {
		return r.fd_rec(rec_off), 0
	}
	return r.data, int(rec_off)
}

// PackRecCur — a window of whole footer-index records a fold reads ahead from
// a source read by pread (rec_at)
struct PackRecCur {
mut:
	buf   []u8
	first int
	n     int
}

// pack_rec_window — records a PackRecCur reads at a time (~64 KiB)
const pack_rec_window = 1489

// rec_at — footer-index record `i`: a view of the pack's own bytes, or, for
// a pack read by pread, of the cursor's window, read through the descriptor
// when `i` is outside it (empty when it cannot be read). A view stays valid
// until the next rec_at on the same cursor moves the window.
fn (r &PackReader) rec_at(mut c PackRecCur, i int) []u8 {
	if r.fd < 0 {
		off := int(r.index_off) + i * 44 // a whole image is at most max_int bytes
		return r.data[off..off + 44]
	}
	if i < c.first || i >= c.first + c.n {
		k := if int(r.count) - i < pack_rec_window { int(r.count) - i } else { pack_rec_window }
		if k <= 0 {
			return []u8{}
		}
		if c.buf.len < pack_rec_window * 44 {
			c.buf = []u8{len: pack_rec_window * 44}
		}
		mut w := unsafe { c.buf[..k * 44] }
		if !pack_pread_full(r.fd, mut w, i64(r.index_off + i * 44)) {
			c.n = 0
			return []u8{}
		}
		c.first = i
		c.n = k
	}
	o := (i - c.first) * 44
	return unsafe { c.buf[o..o + 44] }
}

// pack_key_u64 — a key's leading eight bytes as a big-endian word: the order
// compare_bytes sorts the index in
@[inline]
fn pack_key_u64(b []u8, off int) u64 {
	return (u64(b[off]) << 56) | (u64(b[off + 1]) << 48) | (u64(b[off + 2]) << 40) | (u64(b[off + 3]) << 32) | (u64(b[
		off + 4]) << 24) | (u64(b[off + 5]) << 16) | (u64(b[off + 6]) << 8) | u64(b[off + 7])
}

// has is a cheap existence check (bloom would accelerate negatives; #84).
pub fn (r &PackReader) has(hash []u8) bool {
	if _ := r.get(hash) {
		return true
	}
	return false
}

// hashes returns every object hash in the pack (the footer index keys), in
// sorted order. Used to build the cross-pack master index (Store).
pub fn (r &PackReader) hashes() [][]u8 {
	mut out := [][]u8{cap: int(r.count)}
	if !r.fchk(r.index_off, int(r.count) * 44) {
		panic('cxstore: pack footer index is corrupt (a block fails its CRC-32) — restore the store')
	}
	if r.fd >= 0 {
		// read through the descriptor ~64 KiB of whole records at a time
		mut done := 0
		for done < int(r.count) {
			k := if int(r.count) - done < 1489 { int(r.count) - done } else { 1489 }
			mut blk := []u8{len: k * 44}
			if !pack_pread_full(r.fd, mut blk, i64(r.index_off + done * 44)) {
				panic('cxstore: pack footer index is unreadable — restore the store')
			}
			for j in 0 .. k {
				out << blk[j * 44..j * 44 + 32].clone()
			}
			done += k
		}
		return out
	}
	for i in 0 .. int(r.count) {
		rec_off := int(r.index_off) + i * 44 // a whole image: at most max_int bytes
		out << r.data[rec_off..rec_off + 32].clone()
	}
	return out
}

fn (r &PackReader) entry_payload(off i64) ?[]u8 {
	if r.fd >= 0 {
		// the entry read through the descriptor is the caller's own copy
		e := r.fd_entry(off)?
		return e.entry_payload_view(0)
	}
	v := r.entry_payload_view(off)?
	// in range: entry_payload_view answered, and a whole image is at most max_int
	if r.data[int(off) + 5] & (2 | pack_entry_packed) != 0 {
		return v // decompressed or unpacked: already the caller's own bytes
	}
	return v.clone()
}

// entry_payload_z is entry_payload with a zero byte after the answer in its allocation
// (get_z): an entry read through the descriptor is a view of its own image, and the byte
// after it there is the CRC, checked already, which becomes the zero; any other answer
// is grown by one byte (the caller's own already) or copied into one byte more.
fn (r &PackReader) entry_payload_z(off i64) ?[]u8 {
	if r.fd >= 0 {
		e := r.fd_entry(off)?
		v := e.entry_payload_view(0)?
		if e.data.len > 44 + v.len && unsafe { v.data == voidptr(&u8(e.data.data) + 44) } {
			unsafe {
				(&u8(e.data.data))[44 + v.len] = 0
			}
			return v
		}
		return grow_z(v)
	}
	v := r.entry_payload_view(off)?
	if r.data[int(off) + 5] & (2 | pack_entry_packed) != 0 {
		return grow_z(v) // decompressed or unpacked: already the caller's own bytes
	}
	return bytes_z(v)
}

// grow_z — the caller's own bytes `b` with a zero byte after them: in place when their
// allocation has room, else grown once
fn grow_z(b []u8) []u8 {
	mut o := unsafe { b }
	o << u8(0)
	return unsafe { o[..b.len] }
}

// bytes_z — `b`'s bytes in an allocation one byte longer, that byte zero
fn bytes_z(b []u8) []u8 {
	mut c := []u8{len: b.len + 1}
	copy(mut c, b)
	return unsafe { c[..b.len] }
}

// entry_packed_checked answers the STORED bytes of an unkeyed, uncompressed
// entry in the packed form — a view of the pack — after verifying it as a read
// does (its CRC when present, its hash over the bytes it unpacks to, through
// `scratch`); none for any other entry, or one that fails its check
// (cx-private#784: a fold copies packed entries without packing them again).
fn (r &PackReader) entry_packed_checked(off64 i64, mut scratch []u8) ?[]u8 {
	if r.fd >= 0 {
		e := r.fd_entry(off64)?
		return e.entry_packed_checked(0, mut scratch)
	}
	// a whole image (map / read_bytes) is at most max_int bytes
	// (https://github.com/cx-home/cx-platform-store/issues/223)
	if off64 < 0 || off64 + 44 > i64(r.data.len) {
		return none
	}
	off := int(off64)
	flags := r.data[off + 5]
	if flags & pack_entry_packed == 0 || flags & (2 | 4) != 0 {
		return none
	}
	if read_u16(r.data, off + 6) != pack_hash_mh_code {
		return none
	}
	plen := int(read_u32(r.data, off + 40))
	start := off + 44
	if plen < 0 || start + plen > r.data.len {
		return none
	}
	stored := r.data[start..start + plen]
	if flags & 1 != 0 {
		if start + plen + 4 > r.data.len || crc32_ieee(stored) != read_u32(r.data, start + plen) {
			return none
		}
	}
	digest_unpack_into(stored, mut scratch) or { return none }
	if !object_name_is(scratch, r.data[off + 8..off + 40]) {
		return none
	}
	return stored
}

// entry_payload_view is entry_payload without the copy: a raw or keyed
// entry's payload is a VIEW of the pack's own bytes (a mapped pack's pages),
// verified exactly as entry_payload verifies it; a compressed one is freshly
// decompressed. The view lives only as long as the reader — a caller that
// keeps it past r.close() must clone it (cx-platform-store#17: the streaming
// fold copies each payload into its staging buffer and keeps nothing).
fn (r &PackReader) entry_payload_view(off64 i64) ?[]u8 {
	if r.fd >= 0 {
		e := r.fd_entry(off64)?
		return e.entry_payload_view(0)
	}
	// #624: the offset comes from an index record — validate it against the
	// buffer before ANY read, so a corrupt index yields a typed miss (the
	// caller's integrity error), never an out-of-bounds access. A whole image
	// is at most max_int bytes (https://github.com/cx-home/cx-platform-store/issues/223).
	if off64 < 0 || off64 + 44 > i64(r.data.len) {
		return none
	}
	off := int(off64)
	flags := r.data[off + 5]
	if r.stamped && read_u16(r.data, off + 6) != pack_hash_mh_code {
		// a stamped pack names every entry sha2-256: any other slot is a
		// claim this engine cannot verify (I1 §4) — fail closed at the read
		return none
	}
	plen := int(read_u32(r.data, off + 40))
	start := off + 44
	if plen < 0 || start + plen > r.data.len {
		return none
	}
	stored := r.data[start..start + plen]
	if flags & 4 != 0 { // bit2 = keyed (v2, #229): key is caller-supplied
		// The stored bytes do NOT hash to the entry key (they are e.g. an AEAD
		// envelope keyed by the plaintext hash), so integrity here is the CRC over
		// the stored bytes; the key↔bytes relation is verified by the owning layer
		// (AEAD tag + post-decrypt hash in EncryptingWrapper).
		if flags & 1 != 0 { // bit0 = crc present
			if start + plen + 4 > r.data.len {
				return none
			}
			if crc32_ieee(stored) != read_u32(r.data, start + plen) {
				return none
			}
		}
		if flags & 2 != 0 { // bit1 = compressed
			z := zlib.decompress(stored) or { return none }
			if flags & pack_entry_packed != 0 {
				return digest_unpack(z) or { return none }
			}
			return z
		}
		if flags & pack_entry_packed != 0 {
			return digest_unpack(stored) or { return none }
		}
		return stored
	}
	if flags & (2 | pack_entry_packed) != 0 { // bit1 = compressed, bit3 = packed
		mut payload := if flags & 2 != 0 {
			zlib.decompress(stored) or { return none }
		} else {
			stored
		}
		if flags & pack_entry_packed != 0 {
			payload = digest_unpack(payload) or { return none }
		}
		if !object_name_is(payload, r.data[off + 8..off + 40]) {
			return none
		}
		return payload // freshly allocated by decompress / unpack
	}
	// raw: self-verify the stored bytes hash to the entry's doc_hash
	if !object_name_is(stored, r.data[off + 8..off + 40]) {
		return none
	}
	return stored
}
