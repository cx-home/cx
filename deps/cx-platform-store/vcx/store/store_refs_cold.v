module store

import os
import cxstore
import hash
import sync.stdatomic

// store_refs_cold.v — the COLD tier of a cxpack store's refs layer
// (cx-platform-store#15).
//
// A refs checkpoint written as CXREFS03 is read in place instead of loaded:
// the open maps the image and answers doc-root and alias lookups by binary
// search over its sorted indexes, so neither the open's time nor the
// resident set grows with the checkpointed history. The in-memory maps hold
// only what changed since the checkpoint (the hot tier) plus the cold
// entries removed since (tombstone sets); store_refs.v composes the two.
//
// Layout of CXREFS04 (little-endian; CXREFS03, written before levels, is
// the same with the last eight header words, the override flags and the
// tombstone sections absent — every record new, nothing removed):
//   "CXREFS04"
//   u64 ndocs, u64 nalias, u64 nerased
//   u64 off_doc_index    u64[ndocs]  record offsets, sorted by key
//   u64 off_doc_order    u64[ndo]    the NEW doc records, insertion order
//   u64 off_alias_index  u64[nalias] record offsets, sorted by name
//   u64 off_alias_order  u64[nao]    the NEW alias records, insertion order
//   u64 off_erased       nerased × (u16 hlen, hash, u32 tlen, tombstone)
//   u64 ndo, u64 nao, u64 ndead_docs, u64 ndead_alias
//   u64 off_dead_doc_index   u64[ndead_docs]  dead-doc records, sorted
//   u64 off_dead_alias_index u64[ndead_alias] dead-alias records, sorted
//   u64 live_docs, u64 live_alias   the live counts of the whole stack
//   records: doc   u8 kind ('D'|'B' new, 'd'|'b' an override of a doc a
//                  lower level holds — it keeps that position), u16 klen,
//                  key, 32-byte root
//            alias u32 nlen (bit 31 set: an override), name, u16 vlen, value
//            dead doc u16 klen, key; dead alias u32 nlen, name — removed
//                  from the levels below this one
//   the block table and trailer (store_cold_image.v): integrity is checked
//   block by block on first touch, never by reading the whole image
//
// LEVELS (cx-platform-store#15). A checkpoint that rewrote every live ref
// would make the delta an open replays a fraction of the history (it ran
// only past a quarter of the live refs, to keep the bytes it writes
// linear). Instead the refs are a STACK of images: the base (every ref as
// of its writing) and above it levels, each holding what changed since the
// one below — its new and overriding records and the refs it removed. A
// flush past the floor writes the hot tier as a new level, so the manifest
// delta an open replays is bounded by the floor whatever the store's age;
// two adjacent levels merge when the lower is no more than twice the upper
// (so a stack holds O(log) levels and a record is rewritten O(log) times),
// and the whole stack folds into a new base once the levels pass a quarter
// of the live refs. A lookup reads the levels top-down: the first record
// answers, a tombstone first means absent.

const cold_refs_magic = 'CXREFS03'
const cold_refs_magic4 = 'CXREFS04'

// CXREFS05 (cx-private#784; store.md §10.1, "Digests are stored as 32 bytes")
// is CXREFS04 with one change: a u16-length field — a doc key, a dead-doc key,
// an erased hash, an alias value — that holds a sha2-256 address is stored as
// its 32 bytes, the length reading 0xFFFF (cold_put_k16). The sorted indexes
// keep the TEXT order of the keys: a probe compares a stored digest as the
// address it names (ColdImage.address_cmp). Alias names stay text (prefix scans
// read them). CXREFS03 and CXREFS04 images still open.
const cold_refs_magic5 = 'CXREFS05'

// CXREFS06 (cx-private#2037 LEVERS P9X, switch CX_2037_KIDX;
// store_kidx_2037.v) is CXREFS05 with KEYED sorted indexes: each doc and
// alias index entry is the key's 8 bytes past the index's common prefix
// (u64, big-endian order) and then the record offset, so a search compares
// in the index and reads a record only when those 8 bytes are equal. The
// filter block grows by two u64 — the offsets of the doc and alias index
// prefixes (u16 length + bytes, written after the filters). The order tables
// and the dead indexes are as in CXREFS05. CXREFS05 images still open and are
// searched as before; a merge writes CXREFS06 while the switch is on.
const cold_refs_magic6 = 'CXREFS06'
const cold_k16_digest = 0xffff

// cold_put_k16 writes a u16-length field: a sha2-256 address as 0xFFFF and its
// 32 bytes, anything else as its length and text.
// The digest is read straight into the image (cx-platform-store#26), so a
// field allocates nothing; a text that is not an address is cut back off.
fn cold_put_k16(mut b []u8, s string) {
	if s.len == 73 {
		o := b.len
		refs_put_u16(mut b, cold_k16_digest)
		at := cxstore.bytes_reserve(mut b, 32)
		if cxstore.address_digest_at(s, mut b, at) {
			return
		}
		b.trim(o)
	}
	refs_put_u16(mut b, s.len)
	cxstore.bytes_put_ptr(mut b, s.str, s.len)
}

// cold_k16_hash is the filter hash of the u16-length field written at b[at..]
// for `key` (cold_key_hash of the key and the digest stored there, if any)
fn cold_k16_hash(b []u8, at int, key string) u64 {
	if b[at] == 0xff && b[at + 1] == 0xff {
		return hash.wyhash_c(unsafe { &u8(b.data) + at + 2 }, 32, cold_filter_seed)
	}
	return hash.wyhash_c(key.str, u64(key.len), cold_filter_seed)
}

// cold_put_k16_known is cold_put_k16 for a field whose digest `d` the caller
// already holds (32 bytes: `s` is the address of `d`), so the text is not
// parsed again; with no digest it is cold_put_k16.
fn cold_put_k16_known(mut b []u8, s string, d []u8) {
	if d.len == 32 {
		refs_put_u16(mut b, cold_k16_digest)
		cxstore.bytes_put(mut b, d)
		return
	}
	cold_put_k16(mut b, s)
}

// cold_key_digest — the doc key's digest: the one the record carries, else
// derived from its text (empty when the key is not an address)
fn cold_key_digest(d ColdDoc) []u8 {
	if d.kd.len == 32 {
		return d.kd
	}
	return cxstore.address_digest(d.key) or { []u8{} }
}
const cold_refs_head = 8 + 8 * 8
const cold_refs_head4 = 8 + 16 * 8

@[heap]
struct ColdRefs {
mut:
	im      &ColdImage = unsafe { nil }
	// DESIGN-2037 M1 (B1): the memoized top of the doc / alias index's binary
	// search (cold_memo_new; 0 = none yet), built by the first lookup that
	// claims it (dclaim / aclaim) — the open reads its header block alone
	dm     u64
	am     u64
	dclaim u64
	aclaim u64
	// P8X (1): the removal lists' filters (store_cold_dead_filter.v)
	ddf     u64
	adf     u64
	ddclaim u64
	adclaim u64
	ndocs   int
	nalias  int
	nerased int
	di      int // doc index offset
	do_     int // doc order offset
	ai      int // alias index offset
	ao      int // alias order offset
	er      int // erased offset
	ndo     int // new docs (the order table's length)
	nao     int // new aliases
	ndd     int // dead docs
	nda     int // dead aliases
	ddi     int // dead-doc index offset
	dai     int // dead-alias index offset
	live_d  int // live docs of the stack up to this image
	live_a  int // live aliases of the stack up to this image
	v5      bool // CXREFS05: a u16 length of 0xFFFF is a 32-byte digest
	// CXREFS06 (P9X): keyed indexes of `istr` bytes an entry (8 before), the
	// record offset at `ioff` in an entry; `kx` = searched by their keys
	v6   bool
	istr int = 8
	ioff int
	kx   bool
	// the doc / alias index's prefix section offset, its run-prefix block
	// (store_kidx_2037.v; 0 = not read yet) and the block's askers
	dpo int
	apo int
	dkp u64
	akp u64
	dkc u64
	akc u64
	// the image's filter block (cx-platform-store#26): the offsets of the doc
	// and the alias Bloom filter, 0 for none
	dfo int
	afo int
	// cx-private#2037 P26X (2b): a freeze's hot refs not yet encoded — the
	// encoder's own doc and alias lists, their keys' records, the removals;
	// the checkpoint job encodes it off the store lock (CX_2037_LEADIO=1)
	// and its adopt swaps in the encoded level. A record is an index into
	// the lists; read through the record methods only.
	raw &RefsRaw = unsafe { nil }
}

// The filter block (cx-platform-store#26; store.md §10.1 Refs images). Past
// the merge cap the levels stay separate and a lookup reads one more level
// per cap of history, so each level written since carries a Bloom filter over
// its doc keys and one over its alias names: a key a level does not hold is
// ruled out by 7 probes of the filter instead of a binary search through the
// level. 10 bits a key: about 1 % of the levels a key is not in are searched
// anyway, and a filter never rules out a key its level holds. The block sits
// between the header and the first record — the tag, then the absolute
// offsets of the two filters — so an image without it (written before) opens
// as it did and answers every lookup by search. A filter is a u64 bit count m
// (in the blocked form below; 0 for an empty filter) and m/64 u64 words, read through
// the mapped image like every other section: the open reads the block's tag
// and offsets in the header block, and a filter's blocks are checked the first
// time a probe reaches them.
const cold_filter_tag = 'CXFILT01'
const cold_filter_bits_per_key = 10
const cold_filter_probes = 7
const cold_filter_seed = u64(0x9e3779b97f4a7c15)

// cold_key_hash — the filter hash of a doc key: of the 32-byte digest `kd`
// when the key is a sha2-256 address (cxstore.address_digest), else of its
// text, so an address hashes the same however an image stores it.
fn cold_key_hash(key string, kd []u8) u64 {
	if kd.len == 32 {
		return hash.wyhash_c(kd.data, 32, cold_filter_seed)
	}
	return hash.wyhash_c(key.str, u64(key.len), cold_filter_seed)
}

fn cold_name_hash(name string) u64 {
	return hash.wyhash_c(name.str, u64(name.len), cold_filter_seed)
}

// The blocked form (cx-platform-store#17; store.md §10.1 Refs images): the
// bit count carries cold_filter_blocked, and the filter is m/512 blocks of
// 512 bits. A key's 7 probes all fall in the one block its hash's high half
// picks, 9 bits each of the hash times an odd constant, so a probe of a level
// reads one 64-byte block — one cache line, where the flat form reads 7
// scattered words, each a miss on a filter past the cache — at about the
// same false positive rate (1.0 % against 0.8 % at 10 bits a key).
const cold_filter_blocked = u64(1) << 63
const cold_filter_mix = u64(0xff51afd7ed558ccd)

// cold_filter_put appends a filter over `hashes` in the blocked form: its
// bit count with the blocked mark (0 for none), its words.
fn cold_filter_put(mut b []u8, hashes []u64) {
	mut words := []u64{}
	cold_filter_put_buf(mut b, hashes, mut words)
}

// cold_filter_put_buf is cold_filter_put with its word list handed in (kept
// for the next filter; cx-platform-store#99)
fn cold_filter_put_buf(mut b []u8, hashes []u64, mut words []u64) {
	nb := (u64(hashes.len * cold_filter_bits_per_key) + 511) / 512
	nw := int(nb * 8)
	if words.len < nw {
		words = []u64{len: nw}
	} else {
		for i in 0 .. nw {
			words[i] = 0
		}
	}
	for h in hashes {
		base := int(((h >> 32) * nb) >> 32) * 8
		g := h * cold_filter_mix
		for i in 0 .. cold_filter_probes {
			bit := (g >> (9 * u64(i))) & 511
			words[base + int(bit >> 6)] |= u64(1) << (bit & 63)
		}
	}
	cold_put_u64(mut b, if nb == 0 { i64(0) } else { i64(cold_filter_blocked | (nb * 512)) })
	for w in words[..nw] {
		cold_put_u64(mut b, i64(w))
	}
}

// filter_has answers false only for a key the level does not hold, by the
// filter at `at` (cold_filter_has).
fn (c &ColdRefs) filter_has(at int, h u64) bool {
	return cold_filter_has(c.im, at, h)
}

// cold_filter_has answers false only for a key the image's filter at `at`
// (its bit count, then its words) rules out; true when `at` is 0 (no
// filter). The open reads only the offsets; a filter's own blocks are read,
// and checked, the first time a probe reaches them. A refs level's filters
// and a lineage segment's (store_lineage_cold.v) share it. A filter without
// the blocked mark (written before cx-platform-store#17's blocked form) is
// probed in its flat form.
fn cold_filter_has(im &ColdImage, at int, h u64) bool {
	if at == 0 {
		return true
	}
	// LEVERS C1 (CX_2037_C1): a cached level's filter pinned on its first
	// probe and read with no shard lock and no block copy after
	if im.cached {
		if cold_ddf_on() {
			// P8X (1): the pinned words read in place — no slice view (a heap
			// allocation a probe) and no byte-wise bounds-checked reads
			p := im.fpin_ptr(at)
			if p > 1 {
				return cold_filter_has_pinned_p(p, h)
			}
		} else {
			pd := im.fpin(at)
			if pd.len > 0 {
				return cold_filter_has_pinned(pd, h)
			}
		}
	}
	w := u64(im.u64(at))
	if w & cold_filter_blocked == 0 {
		return cold_filter_has_flat(im, at, w, h)
	}
	m := w & ~cold_filter_blocked
	if m == 0 || m % 512 != 0 || u64(at) + 8 + m / 8 > u64(im.body) {
		return true
	}
	base := at + 8 + 64 * int(((h >> 32) * (m / 512)) >> 32)
	// the filter's one 64-byte block, through the cold block cache when the
	// image reads by it (cx-private#2037 M1)
	mut d := unsafe { im.data }
	mut fb := [64]u8{}
	mut b0 := base
	if im.cached {
		// in the thread's scratch: no lock past the block's fetch, no copy
		d = if p := im.cspan(base, 64) {
			unsafe { cold_bytes_view(p, 64) }
		} else {
			im.cread(base, 64, &fb[0])
			unsafe { cold_bytes_view(&fb[0], 64) }
		}
		b0 = 0
	} else {
		im.ensure(base, 64)
	}
	g := h * cold_filter_mix
	for i in 0 .. cold_filter_probes {
		bit := (g >> (9 * u64(i))) & 511
		if u64(cold_u64(d, b0 + 8 * int(bit >> 6))) & (u64(1) << (bit & 63)) == 0 {
			return false
		}
	}
	return true
}

// cold_filter_has_flat probes a flat filter of `m` bits: 7 probes over the
// whole filter, by double hashing.
fn cold_filter_has_flat(im &ColdImage, at int, m u64, h u64) bool {
	if m == 0 || m % 64 != 0 || u64(at) + 8 + m / 8 > u64(im.body) {
		return true
	}
	d := (h >> 32) | (h << 32) | 1
	mut x := h
	for _ in 0 .. cold_filter_probes {
		bit := x % m
		if u64(im.u64(at + 8 + 8 * int(bit >> 6))) & (u64(1) << (bit & 63)) == 0 {
			return false
		}
		x += d
	}
	return true
}

// k16_size answers how many bytes follow the u16-length field at `at`.
fn (c &ColdRefs) k16_size(at int) int {
	l := c.im.u16(at)
	return if c.v5 && l == cold_k16_digest { 32 } else { l }
}

// k16_text answers the u16-length field at `at` as text.
fn (c &ColdRefs) k16_text(at int) string {
	l := c.im.u16(at)
	if c.v5 && l == cold_k16_digest {
		return c.im.address(at + 2)
	}
	return c.im.text(at + 2, l)
}

// k16_cmp compares the u16-length field at `at` with `s`, in text order.
// `sd` is the digest `s` names when it is an address (cxstore.address_digest,
// computed once per lookup): two addresses compare as their digests, which is
// their text order (lowercase hex keeps the byte order).
fn (c &ColdRefs) k16_cmp(at int, s string, sd []u8) int {
	l := c.im.u16(at)
	if c.v5 && l == cold_k16_digest {
		if sd.len == 32 {
			return c.im.digest_cmp(at + 2, sd)
		}
		return c.im.address_cmp(at + 2, s)
	}
	return c.im.cmp(at + 2, l, s)
}

fn cold_u16(d []u8, at int) int {
	return int(d[at]) | (int(d[at + 1]) << 8)
}

fn cold_u32(d []u8, at int) int {
	return int(u32(d[at]) | (u32(d[at + 1]) << 8) | (u32(d[at + 2]) << 16) | (u32(d[at + 3]) << 24))
}

fn cold_u64(d []u8, at int) i64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v |= u64(d[at + i]) << (8 * i)
	}
	return i64(v)
}

// cold_put_u64 / cold_set_u64 append or overwrite a little-endian u64 through
// the buffer: a push or an element store a byte called the collector's write
// barrier eight times a field (cx-platform-store#26)
fn cold_put_u64(mut b []u8, v i64) {
	cxstore.bytes_put_le(mut b, u64(v), 8)
}

fn cold_set_u64(mut b []u8, at int, v i64) {
	cxstore.bytes_set_le(mut b, at, u64(v), 8)
}

// cold_cmp compares the `n` bytes of `d` at `at` with `s` (memcmp order).
fn cold_cmp(d []u8, at int, n int, s string) int {
	m := if n < s.len { n } else { s.len }
	for i in 0 .. m {
		a := d[at + i]
		b := s[i]
		if a != b {
			return if a < b { -1 } else { 1 }
		}
	}
	return n - s.len
}

// ── write ──────────────────────────────────────────────────────────────────

struct ColdDoc {
	key  string
	root []u8
	blob bool
	over bool // an override of a lower level's doc (keeps its position)
	// kd — the key's 32-byte digest when the key is an address and the caller
	// read it as stored (a level merge, cx-platform-store#17); empty: the
	// encoder derives it from the text
	kd []u8
}

struct ColdAlias {
	name  string
	value string
	over  bool
	vd    []u8 // the value's digest, as ColdDoc.kd
}

// ColdSortKey is one record's key and its position in the encode order — the
// sorted-index build sorts these instead of positions through a closure.
struct ColdSortKey {
mut:
	pre u64 // the key's 8 bytes after the keys' common prefix, big-endian
	key string
	at  int
}

// cold_sort_keyed sorts `idx` by key, byte order (cx-platform-store#26): every
// key shares the same leading bytes (a doc key's `sha2-256:`), so each pair
// carries the 8 bytes after that common prefix as a big-endian u64 (zero
// padded) and the compare reads the u64 first, the strings only when the u64s
// tie. A zero-padded prefix orders as the strings do wherever the u64s differ.
// The index sort compared the full strings byte by byte: about half of a
// level's encode at 1,000,000 rows (box-p-n3s26).
fn cold_sort_keyed(mut idx []ColdSortKey) {
	mut tmp := []ColdSortKey{}
	cold_sort_keyed_buf(mut idx, mut tmp)
}

// cold_sort_keyed_buf is cold_sort_keyed with the radix sort's second buffer
// handed in (cx-platform-store#96): a caller that sorts two indexes passes one
// buffer to both, which grows it to the longer of them once. Each sort made
// its own, n x 32 B: a 20,000-doc, 20,000-alias level encode allocated
// 8,650,666 B against the 8,280,136 B bar of
// store_refs_encode_digest_26_test.
fn cold_sort_keyed_buf(mut idx []ColdSortKey, mut tmp []ColdSortKey) {
	if idx.len < 2 {
		return
	}
	first := idx[0].key
	mut c := first.len
	for k in idx {
		if k.key.len < c {
			c = k.key.len
		}
		mut i := 0
		for i < c && k.key[i] == first[i] {
			i++
		}
		c = i
		if c == 0 {
			break
		}
	}
	for mut k in idx {
		k.pre = cold_sort_prefix(k.key, c)
	}
	cold_sort_by_pre_buf(mut idx, mut tmp)
}

// cold_sort_radix_min — below it the compare sort is as fast
const cold_sort_radix_min = 64

// cold_sort_by_pre orders `idx` as cold_sort_key_cmp does — by `pre`, then the
// key, then the encode position — without a compare per pair
// (cx-platform-store#26): a byte-wise radix sort over `pre`, least byte
// first, each pass stable and a pass skipped when every element has the same
// byte there (counted names differ in their last bytes only), then a compare
// sort inside each run of equal `pre` (digests: none). The order is total, so
// the result is the stable compare sort's, element for element. The compare
// sort of every element was 80 of the committing thread's 670 samples in the
// store at 10,000,000 rows (box-2 bin/store-write-m/p26/s-late.txt): a commit
// sorts its 10,000 doc keys and its 10,000 alias names.
fn cold_sort_by_pre(mut idx []ColdSortKey) {
	mut tmp := []ColdSortKey{}
	cold_sort_by_pre_buf(mut idx, mut tmp)
}

// cold_sort_by_pre_buf is cold_sort_by_pre with its second buffer handed in:
// `tmp` is grown to idx.len when it is shorter, and kept for the next sort
fn cold_sort_by_pre_buf(mut idx []ColdSortKey, mut tmp []ColdSortKey) {
	n := idx.len
	if n < cold_sort_radix_min {
		idx.sort_with_compare(cold_sort_key_cmp)
		return
	}
	if tmp.len < n {
		tmp = []ColdSortKey{len: n}
	}
	mut a := unsafe { &ColdSortKey(idx.data) }
	mut b := unsafe { &ColdSortKey(tmp.data) }
	mut counts := [256]int{}
	for pass in 0 .. 8 {
		sh := u32(pass * 8)
		for i in 0 .. 256 {
			counts[i] = 0
		}
		for i in 0 .. n {
			counts[int((unsafe { a[i] }.pre >> sh) & 0xff)]++
		}
		if counts[int((unsafe { a[0] }.pre >> sh) & 0xff)] == n {
			continue
		}
		mut sum := 0
		for i in 0 .. 256 {
			c := counts[i]
			counts[i] = sum
			sum += c
		}
		for i in 0 .. n {
			d := int((unsafe { a[i] }.pre >> sh) & 0xff)
			unsafe {
				b[counts[d]] = a[i]
			}
			counts[d]++
		}
		a, b = b, a
	}
	if voidptr(a) != idx.data {
		unsafe { vmemcpy(idx.data, a, n * int(sizeof(ColdSortKey))) }
	}
	// the runs `pre` ties in: by the key, then the encode position
	mut i := 0
	for i < n {
		mut j := i + 1
		for j < n && idx[j].pre == idx[i].pre {
			j++
		}
		if j - i > 1 {
			mut run := idx[i..j].clone()
			run.sort_with_compare(cold_sort_key_cmp)
			for k in 0 .. run.len {
				idx[i + k] = run[k]
			}
		}
		i = j
	}
}

fn cold_sort_key_cmp(a &ColdSortKey, b &ColdSortKey) int {
	if a.pre != b.pre {
		return if a.pre < b.pre { -1 } else { 1 }
	}
	if a.key < b.key {
		return -1
	}
	if b.key < a.key {
		return 1
	}
	// equal keys keep their encode order, as the stable sort kept them
	return if a.at < b.at {
		-1
	} else if a.at > b.at {
		1
	} else {
		0
	}
}

// cold_sort_prefix is the 8 bytes of `key` from `c` as a big-endian u64,
// zero padded past the key's end
fn cold_sort_prefix(key string, c int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v <<= 8
		if c + i < key.len {
			v |= u64(key[c + i])
		}
	}
	return v
}

// cold_refs_encode serializes the live refs as a BASE image: `docs` /
// `aliases` in insertion order, `erased` as (hash, tombstone) pairs.
fn cold_refs_encode(docs []ColdDoc, aliases []ColdAlias, erased [][]string) []u8 {
	return cold_refs_encode_level(docs, aliases, erased, []string{}, []string{}, docs.len,
		aliases.len)
}

// cold_refs_encode_chunks serializes the live refs as a BASE image and, past
// `cap` records, as a base plus levels of at most `cap` records each (no two
// hold a key, so they stack in any order; every one carries the erased set
// and the stack's live counts up to it). A rebase past the cold cap
// (cx-private#2036) keeps cx-platform-store#16's bound on one image's size;
// past ckpt_gen_reserve / 2 chunks the chunks grow instead, so a background
// job's generations stay in its reserve.
fn cold_refs_encode_chunks(docs []ColdDoc, aliases []ColdAlias, erased [][]string, cap int) [][]u8 {
	total := docs.len + aliases.len
	if cap <= 0 || total <= cap {
		return [cold_refs_encode(docs, aliases, erased)]
	}
	mut per := cap
	if (total + per - 1) / per > ckpt_gen_reserve / 2 {
		per = (total + ckpt_gen_reserve / 2 - 1) / (ckpt_gen_reserve / 2)
	}
	mut out := [][]u8{}
	mut di := 0
	mut ai := 0
	for di < docs.len || ai < aliases.len {
		dn := if docs.len - di < per { docs.len - di } else { per }
		an0 := per - dn
		an := if aliases.len - ai < an0 { aliases.len - ai } else { an0 }
		out << cold_refs_encode_level(docs[di..di + dn], aliases[ai..ai + an], erased, []string{},
			[]string{}, di + dn, ai + an)
		di += dn
		ai += an
	}
	return out
}

// cold_refs_encode_level serializes one level: the new records in insertion
// order (their `over` false) and the overrides anywhere among them, the
// docs and aliases it removes from the levels below, the erased set and the
// live counts of the whole stack once this level is on it.
fn cold_refs_encode_level(docs []ColdDoc, aliases []ColdAlias, erased [][]string, dead_docs []string, dead_alias []string, live_d int, live_a int) []u8 {
	mut e := ColdEncBuf{}
	cold_refs_encode_level_into(mut e, docs, aliases, erased, dead_docs, dead_alias, live_d,
		live_a)
	return e.b
}

// ColdEncBuf — a level encode's working memory (cx-platform-store#99): the
// image and its offset, sort and hash lists. A columnar table's commit state
// holds one and reuses it from commit to commit (store_columnar_commit_body):
// a commit's encode then allocates nothing once the buffers have grown to a
// batch's size, where each built them anew (~0.5 KB a document)
struct ColdEncBuf {
mut:
	b        []u8
	doc_off  []i64
	al_off   []i64
	didx     []ColdSortKey
	aidx     []ColdSortKey
	sort_tmp []ColdSortKey
	dh       []u64
	ah       []u64
	words    []u64
	// P23X (CX_2037_CKLEAN): the keyed indexes' values, held
	dvals []u64
	avals []u64
}

// cold_bytes_reset empties a held byte buffer in place and keeps its
// capacity (cx-platform-store#99). V's clear() lets a buffer go once a slice
// of it was taken, and cold_seal_image slices the image for its block CRCs,
// so a held image was dropped and regrown from nothing at every commit (345
// B a document of a put-docs call's commit, the 12-02 probe). Only for a
// buffer no view outlives: a level's image is written to its file and the
// level is reopened from the file.
@[inline]
fn cold_bytes_reset(mut b []u8) {
	unsafe { b.grow_len(-b.len) }
}

// cold_held_i64 / cold_held_u64 / cold_held_keys empty a held list for `n`
// entries: sized to `n` at once when it is shorter (as the one-shot encode
// sized its lists), else emptied in place with its capacity kept
fn cold_held_i64(mut a []i64, n int) {
	if a.cap < n {
		a = []i64{cap: n}
	} else {
		unsafe { a.grow_len(-a.len) }
	}
}

fn cold_held_u64(mut a []u64, n int) {
	if a.cap < n {
		a = []u64{cap: n}
	} else {
		unsafe { a.grow_len(-a.len) }
	}
}

fn cold_held_keys(mut a []ColdSortKey, n int) {
	if a.cap < n {
		a = []ColdSortKey{cap: n}
	} else {
		unsafe { a.grow_len(-a.len) }
	}
}

// cold_refs_encode_level_into is cold_refs_encode_level into `eb`: the image
// is eb.b, valid until the next encode into `eb`
fn cold_refs_encode_level_into(mut eb ColdEncBuf, docs []ColdDoc, aliases []ColdAlias, erased [][]string, dead_docs []string, dead_alias []string, live_d int, live_a int) {
	// P9X: a keyed image (CXREFS06) while CX_2037_KIDX is on
	kx := kidx_on()
	// P23X (CX_2037_CKLEAN): the indexes are sorted first and the image is
	// sized to an upper bound of its bytes (the estimate was ~40 % over a W1
	// level's image)
	lean := cklean_on()
	// sorted indexes — sorted as (key, position) pairs, never through a
	// capturing compare: a V closure's captured context is uncollectable (the
	// runtime pins it for the life of the process, with everything it
	// reaches), so a `fn [docs]` here kept every checkpoint's whole doc and
	// alias lists alive — a writer's heap grew with every level it ever wrote
	// (cx-platform-store#16).
	mut didx := unsafe { eb.didx }
	cold_held_keys(mut didx, docs.len)
	for i, d in docs {
		didx << ColdSortKey{
			key: d.key
			at:  i
		}
	}
	// the radix sort's second buffer, one for both indexes (cx-platform-store#96)
	// (none when both are short enough for the compare sort)
	sort_n := if docs.len > aliases.len { docs.len } else { aliases.len }
	mut sort_tmp := unsafe { eb.sort_tmp }
	if sort_n >= cold_sort_radix_min && sort_tmp.len < sort_n {
		sort_tmp = []ColdSortKey{len: sort_n}
	}
	cold_sort_keyed_buf(mut didx, mut sort_tmp)
	mut aidx := unsafe { eb.aidx }
	cold_held_keys(mut aidx, aliases.len)
	for i, a in aliases {
		aidx << ColdSortKey{
			key: a.name
			at:  i
		}
	}
	cold_sort_keyed_buf(mut aidx, mut sort_tmp)
	mut dvals := []u64{}
	mut dpres := []string{}
	mut dstarts := []int{}
	mut avals := []u64{}
	mut apres := []string{}
	mut astarts := []int{}
	if kx && lean {
		// P23X: the values straight from the sorted pairs into held lists
		dvals = unsafe { eb.dvals }
		dpres, dstarts = kidx_keys_encode_sk(didx, mut dvals)
		avals = unsafe { eb.avals }
		apres, astarts = kidx_keys_encode_sk(aidx, mut avals)
	} else if kx {
		dvals, dpres, dstarts = kidx_keys_encode(didx.map(it.key))
		avals, apres, astarts = kidx_keys_encode(aidx.map(it.key))
	}
	est := if lean {
		cold_level_bound(docs, aliases, erased, dead_docs, dead_alias, kx, dpres, apres)
	} else {
		cold_refs_head4 + docs.len * 130 + aliases.len * 140
	}
	mut b := unsafe { eb.b }
	if b.cap < est {
		b = []u8{cap: est}
	} else {
		cold_bytes_reset(mut b)
	}
	b << if kx { cold_refs_magic6.bytes() } else { cold_refs_magic5.bytes() }
	for _ in 0 .. 16 {
		cold_put_u64(mut b, 0)
	}
	// the filter block: its tag and the two filters' offsets (set below)
	// (CXREFS06: and the two index prefixes' offsets)
	b << cold_filter_tag.bytes()
	cold_put_u64(mut b, 0)
	cold_put_u64(mut b, 0)
	if kx {
		cold_put_u64(mut b, 0)
		cold_put_u64(mut b, 0)
	}
	mut doc_off := unsafe { eb.doc_off }
	cold_held_i64(mut doc_off, docs.len)
	mut ndo := 0
	for d in docs {
		doc_off << i64(b.len)
		cxstore.bytes_put_u8(mut b, if d.blob && d.over {
			u8(`b`)
		} else if d.blob {
			u8(`B`)
		} else if d.over {
			u8(`d`)
		} else {
			u8(`D`)
		})
		if !d.over {
			ndo++
		}
		cold_put_k16_known(mut b, d.key, d.kd) // at doc_off + 1
		cxstore.bytes_put(mut b, d.root)
	}
	mut al_off := unsafe { eb.al_off }
	cold_held_i64(mut al_off, aliases.len)
	mut nao := 0
	for a in aliases {
		al_off << i64(b.len)
		if a.over {
			refs_put_u32(mut b, int(u32(a.name.len) | 0x80000000))
		} else {
			refs_put_u32(mut b, a.name.len)
			nao++
		}
		cxstore.bytes_put_ptr(mut b, a.name.str, a.name.len)
		cold_put_k16_known(mut b, a.value, a.vd)
	}
	er_at := b.len
	for e in erased {
		cold_put_k16(mut b, e[0])
		refs_put_u32(mut b, e[1].len)
		cxstore.bytes_put_ptr(mut b, e[1].str, e[1].len)
	}
	mut dd := dead_docs.clone()
	dd.sort()
	mut dd_off := []i64{cap: dd.len}
	for k in dd {
		dd_off << i64(b.len)
		cold_put_k16(mut b, k)
	}
	mut da := dead_alias.clone()
	da.sort()
	mut da_off := []i64{cap: da.len}
	for n in da {
		da_off << i64(b.len)
		refs_put_u32(mut b, n.len)
		cxstore.bytes_put_ptr(mut b, n.str, n.len)
	}
	di_at := b.len
	for x, k in didx {
		if kx {
			cold_put_u64(mut b, i64(dvals[x]))
		}
		cold_put_u64(mut b, doc_off[k.at])
	}
	do_at := b.len
	for i, o in doc_off {
		if !docs[i].over {
			cold_put_u64(mut b, o)
		}
	}
	ai_at := b.len
	for x, k in aidx {
		if kx {
			cold_put_u64(mut b, i64(avals[x]))
		}
		cold_put_u64(mut b, al_off[k.at])
	}
	ao_at := b.len
	for i, o in al_off {
		if !aliases[i].over {
			cold_put_u64(mut b, o)
		}
	}
	ddi_at := b.len
	for o in dd_off {
		cold_put_u64(mut b, o)
	}
	dai_at := b.len
	for o in da_off {
		cold_put_u64(mut b, o)
	}
	df_at := b.len
	// the doc keys' hashes from the fields written above: a digest is read
	// from the image, never parsed from the key again
	mut dh := unsafe { eb.dh }
	cold_held_u64(mut dh, docs.len)
	for _ in 0 .. docs.len {
		dh << 0
	}
	for i, d in docs {
		dh[i] = cold_k16_hash(b, int(doc_off[i]) + 1, d.key)
	}
	cold_filter_put_buf(mut b, dh, mut eb.words)
	af_at := b.len
	mut ah := unsafe { eb.ah }
	cold_held_u64(mut ah, aliases.len)
	for a in aliases {
		ah << cold_name_hash(a.name)
	}
	cold_filter_put_buf(mut b, ah, mut eb.words)
	cold_set_u64(mut b, cold_refs_head4 + 8, i64(df_at))
	cold_set_u64(mut b, cold_refs_head4 + 16, i64(af_at))
	if kx {
		cold_set_u64(mut b, cold_refs_head4 + 24, i64(b.len))
		kidx_put_pres(mut b, dpres, dstarts)
		cold_set_u64(mut b, cold_refs_head4 + 32, i64(b.len))
		kidx_put_pres(mut b, apres, astarts)
	}
	for k, v in [i64(docs.len), i64(aliases.len), i64(erased.len), i64(di_at), i64(do_at), i64(ai_at),
		i64(ao_at), i64(er_at), i64(ndo), i64(nao), i64(dd.len), i64(da.len), i64(ddi_at), i64(dai_at),
		i64(live_d), i64(live_a)] {
		cold_set_u64(mut b, 8 + 8 * k, v)
	}
	cold_seal_image(mut b)
	// the lists go back to the buffer, their keys let go
	for mut k in didx {
		k.key = ''
	}
	for mut k in aidx {
		k.key = ''
	}
	for mut k in sort_tmp {
		k.key = ''
	}
	eb.b = b
	eb.doc_off = doc_off
	eb.al_off = al_off
	eb.didx = didx
	eb.aidx = aidx
	eb.sort_tmp = sort_tmp
	eb.dh = dh
	eb.ah = ah
	if kx && lean {
		eb.dvals = dvals
		eb.avals = avals
	}
}

// ── open ───────────────────────────────────────────────────────────────────

// cold_refs_open maps the CXREFS03/04 image at `path` (its trailer checked
// against `want`, the manifest's record) and checks its section bounds.
fn cold_refs_open(path string, want string) !&ColdRefs {
	im := cold_image_open(path, want, 'refs checkpoint')!
	return cold_refs_on(im, os.base(path))
}

// cold_refs_mem — a level whose image is still only in memory (#784 S2b).
fn cold_refs_mem(img []u8, name string) !&ColdRefs {
	im := cold_image_mem(img, name)!
	return cold_refs_on(im, name)
}

fn cold_refs_on(img &ColdImage, name string) !&ColdRefs {
	mut im := img
	magic := im.text(0, 8)
	if magic != cold_refs_magic && magic != cold_refs_magic4 && magic != cold_refs_magic5
		&& magic != cold_refs_magic6 {
		im.close()
		return error('refs checkpoint ${name} has a bad magic')
	}
	mut c := &ColdRefs{
		im: im
		v5: magic == cold_refs_magic5 || magic == cold_refs_magic6
		v6: magic == cold_refs_magic6
	}
	if c.v6 {
		c.istr = 16
		c.ioff = 8
	}
	body := im.body
	c.ndocs = int(im.u64(8))
	c.nalias = int(im.u64(16))
	c.nerased = int(im.u64(24))
	c.di = int(im.u64(32))
	c.do_ = int(im.u64(40))
	c.ai = int(im.u64(48))
	c.ao = int(im.u64(56))
	c.er = int(im.u64(64))
	mut head := cold_refs_head
	if magic == cold_refs_magic4 || c.v5 {
		head = cold_refs_head4
		c.ndo = int(im.u64(72))
		c.nao = int(im.u64(80))
		c.ndd = int(im.u64(88))
		c.nda = int(im.u64(96))
		c.ddi = int(im.u64(104))
		c.dai = int(im.u64(112))
		c.live_d = int(im.u64(120))
		c.live_a = int(im.u64(128))
	} else {
		c.ndo = c.ndocs
		c.nao = c.nalias
		c.live_d = c.ndocs
		c.live_a = c.nalias
	}
	if c.ndocs < 0 || c.nalias < 0 || c.nerased < 0 || c.ndo < 0 || c.ndo > c.ndocs
		|| c.nao < 0 || c.nao > c.nalias || c.ndd < 0 || c.nda < 0 || c.live_d < 0
		|| c.live_a < 0 || c.di + c.istr * c.ndocs > body || c.do_ + 8 * c.ndo > body
		|| c.ai + c.istr * c.nalias > body || c.ao + 8 * c.nao > body || c.er > body
		|| c.ddi + 8 * c.ndd > body || c.dai + 8 * c.nda > body || c.di < head {
		c.close()
		return error('refs checkpoint ${name} is malformed (section bounds)')
	}
	// the filter block, when the image carries one: its tag right after the
	// header (an image written before it has its first record there)
	fb := if c.v6 { cold_refs_fblock6 } else { 24 }
	if c.v5 && body >= cold_refs_head4 + fb && im.text(cold_refs_head4, 8) == cold_filter_tag {
		df := int(im.u64(cold_refs_head4 + 8))
		af := int(im.u64(cold_refs_head4 + 16))
		if df < cold_refs_head4 + fb || df + 8 > body || af < cold_refs_head4 + fb
			|| af + 8 > body {
			c.close()
			return error('refs checkpoint ${name} is malformed (filter bounds)')
		}
		c.dfo = df
		c.afo = af
	}
	if c.v6 {
		// the two index prefixes (P9X)
		dp := int(im.u64(cold_refs_head4 + 24))
		ap := int(im.u64(cold_refs_head4 + 32))
		if dp <= 0 || dp + 4 > body || ap <= 0 || ap + 4 > body {
			c.close()
			return error('refs checkpoint ${name} is malformed (index prefix bounds)')
		}
		c.dpo = dp
		c.apo = ap
		c.kx = kidx_on()
	}
	return c
}

// A memo (DESIGN-2037 M1 (B1)): one C block, never moved, freed at the
// level's close — u64 cpl, u64 pre[cold_memo_n] (0 = unfilled), the index's
// common key prefix (cpl bytes). Its address is published in a u64 field.
fn cold_memo_new(cp string) u64 {
	n := 8 + 8 * cold_memo_n + cp.len
	p := unsafe { &u8(C.malloc(usize(n))) }
	unsafe {
		vmemset(p, 0, n)
		*(&u64(p)) = u64(cp.len)
		vmemcpy(p + 8 + 8 * cold_memo_n, cp.str, cp.len)
	}
	return u64(voidptr(p))
}

@[inline]
fn cold_memo_cpl(m u64) int {
	return int(unsafe { *(&u64(voidptr(m))) })
}

@[inline]
fn cold_memo_pre(m u64) &u64 {
	return unsafe { &u64(voidptr(m)) + 1 }
}

// cold_memo_covers — `key` starts with the memo's common prefix
fn cold_memo_covers(m u64, key string) bool {
	cpl := cold_memo_cpl(m)
	if key.len < cpl {
		return false
	}
	return unsafe { vmemcmp(key.str, &u8(voidptr(m)) + 8 + 8 * cold_memo_n, cpl) } == 0
}

fn cold_memo_free(m u64) {
	if m != 0 {
		unsafe { C.free(voidptr(m)) }
	}
}

// doc_memo / alias_memo — the index's memo, built by the first lookup that
// claims it (others search without it meanwhile); 0 for a mapped image or an
// index too small to need one
fn (c &ColdRefs) doc_memo() u64 {
	if c.raw != unsafe { nil } {
		return 0
	}
	m := stdatomic.load_u64(&c.dm)
	if m != 0 || !c.im.cached || c.ndocs <= cold_memo_n {
		return m
	}
	if !cold_claim_first(&c.dclaim) {
		return 0
	}
	nm := if c.v6 {
		cold_memo_new('') // keyed: each node holds its run's 8 bytes
	} else {
		cold_memo_new(cold_common_prefix(c.doc_key_at(c.doc_sorted_rec(0)), c.doc_key_at(c.doc_sorted_rec(c.ndocs - 1))))
	}
	stdatomic.store_u64(&c.dm, nm)
	return nm
}

fn (c &ColdRefs) alias_memo() u64 {
	if c.raw != unsafe { nil } {
		return 0
	}
	m := stdatomic.load_u64(&c.am)
	if m != 0 || !c.im.cached || c.nalias <= cold_memo_n {
		return m
	}
	if !cold_claim_first(&c.aclaim) {
		return 0
	}
	nm := if c.v6 {
		cold_memo_new('')
	} else {
		cold_memo_new(cold_common_prefix(c.alias_name_at(c.alias_sorted_rec(0)), c.alias_name_at(c.alias_sorted_rec(c.nalias - 1))))
	}
	stdatomic.store_u64(&c.am, nm)
	return nm
}

// cold_memo_n — the memoized positions an index: the binary search's first
// 10 levels (DESIGN-2037 M1 (B1), 2037h 12:53)
const cold_memo_n = 1023

fn cold_common_prefix(a string, b string) string {
	mut i := 0
	for i < a.len && i < b.len && a[i] == b[i] {
		i++
	}
	return a[..i]
}

// cold_memo_enc — the order-preserving 8 bytes of `s` past `cpl` (zero-
// padded, big-endian), shifted to set the top bit: 0 is never a filled slot,
// and a < b here means s < t (equal: compare the records)
@[inline]
fn cold_memo_enc(s string, cpl int) u64 {
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(if cpl + i < s.len { s[cpl + i] } else { u8(0) })
	}
	return (v >> 1) | (u64(1) << 63)
}

fn (mut c ColdRefs) close() {
	c.raw = unsafe { nil }
	cold_ddf_free(c.ddf, 0)
	c.ddf = 0
	cold_ddf_free(c.adf, 0)
	c.adf = 0
	cold_memo_free(c.dm)
	c.dm = 0
	// the claims retire with their slots (P7X-FIX2)
	kidx_pre_free(c.dkp)
	c.dkp = 0
	c.dkc = 0
	kidx_pre_free(c.akp)
	c.akp = 0
	c.akc = 0
	cold_memo_free(c.am)
	c.am = 0
	if c.im != unsafe { nil } {
		mut im := c.im
		im.close()
	}
}

// size is the level's weight for the merge policy: records and tombstones.
fn (c &ColdRefs) size() int {
	return c.ndocs + c.nalias + c.ndd + c.nda
}

// ── read ───────────────────────────────────────────────────────────────────

fn (c &ColdRefs) doc_key_at(rec int) string {
	if c.raw != unsafe { nil } {
		return c.raw.dkey(rec)
	}
	return c.k16_text(rec + 1)
}

// k16_digest answers the u16-length field at `at` as the 32 bytes it stores
// when it holds an address (CXREFS05), else empty
fn (c &ColdRefs) k16_digest(at int) []u8 {
	if c.v5 && c.im.u16(at) == cold_k16_digest {
		return c.im.raw(at + 2, 32)
	}
	return []u8{}
}

// doc_kd_at — the record's key digest as stored (k16_digest)
fn (c &ColdRefs) doc_kd_at(rec int) []u8 {
	if c.raw != unsafe { nil } {
		return cxstore.address_digest(c.raw.dkey(rec)) or { []u8{} }
	}
	return c.k16_digest(rec + 1)
}

fn (c &ColdRefs) doc_root_at(rec int) []u8 {
	if c.raw != unsafe { nil } {
		return c.raw.droot(rec)
	}
	return c.im.raw(rec + 3 + c.k16_size(rec + 1), 32)
}

fn (c &ColdRefs) doc_blob_at(rec int) bool {
	if c.raw != unsafe { nil } {
		return c.raw.dkey(rec) in c.raw.blobs
	}
	k := c.im.u8_at(rec)
	return k == `B` || k == `b`
}

// doc_new_at answers whether the record is new at this level (in its order
// table) rather than an override of a lower level's doc.
fn (c &ColdRefs) doc_new_at(rec int) bool {
	if c.raw != unsafe { nil } {
		return !c.raw.dover(rec)
	}
	k := c.im.u8_at(rec)
	return k == `D` || k == `B`
}

// doc_find answers the record offset of `key`, or -1.
fn (c &ColdRefs) doc_find(key string) int {
	kd := cxstore.address_digest(key) or { []u8{} }
	return c.doc_find_at(key, kd, cold_key_hash(key, kd))
}

// doc_find_at is doc_find with the key's digest (empty when it is not an
// address) and its filter hash, computed once for a lookup through the stack.
fn (c &ColdRefs) doc_find_at(key string, kd []u8, h u64) int {
	return c.doc_find_f(key, kd, h, true)
}

// doc_find_f — doc_find_at, the level's own filter probed only when `filt`
// (P8X: a level the precise table names is searched without it)
fn (c &ColdRefs) doc_find_f(key string, kd []u8, h u64, filt bool) int {
	if c.raw != unsafe { nil } {
		if key !in c.raw.roots {
			return -1
		}
		return c.raw.drec(key)
	}
	if filt && !c.filter_has(c.dfo, h) {
		return -1
	}
	kidx_search()
	if c.kx {
		return c.doc_find_kx(key, kd)
	}
	mut lo := 0
	mut hi := c.ndocs - 1
	// the memoized top of the search (M1 (B1)): a probe whose record's
	// prefix differs from the key's is decided without reading it
	dm := c.doc_memo()
	memo := if dm != 0 && cold_memo_covers(dm, key) { cold_memo_pre(dm) } else { unsafe { &u64(nil) } }
	cpl := if dm != 0 { cold_memo_cpl(dm) } else { 0 }
	kp := if memo != unsafe { nil } { cold_memo_enc(key, cpl) } else { u64(0) }
	mut node := 0
	for lo <= hi {
		mid := (lo + hi) / 2
		mut r := 0
		mut known := false
		if memo != unsafe { nil } && node < cold_memo_n {
			mv := stdatomic.load_u64(unsafe { memo + node })
			if mv == 0 {
				kidx_cls(kidx_index)
				rec := c.doc_sorted_rec(mid)
				kidx_cls(kidx_record)
				stdatomic.store_u64(unsafe { memo + node }, cold_memo_enc(c.doc_key_at(rec), cpl))
			} else if mv != kp {
				r = if mv < kp { -1 } else { 1 }
				known = true
			}
		}
		if !known {
			kidx_cls(kidx_index)
			rec := c.doc_sorted_rec(mid)
			kidx_cls(kidx_record)
			r = c.k16_cmp(rec + 1, key, kd)
			if r == 0 {
				kidx_cls(kidx_other)
				return rec
			}
		}
		if r < 0 {
			lo = mid + 1
			node = 2 * node + 2
		} else {
			hi = mid - 1
			node = 2 * node + 1
		}
	}
	kidx_cls(kidx_other)
	return -1
}

fn (c &ColdRefs) doc_sorted_rec(i int) int {
	if c.raw != unsafe { nil } {
		return c.raw.sorted().ds[i]
	}
	return int(c.im.u64(c.di + c.istr * i + c.ioff))
}

// doc_order_rec answers the record offset of the i-th NEW doc in insertion
// order (i < ndo).
fn (c &ColdRefs) doc_order_rec(i int) int {
	if c.raw != unsafe { nil } {
		return i
	}
	return int(c.im.u64(c.do_ + 8 * i))
}

// doc_dead answers whether this level removes `key` from the levels below.
fn (c &ColdRefs) doc_dead(key string) bool {
	if c.raw != unsafe { nil } {
		return key in c.raw.ddead
	}
	kd := if c.v5 { cxstore.address_digest(key) or { []u8{} } } else { []u8{} }
	mut lo := 0
	mut hi := c.ndd - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		kidx_cls(kidx_index)
		rec := int(c.im.u64(c.ddi + 8 * mid))
		kidx_cls(kidx_record)
		r := c.k16_cmp(rec, key, kd)
		if r == 0 {
			kidx_cls(kidx_other)
			return true
		}
		if r < 0 {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	kidx_cls(kidx_other)
	return false
}

fn (c &ColdRefs) dead_doc_at(i int) string {
	if c.raw != unsafe { nil } {
		return c.raw.sorted().dd[i]
	}
	rec := int(c.im.u64(c.ddi + 8 * i))
	return c.k16_text(rec)
}

fn (c &ColdRefs) alias_nlen(rec int) int {
	if c.raw != unsafe { nil } {
		return c.raw.aname(rec).len
	}
	return c.im.u32(rec) & 0x7fffffff
}

fn (c &ColdRefs) alias_new_at(rec int) bool {
	if c.raw != unsafe { nil } {
		return !c.raw.aover(rec)
	}
	return c.im.u32(rec) >= 0 // bit 31 clear
}

fn (c &ColdRefs) alias_name_at(rec int) string {
	if c.raw != unsafe { nil } {
		return c.raw.aname(rec)
	}
	nl := c.alias_nlen(rec)
	return c.im.text(rec + 4, nl)
}

fn (c &ColdRefs) alias_value_at(rec int) string {
	if c.raw != unsafe { nil } {
		return c.raw.avalue(rec)
	}
	nl := c.alias_nlen(rec)
	return c.k16_text(rec + 4 + nl)
}

// alias_vd_at — the record's value digest as stored (k16_digest)
fn (c &ColdRefs) alias_vd_at(rec int) []u8 {
	if c.raw != unsafe { nil } {
		return cxstore.address_digest(c.raw.avalue(rec)) or { []u8{} }
	}
	return c.k16_digest(rec + 4 + c.alias_nlen(rec))
}

fn (c &ColdRefs) alias_find(name string) int {
	return c.alias_find_at(name, cold_name_hash(name))
}

// alias_find_at is alias_find with the name's filter hash computed once.
fn (c &ColdRefs) alias_find_at(name string, h u64) int {
	return c.alias_find_f(name, h, true)
}

fn (c &ColdRefs) alias_find_f(name string, h u64, filt bool) int {
	if c.raw != unsafe { nil } {
		if name !in c.raw.avals {
			return -1
		}
		return c.raw.arec(name)
	}
	if filt && !c.filter_has(c.afo, h) {
		return -1
	}
	kidx_search()
	if c.kx {
		return c.alias_find_kx(name)
	}
	mut lo := 0
	mut hi := c.nalias - 1
	am := c.alias_memo()
	memo := if am != 0 && cold_memo_covers(am, name) { cold_memo_pre(am) } else { unsafe { &u64(nil) } }
	cpl := if am != 0 { cold_memo_cpl(am) } else { 0 }
	kp := if memo != unsafe { nil } { cold_memo_enc(name, cpl) } else { u64(0) }
	mut node := 0
	for lo <= hi {
		mid := (lo + hi) / 2
		mut r := 0
		mut known := false
		if memo != unsafe { nil } && node < cold_memo_n {
			mv := stdatomic.load_u64(unsafe { memo + node })
			if mv == 0 {
				kidx_cls(kidx_index)
				rec := c.alias_sorted_rec(mid)
				kidx_cls(kidx_record)
				stdatomic.store_u64(unsafe { memo + node }, cold_memo_enc(c.alias_name_at(rec), cpl))
			} else if mv != kp {
				r = if mv < kp { -1 } else { 1 }
				known = true
			}
		}
		if !known {
			kidx_cls(kidx_index)
			rec := c.alias_sorted_rec(mid)
			kidx_cls(kidx_record)
			nl := c.alias_nlen(rec)
			r = c.im.cmp(rec + 4, nl, name)
			if r == 0 {
				kidx_cls(kidx_other)
				return rec
			}
		}
		if r < 0 {
			lo = mid + 1
			node = 2 * node + 2
		} else {
			hi = mid - 1
			node = 2 * node + 1
		}
	}
	kidx_cls(kidx_other)
	return -1
}

// alias_order_rec answers the i-th NEW alias record (i < nao).
fn (c &ColdRefs) alias_order_rec(i int) int {
	if c.raw != unsafe { nil } {
		return i
	}
	return int(c.im.u64(c.ao + 8 * i))
}

fn (c &ColdRefs) alias_dead(name string) bool {
	if c.raw != unsafe { nil } {
		return name in c.raw.adead
	}
	mut lo := 0
	mut hi := c.nda - 1
	for lo <= hi {
		mid := (lo + hi) / 2
		kidx_cls(kidx_index)
		rec := int(c.im.u64(c.dai + 8 * mid))
		kidx_cls(kidx_record)
		nl := c.im.u32(rec)
		r := c.im.cmp(rec + 4, nl, name)
		if r == 0 {
			kidx_cls(kidx_other)
			return true
		}
		if r < 0 {
			lo = mid + 1
		} else {
			hi = mid - 1
		}
	}
	kidx_cls(kidx_other)
	return false
}

fn (c &ColdRefs) dead_alias_at(i int) string {
	if c.raw != unsafe { nil } {
		return c.raw.sorted().ad[i]
	}
	rec := int(c.im.u64(c.dai + 8 * i))
	return c.im.text(rec + 4, c.im.u32(rec))
}

// dead_alias_lower answers the first dead-alias slot whose name is >= `s`.
fn (c &ColdRefs) dead_alias_lower(s string) int {
	if c.raw != unsafe { nil } {
		return raw_lower(c.raw.sorted().ad, s)
	}
	mut lo := 0
	mut hi := c.nda
	for lo < hi {
		mid := (lo + hi) / 2
		rec := int(c.im.u64(c.dai + 8 * mid))
		if c.im.cmp(rec + 4, c.im.u32(rec), s) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

// erased answers the checkpointed erased records (few: loaded whole).
fn (c &ColdRefs) erased() ![][]string {
	if c.raw != unsafe { nil } {
		return c.raw.erased
	}
	mut out := [][]string{cap: c.nerased}
	mut p := c.er
	for _ in 0 .. c.nerased {
		if p + 2 > c.im.body {
			return error('refs checkpoint erased section is malformed')
		}
		hl := c.k16_size(p)
		if p + 2 + hl + 4 > c.im.body {
			return error('refs checkpoint erased section is malformed')
		}
		h := c.k16_text(p)
		tl := c.im.u32(p + 2 + hl)
		if tl < 0 || p + 6 + hl + tl > c.im.body {
			return error('refs checkpoint erased section is malformed')
		}
		t := c.im.text(p + 6 + hl, tl)
		out << [h, t]
		p += 6 + hl + tl
	}
	return out
}

// alias_lower answers the first sorted-index slot whose name is >= `s`.
fn (c &ColdRefs) alias_lower(s string) int {
	if c.raw != unsafe { nil } {
		return c.raw.sorted().alias_lower(c.raw, s)
	}
	mut lo := 0
	mut hi := c.nalias
	for lo < hi {
		mid := (lo + hi) / 2
		rec := c.alias_sorted_rec(mid)
		nl := c.alias_nlen(rec)
		if c.im.cmp(rec + 4, nl, s) < 0 {
			lo = mid + 1
		} else {
			hi = mid
		}
	}
	return lo
}

fn (c &ColdRefs) alias_sorted_rec(i int) int {
	if c.raw != unsafe { nil } {
		return c.raw.sorted().as_[i]
	}
	return int(c.im.u64(c.ai + c.istr * i + c.ioff))
}

// ── the stack ──────────────────────────────────────────────────────────────

// ColdStack is a store's cold tier: the base image and the levels above it,
// oldest first, with the file each came from and the CRC the manifest names.
@[heap]
struct ColdStack {
mut:
	levels []&ColdRefs
	names  []string
	sums   []string
	ndocs  int // live docs of the whole stack
	nalias int // live aliases of the whole stack
	// the doc_keys order as (level << 32 | order index) per live doc, built on
	// the first positional read of a multi-level stack — a stack is never
	// changed in place (a checkpoint or a compaction installs a new one)
	pos    []u64
	pos_ok bool
	// the stack filter (store.md §10.1; store_stack_filter.v): shared with
	// the stack before this one, `cov` marks the levels it covers
	sfilt     &StackFilter = unsafe { nil }
	cov       []bool
	sfilt_off bool
	stats     &ColdStats = unsafe { nil }
	pv        PrecView // the precise table's slots -> this stack's levels (P8X)
	// P26X: the filter part a checkpoint job prepared off the lock for this
	// stack's newly capped levels (store_sfilt_prep_2037.v); consumed by its adopt
	prep &SfPrep = unsafe { nil }
}

fn cold_stack_of(levels []&ColdRefs, names []string, sums []string) &ColdStack {
	top := levels[levels.len - 1]
	return &ColdStack{
		levels: levels
		names:  names
		sums:   sums
		ndocs:  top.live_d
		nalias: top.live_a
	}
}

fn (mut s ColdStack) close() {
	// a doubling build of the stack filter reads these levels (store_stack_filter.v)
	if s.sfilt != unsafe { nil } {
		sfilt_job_wait(s.sfilt.job)
	}
	for mut l in s.levels {
		l.close()
	}
	s.levels = []
}

// top_sum names the stack: the CRC of its top image (a lineage seal is
// trusted only with the stack it was written against).
fn (s &ColdStack) top_sum() string {
	return s.sums[s.sums.len - 1]
}

// levels_size is the weight of every level above the base.
fn (s &ColdStack) levels_size() int {
	mut n := 0
	for i in 1 .. s.levels.len {
		n += s.levels[i].size()
	}
	return n
}

// doc_lookup answers the level and record of `key`'s live record among the
// levels below `below` (top-down; the first record answers, a tombstone
// first means absent), or (-1, -1).
fn (s &ColdStack) doc_lookup(key string, below int) (int, int) {
	return s.doc_lookup_w(key, below, true)
}

// doc_lookup_w — doc_lookup; `want` false: a raw level's hit answers
// raw_key_rec, no record assigned (the caller reads the key's maps, P26X 2c)
fn (s &ColdStack) doc_lookup_w(key string, below int, want bool) (int, int) {
	cold_walk_count()
	kd := cxstore.address_digest(key) or { []u8{} }
	h := cold_key_hash(key, kd)
	use := s.sfilt != unsafe { nil } && !s.sfilt_off
	prec := use && s.sfilt.pt != unsafe { nil }
	mut asked := false
	mut out := false
	mut plan := PrecPlan{}
	for i := below - 1; i >= 0; i-- {
		if s.levels[i].raw != unsafe { nil } {
			r := s.levels[i].raw
			if key in r.roots {
				return i, if want { r.drec(key) } else { raw_key_rec }
			}
			if key in r.ddead {
				return -1, -1
			}
			continue
		}
		capped := use && i < s.cov.len && s.cov[i]
		if capped {
			if !asked {
				asked = true
				if prec {
					plan = s.sfp_plan_of(h)
				} else {
					out = s.sfilt_out(h)
				}
			}
			if out || (prec && !plan.reads(i)) {
				continue
			}
		}
		s.note_read(capped)
		l := s.levels[i]
		rec := l.doc_find_f(key, kd, h, !(capped && prec && !plan.all))
		if rec >= 0 {
			return i, rec
		}
		if l.ndd > 0 && l.doc_dead_h(key, kd, h) {
			return -1, -1
		}
	}
	return -1, -1
}

fn (s &ColdStack) doc_has(key string) bool {
	i, _ := s.doc_lookup_w(key, s.levels.len, false)
	return i >= 0
}

fn (s &ColdStack) doc_root(key string) ?[]u8 {
	i, rec := s.doc_lookup_w(key, s.levels.len, false)
	if i < 0 {
		return none
	}
	if rec == raw_key_rec {
		return s.levels[i].raw.roots[key] or { return none }
	}
	return s.levels[i].doc_root_at(rec)
}

// doc_root_blob answers `key`'s root and blob flag from ONE lookup (the
// full checkpoint's encode asked doc_root and doc_blob separately — two
// walks of the stack per live doc; cx-platform-store#17).
fn (s &ColdStack) doc_root_blob(key string) ?([]u8, bool) {
	i, rec := s.doc_lookup_w(key, s.levels.len, false)
	if i < 0 {
		return none
	}
	if rec == raw_key_rec {
		r := s.levels[i].raw
		return r.roots[key] or { return none }, key in r.blobs
	}
	return s.levels[i].doc_root_at(rec), s.levels[i].doc_blob_at(rec)
}

// doc_blob answers (live, blob) for `key`.
fn (s &ColdStack) doc_blob(key string) (bool, bool) {
	i, rec := s.doc_lookup_w(key, s.levels.len, false)
	if i < 0 {
		return false, false
	}
	if rec == raw_key_rec {
		return true, key in s.levels[i].raw.blobs
	}
	return true, s.levels[i].doc_blob_at(rec)
}

// doc_home answers whether level `at` holds `key`'s position: no level
// above it re-adds or removes the key (an override above keeps it).
// doc_home_over — doc_home, and whether a level above `at` holds a newer record of `key` (an
// overwrite: a ref advanced, a replace). The record at `at` holds the key's root only when none
// does (the column cache's visit reads a document at its record; cx-platform-store#171).
fn (s &ColdStack) doc_home_over(key string, at int) (bool, bool) {
	kd := cxstore.address_digest(key) or { []u8{} }
	h := cold_key_hash(key, kd)
	mut over := false
	for u := s.levels.len - 1; u > at; u-- {
		l := s.levels[u]
		rec := l.doc_find_at(key, kd, h)
		if rec >= 0 {
			if l.doc_new_at(rec) {
				return false, over
			}
			over = true
			continue
		}
		if l.ndd > 0 && l.doc_dead(key) {
			return false, over
		}
	}
	return true, over
}

fn (s &ColdStack) doc_home(key string, at int) bool {
	kd := cxstore.address_digest(key) or { []u8{} }
	h := cold_key_hash(key, kd)
	for u := s.levels.len - 1; u > at; u-- {
		l := s.levels[u]
		rec := l.doc_find_at(key, kd, h)
		if rec >= 0 {
			if l.doc_new_at(rec) {
				return false
			}
			continue
		}
		if l.ndd > 0 && l.doc_dead(key) {
			return false
		}
	}
	return true
}

// doc_pos answers doc_keys' order as (level << 32 | order index) per live
// doc, without keeping the keys: a positional read decodes one key, not the
// whole order (store.md §6.5a, cx-platform-store#43). One level is its own
// order table and needs none.
fn (mut s ColdStack) doc_pos() []u64 {
	if s.pos_ok {
		return s.pos
	}
	mut out := []u64{cap: s.ndocs}
	for i, l0 in s.levels {
		// the level's records in order through a scan view (M1 (C))
		l := l0.scan_view()
		for j in 0 .. l.ndo {
			if i == s.levels.len - 1 || s.doc_home(l.doc_key_at(l.doc_order_rec(j)), i) {
				out << (u64(i) << 32) | u64(j)
			}
		}
		l.walk_end(l0)
	}
	s.pos = out
	s.pos_ok = true
	return out
}

// cold_pos_reach — how far from either end of the order a positional read
// walks instead of building the position table (store_root_keys_at)
const cold_pos_reach = 4096

// doc_pos_ends answers doc_pos()[p] for each of `pos` by walking the order
// from its nearer end — one walk from the start, one from the end — without
// building the table (cx-platform-store#59, #60: every refs checkpoint
// installs a new stack and moves the order epoch, and the next write's index
// follows read the order's two ends and the tail past their fold; building
// the table for that visited every cold document, ~330 ms at 1,000,000 under
// the op-lock). None when a position lies `reach` or more from both ends, or
// a walk visits more than 2 x `reach` records (documents an upper level
// deleted or re-added are passed over).
//
// The top level is walked whole, beyond the reach (cx-platform-store#57):
// every record of the top level is a live document at its own place — no
// level above re-adds or removes it — so a step through it reads no other
// level, and the reach counts from the top level's first record down. A
// put-docs batch a checkpoint has just frozen IS the top level: the index
// follows of a 10,000-document batch read the position before it (the text
// index's witness, a range index's prefix check) and every position in it
// (the tail folds), 10,000 and more from the end, and each batch built the
// table over every cold document — 1,143 of the serving thread's 13,441
// samples through the 1,000,000-document load (box-p-swg3w, store 691c668).
fn (s &ColdStack) doc_pos_ends(pos []int, reach int) ?[]u64 {
	n := s.ndocs
	top := s.levels.len - 1
	topn := if top >= 0 { s.levels[top].ndo } else { 0 }
	mut front := -1 // the deepest position read from the start
	mut back := -1 // the deepest offset read from the end
	for p in pos {
		if p < 0 || p >= n {
			return none
		}
		if p < reach {
			if p > front {
				front = p
			}
		} else if n - 1 - p < reach + topn {
			if n - 1 - p > back {
				back = n - 1 - p
			}
		} else {
			return none
		}
	}
	mut head := []u64{cap: front + 1}
	if front >= 0 {
		mut seen := 0
		walk: for i, l in s.levels {
			for j in 0 .. l.ndo {
				seen++
				if seen > 2 * reach {
					return none
				}
				if i == top || s.doc_home(l.doc_key_at(l.doc_order_rec(j)), i) {
					head << (u64(i) << 32) | u64(j)
					if head.len > front {
						break walk
					}
				}
			}
		}
		if head.len <= front {
			return none
		}
	}
	mut tail := []u64{cap: back + 1} // tail[k]: the entry k from the end
	if back >= 0 {
		mut seen := 0
		walk2: for i := top; i >= 0; i-- {
			l := s.levels[i]
			for j := l.ndo - 1; j >= 0; j-- {
				if i != top {
					seen++
					if seen > 2 * reach {
						return none
					}
				}
				if i == top || s.doc_home(l.doc_key_at(l.doc_order_rec(j)), i) {
					tail << (u64(i) << 32) | u64(j)
					if tail.len > back {
						break walk2
					}
				}
			}
		}
		if tail.len <= back {
			return none
		}
	}
	mut out := []u64{cap: pos.len}
	for p in pos {
		out << if p < reach { head[p] } else { tail[n - 1 - p] }
	}
	return out
}

// doc_keys answers every live cold doc key in order.
fn (s &ColdStack) doc_keys() []string {
	mut out := []string{cap: s.ndocs}
	for i, l0 in s.levels {
		l := l0.scan_view()
		for j in 0 .. l.ndo {
			k := l.doc_key_at(l.doc_order_rec(j))
			if i == s.levels.len - 1 || s.doc_home(k, i) {
				out << k
			}
		}
		l.walk_end(l0)
	}
	return out
}

fn (s &ColdStack) alias_lookup(name string, below int) (int, int) {
	return s.alias_lookup_w(name, below, true)
}

fn (s &ColdStack) alias_lookup_w(name string, below int, want bool) (int, int) {
	cold_walk_count()
	h := cold_name_hash(name)
	use := s.sfilt != unsafe { nil } && !s.sfilt_off
	prec := use && s.sfilt.pt != unsafe { nil }
	mut asked := false
	mut out := false
	mut plan := PrecPlan{}
	for i := below - 1; i >= 0; i-- {
		capped := use && i < s.cov.len && s.cov[i]
		if capped {
			if !asked {
				asked = true
				if prec {
					plan = s.sfp_plan_of(h)
				} else {
					out = s.sfilt_out(h)
				}
			}
			if out || (prec && !plan.reads(i)) {
				continue
			}
		}
		s.note_read(capped)
		l := s.levels[i]
		if l.raw != unsafe { nil } {
			r := l.raw
			if name in r.avals {
				return i, if want { r.arec(name) } else { raw_key_rec }
			}
			if name in r.adead {
				return -1, -1
			}
			continue
		}
		rec := l.alias_find_f(name, h, !(capped && prec && !plan.all))
		if rec >= 0 {
			return i, rec
		}
		if l.nda > 0 && l.alias_dead_h(name, h) {
			return -1, -1
		}
	}
	return -1, -1
}

// alias_maybe answers false only when every level's filter rules `name` out:
// no level's records are read (a probe reads one filter block a level)
fn (s &ColdStack) alias_maybe(name string) bool {
	h := cold_name_hash(name)
	if g_kidx_count {
		stdatomic.add_u64(&g_amaybe_calls, 1)
	}
	if cold_c5sf_on() {
		return s.alias_maybe_sf(name, h)
	}
	for l in s.levels {
		if g_kidx_count {
			stdatomic.add_u64(&g_amaybe_probes, 1)
		}
		if l.filter_has(l.afo, h) {
			return true
		}
	}
	return false
}

fn (s &ColdStack) alias_has(name string) bool {
	i, _ := s.alias_lookup_w(name, s.levels.len, false)
	return i >= 0
}

fn (s &ColdStack) alias_value(name string) ?string {
	i, rec := s.alias_lookup_w(name, s.levels.len, false)
	if i < 0 {
		return none
	}
	if rec == raw_key_rec {
		return s.levels[i].raw.avals[name] or { return none }
	}
	return s.levels[i].alias_value_at(rec)
}

fn (s &ColdStack) alias_home(name string, at int) bool {
	h := cold_name_hash(name)
	for u := s.levels.len - 1; u > at; u-- {
		l := s.levels[u]
		rec := l.alias_find_at(name, h)
		if rec >= 0 {
			if l.alias_new_at(rec) {
				return false
			}
			continue
		}
		if l.nda > 0 && l.alias_dead(name) {
			return false
		}
	}
	return true
}

fn (s &ColdStack) alias_names() []string {
	mut out := []string{cap: s.nalias}
	for i, l0 in s.levels {
		l := l0.scan_view()
		for j in 0 .. l.nao {
			n := l.alias_name_at(l.alias_order_rec(j))
			if i == s.levels.len - 1 || s.alias_home(n, i) {
				out << n
			}
		}
		l.walk_end(l0)
	}
	return out
}

// alias_prefixed answers every live cold alias whose name starts with
// `prefix` as [name, value] pairs — a range of each level's sorted index,
// top-down, the first mention of a name deciding it.
fn (s &ColdStack) alias_prefixed(prefix string) [][]string {
	mut out := [][]string{}
	mut seen := map[string]bool{}
	for u := s.levels.len - 1; u >= 0; u-- {
		l := s.levels[u]
		mut i := l.alias_lower(prefix)
		for i < l.nalias {
			rec := l.alias_sorted_rec(i)
			n := l.alias_name_at(rec)
			if !n.starts_with(prefix) {
				break
			}
			if n !in seen {
				seen[n] = true
				out << [n, l.alias_value_at(rec)]
			}
			i++
		}
		if u > 0 {
			mut j := l.dead_alias_lower(prefix)
			for j < l.nda {
				n := l.dead_alias_at(j)
				if !n.starts_with(prefix) {
					break
				}
				seen[n] = true
				j++
			}
		}
	}
	return out
}

fn (s &ColdStack) erased() ![][]string {
	return s.levels[s.levels.len - 1].erased()
}

// cold_merge_top merges the stack's two top levels into one image: what
// the pair holds over the levels below it (records, their positions, the
// removals of lower refs), the erased set and live counts of the upper. Two
// CXREFS05 levels merge by bytes (cold_merge_join, store_refs_merge.v); a pair
// with an older level through its records.
fn cold_merge_top(s &ColdStack) ![]u8 {
	k := s.levels.len - 1
	if s.levels[k - 1].v5 && s.levels[k].v5 {
		return cold_merge_join(s)
	}
	return cold_merge_records(s)
}

// cold_merge_top_to is cold_merge_top written into an open ColdSpill
// (cx-platform-store#17): the byte merge streams to the file; an older pair's
// record merge is written whole. The image's name is sp.sum.
fn cold_merge_top_to(s &ColdStack, mut sp ColdSpill) ! {
	k := s.levels.len - 1
	if s.levels[k - 1].v5 && s.levels[k].v5 {
		cold_merge_join_to(s, mut sp)!
		return
	}
	img := cold_merge_records(s)!
	sp.write(img)!
	sp.sum = '${u32(cold_u32(img, img.len - 4)):08x}'
}

// cold_merge_dead — the docs and aliases the pair's levels remove that a level
// below the pair still holds
fn cold_merge_dead(s &ColdStack) ([]string, []string) {
	k := s.levels.len - 1
	a := s.levels[k - 1]
	b := s.levels[k]
	mut dead_docs := []string{}
	mut dseen := map[string]bool{}
	for l in [a, b] {
		for i in 0 .. l.ndd {
			key := l.dead_doc_at(i)
			if key in dseen {
				continue
			}
			dseen[key] = true
			li, _ := s.doc_lookup(key, k - 1)
			if li >= 0 {
				dead_docs << key
			}
		}
	}
	mut dead_alias := []string{}
	mut aseen := map[string]bool{}
	for l in [a, b] {
		for i in 0 .. l.nda {
			n := l.dead_alias_at(i)
			if n in aseen {
				continue
			}
			aseen[n] = true
			li, _ := s.alias_lookup(n, k - 1)
			if li >= 0 {
				dead_alias << n
			}
		}
	}
	return dead_docs, dead_alias
}

// cold_merge_records merges the two top levels record by record: each key as
// text, looked up in the other level, the indexes sorted again
fn cold_merge_records(s &ColdStack) ![]u8 {
	k := s.levels.len - 1
	a0 := s.levels[k - 1]
	// the upper level read in order through a scan view (M1 (C)); the lower
	// one answers point lookups
	a := a0.scan_view()
	defer {
		a.walk_end(a0)
	}
	b := s.levels[k]
	mut docs := []ColdDoc{}
	for j in 0 .. a.ndo {
		rec := a.doc_order_rec(j)
		key := a.doc_key_at(rec)
		brec := b.doc_find(key)
		if brec >= 0 {
			if b.doc_new_at(brec) {
				continue // removed and re-added above: the upper position
			}
			docs << ColdDoc{
				key:  key
				root: b.doc_root_at(brec)
				blob: b.doc_blob_at(brec)
				over: false
				kd:   b.doc_kd_at(brec)
			}
			continue
		}
		if b.ndd > 0 && b.doc_dead(key) {
			continue
		}
		docs << ColdDoc{
				key:  key
				root: a.doc_root_at(rec)
				blob: a.doc_blob_at(rec)
				over: false
				kd:   a.doc_kd_at(rec)
			}
	}
	for j in 0 .. b.ndo {
		rec := b.doc_order_rec(j)
		docs << ColdDoc{
				key:  b.doc_key_at(rec)
				root: b.doc_root_at(rec)
				blob: b.doc_blob_at(rec)
				over: false
				kd:   b.doc_kd_at(rec)
			}
	}
	for i in 0 .. a.ndocs {
		rec := a.doc_sorted_rec(i)
		if a.doc_new_at(rec) {
			continue
		}
		key := a.doc_key_at(rec)
		brec := b.doc_find(key)
		if brec >= 0 {
			if !b.doc_new_at(brec) {
				docs << ColdDoc{
				key:  key
				root: b.doc_root_at(brec)
				blob: b.doc_blob_at(brec)
				over: true
				kd:   b.doc_kd_at(brec)
			}
			}
			continue
		}
		if b.ndd > 0 && b.doc_dead(key) {
			continue
		}
		docs << ColdDoc{
				key:  key
				root: a.doc_root_at(rec)
				blob: a.doc_blob_at(rec)
				over: true
				kd:   a.doc_kd_at(rec)
			}
	}
	for i in 0 .. b.ndocs {
		rec := b.doc_sorted_rec(i)
		if b.doc_new_at(rec) {
			continue
		}
		key := b.doc_key_at(rec)
		if a.doc_find(key) >= 0 {
			continue // merged with a's record above
		}
		docs << ColdDoc{
				key:  key
				root: b.doc_root_at(rec)
				blob: b.doc_blob_at(rec)
				over: true
				kd:   b.doc_kd_at(rec)
			}
	}
	mut als := []ColdAlias{}
	for j in 0 .. a.nao {
		rec := a.alias_order_rec(j)
		n := a.alias_name_at(rec)
		brec := b.alias_find(n)
		if brec >= 0 {
			if b.alias_new_at(brec) {
				continue
			}
			als << ColdAlias{
				name:  n
				value: b.alias_value_at(brec)
				over:  false
				vd:    b.alias_vd_at(brec)
			}
			continue
		}
		if b.nda > 0 && b.alias_dead(n) {
			continue
		}
		als << ColdAlias{
				name:  n
				value: a.alias_value_at(rec)
				over:  false
				vd:    a.alias_vd_at(rec)
			}
	}
	for j in 0 .. b.nao {
		rec := b.alias_order_rec(j)
		als << ColdAlias{
				name:  b.alias_name_at(rec)
				value: b.alias_value_at(rec)
				over:  false
				vd:    b.alias_vd_at(rec)
			}
	}
	for i in 0 .. a.nalias {
		rec := a.alias_sorted_rec(i)
		if a.alias_new_at(rec) {
			continue
		}
		n := a.alias_name_at(rec)
		brec := b.alias_find(n)
		if brec >= 0 {
			if !b.alias_new_at(brec) {
				als << ColdAlias{
				name:  n
				value: b.alias_value_at(brec)
				over:  true
				vd:    b.alias_vd_at(brec)
			}
			}
			continue
		}
		if b.nda > 0 && b.alias_dead(n) {
			continue
		}
		als << ColdAlias{
				name:  n
				value: a.alias_value_at(rec)
				over:  true
				vd:    a.alias_vd_at(rec)
			}
	}
	for i in 0 .. b.nalias {
		rec := b.alias_sorted_rec(i)
		if b.alias_new_at(rec) {
			continue
		}
		n := b.alias_name_at(rec)
		if a.alias_find(n) >= 0 {
			continue
		}
		als << ColdAlias{
				name:  n
				value: b.alias_value_at(rec)
				over:  true
				vd:    b.alias_vd_at(rec)
			}
	}
	dead_docs, dead_alias := cold_merge_dead(s)
	erased := b.erased()!
	return cold_refs_encode_level(docs, als, erased, dead_docs, dead_alias, b.live_d, b.live_a)
}
