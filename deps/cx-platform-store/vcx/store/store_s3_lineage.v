module store

import cxstore
import strconv

// store_s3_lineage.v — durable feed lineage on an object transport (#885,
// RULED: FL-2, the s3 completion of FL-1/#764; #887, RULED: FL-3, the
// columnar completion; xsp_store_profile.md §5.1).
//
// An S3 transport has no append primitive, so the FL-1 sidecar FILE becomes
// a family of small bucket objects under a `.cxstore-lineage/` key prefix
// (same transport, same at-rest posture as the substrate metadata they sit
// beside):
//
//   <prefix>G-<gen 16-hex>-full       — one generation's base: header +
//       epoch + per-stream floor/head records + the retained acts
//       (byte-identical to the FL-1 sidecar format — ONE parser,
//       store_lineage_install, serves both media)
//   <prefix>G-<gen>-S-<seq 16-hex>    — one act per segment, PUT at write
//       time from the same funnel (store_feed_append), BEFORE the state
//       flush lands — append-ordered
//
// FL-3 (#887): the prefix is a MOUNT, not a constant. There are exactly two
// lineage media in CX and there will not be a third — a sidecar file beside a
// local root (store_lineage.v) and this object family under a key prefix — so
// a substrate joins the durability contract by MOUNTING on one of them, never
// by growing its own. Two mounts ride this file (StoreLineageBucket below).
//
// Design (FL-2, ledger/rulings_2026_08_20_s3_lineage.md): per-segment PUTs,
// never read-modify-write under conditional PUT. The substrate's existing
// durability contract is single-writer-daemon per bucket root (the refs
// manifest is already one unconditional snapshot PUT — see the ledger's
// evidence), so monotonic segment names are unique by construction and
// there is no RMW race to guard; S3 PUT is atomic per key, so a crashed
// append leaves a whole segment or nothing — no torn tails on this medium.
//
// Boot = one LIST + GET full + GETs of that generation's segments in seq
// order, concatenated and verified by the SAME verify-before-trust replay
// as the local sidecar (epoch intact, per-stream density above the floors,
// retained-acts fold agreeing with the manifest-loaded snapshot). Anything
// untrusted is discarded: seed compacted-from-snapshot under a FRESH epoch
// (today's exact behavior — also the first-boot path) and write the initial
// full object under a new generation.
//
// Compaction (the shared records > 2 × live + 64 heuristic) writes the
// state-compacted full object under generation g+1 — the GENERATION GUARD:
// boot trusts the highest generation that has a full object — then deletes
// the old generation's keys best-effort (a crash mid-purge leaves stragglers
// the guard ignores and the next compaction sweeps). Unrecognized keys under
// the lineage namespace are ignored, never trusted and never a reseed-flap:
// content verification is the authority, not key names.

const s3_lineage_prefix = '.cxstore-lineage/'

// StoreLineageBucket — ONE bucket-lineage mount: the object transport plus the
// key prefix this store's lineage objects live under (RULED: FL-3, #887).
//
// FL-2 shipped a single implicit mount — the s3 SUBTREE store, whose lineage
// keys are siblings of `.cxstore-manifest` at the bucket root. The columnar
// substrate's s3 shape is a different mount on the same medium: a columnar
// store IS one Parquet/Arrow object (backend 'columnar', root '', the whole
// store at `columnar_s3_key`), so its lineage keys hang off THAT object —
// `<object-key>.cxstore-lineage/…` — exactly as its alias sidecar is
// `<object-key>.cxstore-aliases`. Two columnar stores in one bucket therefore
// keep separate lineages by construction, and the subtree layout is unchanged
// byte-for-byte.
struct StoreLineageBucket {
mut:
	tr     S3Transport
	prefix string
	sl     S3Sealer // cx-platform-store#123: every body in and out goes through it
}

// ── the sealed-value seam (cx-platform-store#123) ─────────────────────────

// S3Sealer is the ONE seam an s3 store keeps bytes through that are not a
// content-addressed object: every lineage body (`-full`, act, rollup) and the
// KEK check value. On an encrypted store it is the objects' AEAD envelope
// under the store's write key with the KEY NAME as associated data (a sealed
// body copied to another key does not open); on a plaintext store it is the
// identity, so a plaintext store's bytes do not change. An encrypted store
// whose wrapper is missing (never built that way by store_open_impl) seals
// nothing: seal answers an error, so no plaintext is written.
struct S3Sealer {
	w       &cxstore.EncryptingWrapper = unsafe { nil }
	missing bool
}

fn store_s3_sealer(mut ms MemStore) S3Sealer {
	if ms.enc_key_id == '' {
		return S3Sealer{}
	}
	w := store_enc_wrapper_of(mut ms) or { return S3Sealer{
		missing: true
	} }
	return S3Sealer{
		w: w
	}
}

fn (s S3Sealer) sealed() bool {
	return s.w != unsafe { nil } || s.missing
}

fn (s S3Sealer) seal(key string, body []u8) ![]u8 {
	if s.missing {
		return error('encrypted s3 store without its wrapper: ${key} not written')
	}
	if s.w == unsafe { nil } {
		return body
	}
	mut w := unsafe { s.w }
	return w.seal_named(key, body)!
}

fn (s S3Sealer) open(key string, body []u8) ![]u8 {
	if s.missing {
		return error('encrypted s3 store without its wrapper: ${key} not read')
	}
	if s.w == unsafe { nil } {
		return body
	}
	return s.w.open_named(key, body)!
}

// s3_lineage_is_plain: a `-full` body in the plaintext lineage format — on an
// encrypted store, a generation written before #123 (legacy).
fn s3_lineage_is_plain(body []u8) bool {
	h := store_lineage_header
	return body.len >= h.len && body[..h.len].bytestr() == h
}

// open_full answers a generation's `-full` body in plaintext and whether the
// generation is legacy (an encrypted store's lineage written plaintext before
// #123: read once as it is, rewritten sealed by the next open-for-write). An
// error = a sealed body that does not authenticate: torn, never trusted.
fn (bk StoreLineageBucket) open_full(key string, body []u8) !([]u8, bool) {
	if !bk.sl.sealed() {
		return body, false
	}
	if s3_lineage_is_plain(body) {
		return body, true
	}
	plain := bk.sl.open(key, body)!
	return plain, false
}

// open_piece answers an act's or a rollup's body in plaintext: as it is in a
// legacy generation, else through the seam (an error = torn).
fn (bk StoreLineageBucket) open_piece(key string, body []u8, legacy bool) ![]u8 {
	if legacy || !bk.sl.sealed() {
		return body
	}
	return bk.sl.open(key, body)!
}

// store_lineage_is_bucket reports whether this store's lineage medium is the
// object family rather than a local sidecar file: an s3-rooted subtree store
// (FL-2) or a columnar store hosted as a single s3 object (FL-3). A columnar
// store over a LOCAL root keeps the FL-1 sidecar (store_lineage_path_of
// resolves `<root>.cxstore-lineage` for it).
fn store_lineage_is_bucket(ms &MemStore) bool {
	if ms.backend == 's3' {
		return true
	}
	return ms.backend == 'columnar' && ms.columnar_s3 != none
}

// store_lineage_bucket_of resolves the store's mount. none = this store keeps
// no bucket lineage (no concrete s3 backend behind an 's3' handle; a columnar
// store over a local root).
fn store_lineage_bucket_of(mut ms MemStore) ?StoreLineageBucket {
	if ms.backend == 'columnar' {
		tr := ms.columnar_s3 or { return none }
		return StoreLineageBucket{
			tr:     tr
			prefix: ms.columnar_s3_key + s3_lineage_prefix
		}
	}
	mut be := store_s3_concrete(mut ms) or { return none }
	return StoreLineageBucket{
		tr:     be.transport
		prefix: s3_lineage_prefix
		sl:     store_s3_sealer(mut ms)
	}
}

fn s3_lineage_hex16(n i64) string {
	s := n.hex()
	if s.len >= 16 {
		return s
	}
	return '0'.repeat(16 - s.len) + s
}

// s3_lineage_put_hex16 writes s3_lineage_hex16(n) at the end of `b`: 16
// lowercase hex digits, zero-padded (cx-platform-store#168: a fold names
// every act key of the old generation to delete it — 40,000 names at 10,000
// commits — and each name cost five strings)
@[inline]
fn s3_lineage_put_hex16(mut b []u8, n i64) {
	if n < 0 {
		lin_put_str(mut b, s3_lineage_hex16(n))
		return
	}
	u := u64(n)
	for sh := 60; sh >= 0; sh -= 4 {
		b << lin_hex_digits[int((u >> u64(sh)) & 15)]
	}
}

// s3_lineage_key builds `<prefix>G-<gen>-<tag>-<a>[-<b>]` in one allocation
fn s3_lineage_key(prefix string, gen i64, tag string, a i64, b i64, two bool) string {
	mut k := []u8{cap: prefix.len + 2 * 16 + 16 + 8 + tag.len + 1}
	lin_put_str(mut k, prefix)
	k << `G`
	k << `-`
	s3_lineage_put_hex16(mut k, gen)
	k << `-`
	lin_put_str(mut k, tag)
	if tag.len > 0 && tag != 'full' {
		k << `-`
		s3_lineage_put_hex16(mut k, a)
		if two {
			k << `-`
			s3_lineage_put_hex16(mut k, b)
		}
	}
	k << 0
	return unsafe { tos(k.data, k.len - 1) }
}

fn s3_lineage_full_key(prefix string, gen i64) string {
	return s3_lineage_key(prefix, gen, 'full', 0, 0, false)
}

fn s3_lineage_seg_key(prefix string, gen i64, seq i64) string {
	return s3_lineage_key(prefix, gen, 'S', seq, 0, false)
}

// s3_lineage_roll_key names a ROLLUP (cx-platform-store#115 S2): the act
// records first..last (last = k·256) of one generation, concatenated. The
// LIST scan of a binary before it ignores the key (an unrecognized tail).
fn s3_lineage_roll_key(prefix string, gen i64, first i64, last i64) string {
	return s3_lineage_key(prefix, gen, 'R', first, last, true)
}

// the lineage's probe layout (s3_probe_read): rollups are its segments, acts
// its parts
struct S3LineageLayout {
	prefix string
	gen    i64
}

fn (l S3LineageLayout) refill() bool {
	return true
}

fn (l S3LineageLayout) seg_key(first i64, last i64) string {
	return s3_lineage_roll_key(l.prefix, l.gen, first, last)
}

fn (l S3LineageLayout) part_key(seq i64) string {
	return s3_lineage_seg_key(l.prefix, l.gen, seq)
}

// the lineage probe's visit: the generation's byte stream after its full
// object, and the act records past the last rollup. Each body opens through
// the mount's seam under its own key name (#123): the probe visits rollups
// first..first+255 in order, then acts by seq, so the visit tracks the next
// seq to name the rollup it is handed. A body that does not open is torn.
@[heap]
struct S3LineageVisit {
	bk     StoreLineageBucket
	gen    i64
	legacy bool
mut:
	next i64 = 1
	torn bool
	data []u8
	tail []string
}

fn (mut v S3LineageVisit) visit_seg(body []u8) ! {
	key := s3_lineage_roll_key(v.bk.prefix, v.gen, v.next, v.next + s3_refs_span - 1)
	v.next += s3_refs_span
	rec := v.bk.open_piece(key, body, v.legacy) or {
		v.torn = true
		return error('lineage rollup ${key} does not authenticate: ${err.msg()}')
	}
	v.data << rec
}

fn (mut v S3LineageVisit) visit_part(seq i64, body []u8) ! {
	key := s3_lineage_seg_key(v.bk.prefix, v.gen, seq)
	v.next = seq + 1
	rec := v.bk.open_piece(key, body, v.legacy) or {
		v.torn = true
		return error('lineage act ${key} does not authenticate: ${err.msg()}')
	}
	v.data << rec
	v.tail << rec.bytestr()
}

// S3LineageProbe — one generation read by probe: its bytes (full object,
// rollups, acts past the last rollup), the last act seq, the tail records.
struct S3LineageProbe {
	found  bool // false = the full object answered 404
	torn   bool // a body that does not authenticate under the accepted KEK (#123): not trusted
	legacy bool // an encrypted store's generation written plaintext before #123
	data   []u8
	last   i64
	tail   []string
}

// store_s3_lineage_probe reads generation gen with no LIST (#115 S2):
// GET its full object, then rollups in order — a 404 rollup reads its
// range's acts and, the range complete, goes on to the next rollup — then
// acts past the last rollup until the first 404 (s3_probe_read, the refs
// replay's reader).
// found false = the full object answered 404 (absent: not trusted). An
// error = a read that did not answer (#114's rule: only an answered 404 is
// absence).
fn store_s3_lineage_probe(rd S3RefsReader, bk StoreLineageBucket, gen i64, where string) !S3LineageProbe {
	fkey := s3_lineage_full_key(bk.prefix, gen)
	full, found := s3_refs_get(rd, fkey, where)!
	if !found {
		return S3LineageProbe{}
	}
	plain, legacy := bk.open_full(fkey, full) or {
		return S3LineageProbe{
			found: true
			torn:  true
		}
	}
	mut v := &S3LineageVisit{
		bk:     bk
		gen:    gen
		legacy: legacy
		data:   plain.clone()
	}
	last := s3_probe_read(rd, S3LineageLayout{ prefix: bk.prefix, gen: gen }, mut v, where) or {
		if v.torn {
			return S3LineageProbe{
				found: true
				torn:  true
			}
		}
		return err
	}
	return S3LineageProbe{
		found:  true
		legacy: legacy
		data:   v.data
		last:   last
		tail:   v.tail
	}
}

// store_s3_lineage_purge_gen deletes one generation by its keys' names — its
// full object, acts 1..last and the rollups they fill — best effort, no LIST
// (#115 S2: a compaction runs inside a commit).
fn store_s3_lineage_purge_gen(tr S3Transport, prefix string, gen i64, last i64) {
	mut t := tr
	t.remove(s3_lineage_full_key(prefix, gen))
	for first := i64(1); first + s3_refs_span - 1 <= last; first += s3_refs_span {
		t.remove(s3_lineage_roll_key(prefix, gen, first, first + s3_refs_span - 1))
	}
	for s := i64(1); s <= last; s++ {
		t.remove(s3_lineage_seg_key(prefix, gen, s))
	}
}

// S3LineageScan — one LIST pass over the bucket's lineage namespace.
struct S3LineageScan {
mut:
	full    map[i64]bool  // generations that have a full (base) object
	segs    map[i64][]i64 // generation → its segment seqs (unsorted)
	max_gen i64           // highest generation seen in ANY well-formed key
	// cx-platform-store#119: the LIST did not answer (a page with no answer, a
	// reset, 401 / 403 / 429 / 5xx): the keys above are not the bucket's.
	failed      bool
	fail_status int // the failing page's status; -1 = no answer / transport
}

// S3LinRead — a lineage read's three answers (cx-platform-store#119, the A5
// rule): present (every piece arrived, 200), absent (the far side answered
// 404 for a piece: not trusted, the reseed road), failed (anything else).
enum S3LinRead {
	present
	absent
	failed
}

// s3_lineage_fail_msg names a failed lineage read in the load-path words
// store_load_open_err maps: 'auth rejected' -> CXER1131, 'transport failure'
// -> CXER1101 (the store_s3_take_fail_error wording).
fn s3_lineage_fail_msg(st int, op string, url string) string {
	if st == 401 || st == 403 {
		return 's3 auth rejected (status ${st}) on ${op} for ${url}'
	}
	return 's3 transport failure (status ${st}) on ${op} for ${url}'
}

fn store_s3_lineage_scan(bk StoreLineageBucket) S3LineageScan {
	mut sc := S3LineageScan{
		full: map[i64]bool{}
		segs: map[i64][]i64{}
	}
	ks, lstatus, lok := bk.tr.list()
	if !lok || lstatus != 200 {
		sc.failed = true
		sc.fail_status = if lok { lstatus } else { -1 }
		return sc
	}
	for k in ks {
		idx := k.index(bk.prefix) or { continue }
		rest := k[idx + bk.prefix.len..]
		// G-<16 hex>-full | G-<16 hex>-S-<16 hex>; anything else is ignored
		// (an alien key carries no content this loader consumes).
		if !rest.starts_with('G-') || rest.len < 2 + 16 + 1 {
			continue
		}
		gen := strconv.parse_int(rest[2..18], 16, 64) or { continue }
		if gen < 1 {
			continue
		}
		tail := rest[18..]
		if tail == '-full' {
			sc.full[gen] = true
		} else if tail.starts_with('-S-') && tail.len == 3 + 16 {
			seq := strconv.parse_int(tail[3..], 16, 64) or { continue }
			if seq < 1 {
				continue
			}
			mut lst := sc.segs[gen] or { []i64{} }
			lst << seq
			sc.segs[gen] = lst
		} else {
			continue
		}
		if gen > sc.max_gen {
			sc.max_gen = gen
		}
	}
	return sc
}

// store_s3_lineage_read fetches one generation's complete lineage byte
// stream: the full object, then its segments in ascending seq order. Three
// answers (cx-platform-store#119): .present with the bytes; .absent when the
// bucket answered 404 for a piece (the generation is not trusted — the
// reseed road); .failed with the status (-1 = no answer / transport) for
// anything else — never read as absence. On .present it also answers each
// act's record by seq (the rollups an upgraded store writes, #115 S2).
//
// cx-platform-store#123: every body opens through the mount's seam; one that
// does not authenticate is torn — .absent, the not-trusted road (a wrong or
// absent KEK has already failed the open at the check value). legacy = an
// encrypted store's generation written plaintext before #123.
fn store_s3_lineage_read(bk StoreLineageBucket, sc S3LineageScan, gen i64) (S3LinRead, []u8, int, map[i64]string, bool) {
	fkey := s3_lineage_full_key(bk.prefix, gen)
	st, body, ok := bk.tr.fetch('GET', fkey)
	if !ok {
		return S3LinRead.failed, []u8{}, -1, map[i64]string{}, false
	}
	if st == 404 {
		return S3LinRead.absent, []u8{}, st, map[i64]string{}, false
	}
	if st != 200 {
		return S3LinRead.failed, []u8{}, st, map[i64]string{}, false
	}
	plain, legacy := bk.open_full(fkey, body) or {
		return S3LinRead.absent, []u8{}, st, map[i64]string{}, false
	}
	mut data := plain.clone()
	mut acts := map[i64]string{}
	mut seqs := (sc.segs[gen] or { []i64{} }).clone()
	seqs.sort()
	for s in seqs {
		skey := s3_lineage_seg_key(bk.prefix, gen, s)
		st2, b2, ok2 := bk.tr.fetch('GET', skey)
		if !ok2 {
			return S3LinRead.failed, []u8{}, -1, map[i64]string{}, false
		}
		if st2 == 404 {
			return S3LinRead.absent, []u8{}, st2, map[i64]string{}, false
		}
		if st2 != 200 {
			return S3LinRead.failed, []u8{}, st2, map[i64]string{}, false
		}
		rec := bk.open_piece(skey, b2, legacy) or {
			return S3LinRead.absent, []u8{}, st2, map[i64]string{}, false
		}
		data << rec
		acts[s] = rec.bytestr()
	}
	return S3LinRead.present, data, 200, acts, legacy
}

// store_s3_lineage_full_bytes renders the store's whole current lineage in
// the sidecar byte format (header, epoch, sorted floors, retained acts) —
// the exact stream store_lineage_write_full writes locally.
//
// cx-platform-store#168: one buffer, its capacity reserved from the records'
// sizes, every record written into it in place. The `outp += record` chain
// it replaces copied the whole text so far per record — quadratic: at
// 10,000 commits (40,000 acts, a 5.6 MB body) the open-for-write that folds
// spent 46 s (arm64) / 123 s (x86-64) here against a 0.3-0.5 s read-only
// open. The bytes are the same.
fn store_s3_lineage_full_bytes(ms &MemStore) []u8 {
	mut fkeys := ms.adv_floor.keys()
	fkeys.sort()
	mut need := store_lineage_header.len + 1 + ms.feed_boot.len + 5
	for k in fkeys {
		need += 2 * k.len + 64
	}
	for a in ms.advances {
		need += 64 + a.plane.len + a.kind.len + 2 * a.root.len + a.name.len + a.hash.len
	}
	mut b := []u8{cap: need}
	lin_put_str(mut b, store_lineage_header)
	b << `\n`
	lin_put_str(mut b, store_lineage_epoch_record(ms.feed_boot))
	for k in fkeys {
		fl := ms.adv_floor[k] or { continue }
		hd := ms.adv_pos[k] or { i64(0) }
		store_lineage_floor_record_into(mut b, k, fl, hd)
	}
	for a in ms.advances {
		store_lineage_act_record_into(mut b, a)
	}
	return b
}

fn store_s3_lineage_put_full(mut bk StoreLineageBucket, ms &MemStore, gen i64) bool {
	key := s3_lineage_full_key(bk.prefix, gen)
	body := bk.sl.seal(key, store_s3_lineage_full_bytes(ms)) or { return false }
	st, ok := bk.tr.store(key, body)
	return ok && (st == 200 || st == 201)
}

// store_s3_lineage_purge_below deletes every well-formed lineage key of a
// generation below `gen` — best-effort (statuses ignored): the generation
// guard makes stragglers harmless and the next compaction sweeps them.
fn store_s3_lineage_purge_below(mut bk StoreLineageBucket, gen i64) {
	sc := store_s3_lineage_scan(bk)
	if sc.failed {
		// cx-platform-store#119: a LIST that did not answer names no keys to
		// delete — the next compaction sweeps the stragglers.
		return
	}
	for g, _ in sc.full {
		if g < gen {
			bk.tr.remove(s3_lineage_full_key(bk.prefix, g))
		}
	}
	for g, seqs in sc.segs {
		if g < gen {
			for s in seqs {
				bk.tr.remove(s3_lineage_seg_key(bk.prefix, g, s))
			}
		}
	}
}

// ── boot: load-else-seed (the object medium of store_feed_open) ───────────

// store_s3_lineage_open establishes a bucket-mounted store's lineage at
// registration: reload the highest generation when it verifies (positions
// survive the restart), else seed from the just-loaded snapshot exactly as
// before FL-2/FL-3 (first boot / pre-lineage bucket / discarded lineage) and
// write the initial full object under a fresh generation. Runs ONCE per
// MemStore (store_register), after the substrate's own load has replayed the
// state (store_s3_load for the subtree mount, store_columnar_load for the
// columnar mount) — so the fold-match verifies against the loaded snapshot,
// FL-1 §6 unchanged.
//
// cx-platform-store#119: a lineage LIST or GET that FAILED (no answer, a
// reset, 401 / 403 / 429 / 5xx — not an answered 404) is not an absent
// lineage. On a writable open it is an error, returned before the seed, the
// PUT of a new generation and the purge: nothing is written, nothing is
// deleted (the caller fails the open: CXER1131 / CXER1101). A read-only open
// writes nothing either way and keeps today's volatile seed.
fn store_s3_lineage_open(mut ms MemStore) ! {
	mut bk := store_lineage_bucket_of(mut ms) or {
		// no resolvable mount (never expected on a bucket-lineage substrate):
		// keep the volatile process-lifetime story — honest refusals, nothing
		// durable.
		store_feed_seed(mut ms)
		return
	}
	// cx-platform-store#115 S2: the refs base of an s3 subtree store names
	// the lineage generation — open it by probe, no LIST.
	if ms.backend == 's3' && ms.s3_refs.lin_gen > 0 {
		if be := store_s3_concrete(mut ms) {
			gen := ms.s3_refs.lin_gen
			pr := store_s3_lineage_probe(be, bk, gen, 's3 ${ms.url}') or {
				// a probe read that did not answer is never absence (#114,
				// #119): a read-only open keeps the volatile story; a writable
				// one fails, nothing written (its 'auth rejected' / 'transport
				// failure' wording is store_load_open_err's CXER1131 / CXER1101)
				if ms.read_only {
					store_feed_seed(mut ms)
					return
				}
				return error('${err.msg()} (lineage probe)')
			}
			if pr.found && !pr.torn {
				if store_lineage_install(mut ms, pr.data) {
					ms.lineage_gen = gen
					ms.lineage_seq = pr.last + 1
					ms.lineage_tail = s3_lineage_window(pr.tail, pr.last)
					ms.lineage_active = !ms.read_only
					// one road, two reasons (the full object under the next
					// generation, the old one purged by name): a plaintext
					// generation of an encrypted store is rewritten sealed
					// (#123; its failure stops the appends), else the fold
					// once enough rollups stand (#115 S2b; its failure leaves
					// the old generation live)
					if !ms.read_only {
						if pr.legacy {
							store_s3_lineage_upgrade(mut ms)
						} else if store_s3_lineage_fold_due(ms, pr.last) {
							store_s3_lineage_fold(mut ms)
						}
					}
					return
				}
			}
			// absent or not verifying: today's reseed, over one LIST (the new
			// generation's number and the purge)
			sc := store_s3_lineage_scan(bk)
			if sc.failed {
				if ms.read_only {
					store_feed_seed(mut ms)
					return
				}
				return error(s3_lineage_fail_msg(sc.fail_status, 'lineage LIST', ms.url))
			}
			store_s3_lineage_reseed(mut ms, mut bk, sc)
			return
		}
	}
	// a store whose base names no generation (written before #115 S2, or no
	// base yet) and the columnar mount (no refs base): one LIST, as before
	sc := store_s3_lineage_scan(bk)
	if sc.failed {
		if ms.read_only {
			store_feed_seed(mut ms)
			return
		}
		return error(s3_lineage_fail_msg(sc.fail_status, 'lineage LIST', ms.url))
	}
	mut gen := i64(0)
	for g, _ in sc.full {
		if g > gen {
			gen = g
		}
	}
	if gen > 0 {
		rd, data, rst, acts, legacy := store_s3_lineage_read(bk, sc, gen)
		if rd == .failed {
			if ms.read_only {
				store_feed_seed(mut ms)
				return
			}
			return error(s3_lineage_fail_msg(rst, 'lineage GET', ms.url))
		}
		if rd == .present {
			if store_lineage_install(mut ms, data) {
				mut mx := i64(0)
				for s in sc.segs[gen] or { []i64{} } {
					if s > mx {
						mx = s
					}
				}
				ms.lineage_gen = gen
				ms.lineage_seq = mx + 1
				ms.lineage_active = !ms.read_only
				if legacy && !ms.read_only {
					// #123: the plaintext generation is rewritten sealed
					// (no rollups for it: it is purged)
					store_s3_lineage_upgrade(mut ms)
					store_s3_lineage_name_in_base(mut ms)
					return
				}
				if ms.backend == 's3' && !ms.read_only {
					// upgrade, once: the rollups its acts fill, then a base
					// naming the generation — the next open probes
					store_s3_lineage_backfill(mut ms, mut bk, acts, mx)
					store_s3_lineage_name_in_base(mut ms)
				}
				return
			}
		}
	}
	store_s3_lineage_reseed(mut ms, mut bk, sc)
}

// store_s3_lineage_reseed is the no-trusted-lineage path: seed compacted-
// from-snapshot under a FRESH epoch (today's exact behavior) and persist it
// under a new generation — its full object first, then (an s3 subtree store)
// a base naming it, then the purge of the older ones. A crash after the full
// object reopens on what the base still names (or, with no named generation,
// on the highest full object): never on a half-written one.
fn store_s3_lineage_reseed(mut ms MemStore, mut bk StoreLineageBucket, sc S3LineageScan) {
	store_feed_seed(mut ms)
	if ms.read_only {
		return
	}
	mut new_gen := sc.max_gen + 1
	if new_gen <= ms.s3_refs.lin_gen {
		new_gen = ms.s3_refs.lin_gen + 1
	}
	if store_s3_lineage_put_full(mut bk, ms, new_gen) {
		ms.lineage_gen = new_gen
		ms.lineage_seq = 1
		ms.lineage_tail = []
		ms.lineage_records = ms.advances.len
		ms.lineage_active = true
		store_s3_lineage_name_in_base(mut ms)
		store_s3_lineage_purge_below(mut bk, new_gen)
	}
	// on a failed PUT: durable lineage unavailable this boot (transport /
	// auth fault) — the volatile epoch already refuses prior cursors
	// honestly, exactly the FL-1 disk-fault tolerance.
}

// store_s3_lineage_fold_due (cx-platform-store#115 S2b): the generation just
// read by probe holds as many rollups as the refs log holds segments before
// an open folds it (s3_refs_fold_segs; ms.s3_refs.fold_at lowers both in
// tests). A journal's lineage never compacts — its live entities grow with
// its entries — so without the fold its rollups grow one GET at open for
// every 64 commits, without limit.
fn store_s3_lineage_fold_due(ms &MemStore, last i64) bool {
	fold_at := if ms.s3_refs.fold_at > 0 { ms.s3_refs.fold_at } else { s3_refs_fold_segs }
	return last / s3_refs_span >= fold_at
}

// store_s3_lineage_fold writes the lineage just installed, whole, as the
// next generation's full object: the compaction's road with nothing
// compacted (store_s3_lineage_write_compacted — the full object, then the
// base naming it, then the old generation's keys by name; no LIST). Only an
// open-for-write folds, never a commit and never a read-only open. A fold
// that does not land (the full object's PUT fails) leaves the store on the
// generation it read, appends going on; a base PUT that fails leaves the old
// generation whole on the bucket, and the next open reads it.
fn store_s3_lineage_fold(mut ms MemStore) {
	store_s3_lineage_write_compacted(mut ms)
}

// s3_lineage_window keeps the records of the acts past the last full rollup
// range (the ones the next rollup concatenates).
fn s3_lineage_window(tail []string, last i64) []string {
	n := int(last % s3_refs_span)
	if tail.len <= n {
		return tail.clone()
	}
	return tail[tail.len - n..].clone()
}

// store_s3_lineage_backfill writes the rollups an upgraded generation's acts
// fill (its acts were written before #115 S2, with none) and keeps the
// window past the last one. Seqs that are not 1..last without a hole write
// none: the probe then reads the acts, as it would past a missing rollup.
fn store_s3_lineage_backfill(mut ms MemStore, mut bk StoreLineageBucket, acts map[i64]string, last i64) {
	for s := i64(1); s <= last; s++ {
		if s !in acts {
			return
		}
	}
	mut first := i64(1)
	for ; first + s3_refs_span - 1 <= last; first += s3_refs_span {
		key := s3_lineage_roll_key(bk.prefix, ms.lineage_gen, first, first + s3_refs_span - 1)
		mut body := []u8{}
		for s := first; s < first + s3_refs_span; s++ {
			body << (acts[s] or { '' }).bytes()
		}
		if sealed := bk.sl.seal(key, body) {
			bk.tr.store(key, sealed)
		}
	}
	mut tail := []string{}
	for s := first; s <= last; s++ {
		tail << acts[s] or { '' }
	}
	ms.lineage_tail = tail
}

// store_s3_lineage_name_in_base folds the refs base of a writable s3 subtree
// store so that it names the current lineage generation (an open: the base
// on the bucket names another one, or none). A failed fold leaves the base
// naming what it named: the next open reads that, as it names.
fn store_s3_lineage_name_in_base(mut ms MemStore) {
	if ms.backend != 's3' || ms.read_only || !ms.s3_refs.headed
		|| ms.s3_refs.lin_gen == ms.lineage_gen {
		return
	}
	mut be := store_s3_concrete(mut ms) or { return }
	store_s3_refs_put_base(mut ms, mut be) or {}
}

// store_s3_lineage_upgrade (cx-platform-store#123): an encrypted store whose
// lineage generation was written plaintext (every one before #123) has just
// installed it; an open-for-write writes that lineage sealed as the next
// generation's full object — epoch, floors and positions as read — and
// purges the plaintext generation by name: the compaction's road
// (store_s3_lineage_write_compacted), with nothing compacted. A failed PUT
// leaves this boot's lineage volatile (no act is appended to a plaintext
// generation); the next open reads the plaintext generation again.
fn store_s3_lineage_upgrade(mut ms MemStore) {
	if !store_s3_lineage_write_compacted(mut ms) {
		ms.lineage_gen = 0
	}
}

// ── write paths ────────────────────────────────────────────────────────────

// store_s3_lineage_append persists one live act as one segment object
// (called from store_lineage_append under the op lock, BEFORE the state
// flush lands — append-ordered). A failed PUT is tolerated in-process (the
// in-memory lineage keeps serving this boot); the resulting position gap is
// caught by the next boot's density check, which discards the bucket lineage
// and reseeds under a fresh epoch — degraded retention, never silent
// divergence (FL-1 §6 verbatim).
fn store_s3_lineage_append(mut ms MemStore, a StoreAdvance) {
	if ms.lineage_gen < 1 {
		return
	}
	mut bk := store_lineage_bucket_of(mut ms) or { return }
	rec := store_lineage_act_record(a)
	key := s3_lineage_seg_key(bk.prefix, ms.lineage_gen, ms.lineage_seq)
	body := bk.sl.seal(key, rec.bytes()) or { return }
	st, ok := bk.tr.store(key, body)
	if !ok || (st != 200 && st != 201) {
		return
	}
	if ms.backend == 's3' {
		store_s3_lineage_roll(mut ms, mut bk, rec)
	}
	ms.lineage_seq++
	ms.lineage_records++
}

// store_s3_lineage_roll (cx-platform-store#115 S2): the 256th act of a
// generation also PUTs the rollup of acts k·256-255..k·256, after its own
// segment. A commit never DELETEs: the acts stay until the generation is
// purged. A failed rollup PUT is tolerated — the probe reads the acts past
// the last rollup it finds, so a missing one costs GETs, never content.
fn store_s3_lineage_roll(mut ms MemStore, mut bk StoreLineageBucket, rec string) {
	seq := ms.lineage_seq
	if seq % s3_refs_span != 0 {
		ms.lineage_tail << rec
		return
	}
	if ms.lineage_tail.len == s3_refs_span - 1 {
		mut body := []u8{cap: (rec.len + 1) * s3_refs_span}
		for t in ms.lineage_tail {
			body << t.bytes()
		}
		body << rec.bytes()
		key := s3_lineage_roll_key(bk.prefix, ms.lineage_gen, seq - s3_refs_span + 1, seq)
		if sealed := bk.sl.seal(key, body) {
			bk.tr.store(key, sealed)
		}
	}
	ms.lineage_tail = []
}

// store_s3_lineage_write_compacted persists the compacted story (the caller
// — store_lineage_compact — has already swapped ms.advances/adv_floor to the
// retained view) as the NEXT generation's full object: the generation guard.
// Only after the new base is durable does the old generation get purged,
// best-effort. false = nothing moved (the caller reverts the floors).
fn store_s3_lineage_write_compacted(mut ms MemStore) bool {
	if ms.lineage_gen < 1 {
		return false
	}
	mut bk := store_lineage_bucket_of(mut ms) or { return false }
	mut new_gen := ms.lineage_gen + 1
	named := ms.backend == 's3' // the refs base names the generation (#115 S2)
	if named {
		// a generation a crashed boot moved to before any base named it may
		// hold acts: never write ours under it (its acts would probe past
		// ours) — skip each one whose first act answers
		be := store_s3_concrete(mut ms) or { return false }
		for {
			_, found := s3_refs_get(be, s3_lineage_seg_key(bk.prefix, new_gen, 1), 's3 ${ms.url}') or {
				return false
			}
			if !found {
				break
			}
			new_gen++
		}
	}
	if !store_s3_lineage_put_full(mut bk, ms, new_gen) {
		return false
	}
	old := ms.lineage_gen
	old_last := ms.lineage_seq - 1
	ms.lineage_gen = new_gen
	ms.lineage_seq = 1
	ms.lineage_tail = []
	ms.lineage_records = ms.advances.len
	if !named {
		store_s3_lineage_purge_below(mut bk, new_gen)
	} else if ms.s3_refs.headed && old == ms.s3_refs.lin_gen {
		// the base names the old generation: a base naming the new one goes
		// first, and only then the old one, by name (store_s3_refs_put_base)
		// — a crash before it reopens on the old one, intact. Inside a
		// mutation (refs not yet flushed) that base is the commit's own
		// (store_s3_flush PUTs it in place of the part); with nothing
		// pending it goes now.
		ms.s3_refs.lin_old_gen = old
		ms.s3_refs.lin_old_last = old_last
		if store_graph_delta(ms).lines.len == 0 {
			if mut be := store_s3_concrete(mut ms) {
				store_s3_refs_put_base(mut ms, mut be) or {}
			}
		}
	} else {
		// no base names it: it goes now, by name, no LIST
		store_s3_lineage_purge_gen(bk.tr, bk.prefix, old, old_last)
	}
	return true
}
