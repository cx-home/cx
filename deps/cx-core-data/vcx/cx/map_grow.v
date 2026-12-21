module cx

import sync.stdatomic

// map_grow.v — amortized insertion into a persistent map (cx-private#1820 §2,
// gap-267).
//
// A map value is immutable to the program, so `[$map:put $m k v]` answers a
// NEW map and leaves `$m` as it was. Copying `$m` — and, for a wide map,
// rebuilding both lookup indexes from every entry (mk_map_node) — on each
// insertion made n insertions O(n²): a one-pass hash map (two-sum, a memo, a
// graph colouring) was quadratic. A wide map built here instead SHARES a
// growth buffer with the map it was grown from, as an array built by
// `[$array:append]` does (cx-core-code stdlib_array.v):
//
//   MapGrow.entries  a buffer whose length is its capacity; slots below `hw`
//                    hold the entries of some map value, the rest are free.
//   MapGrow.hw       the high-water mark, claimed by compare-and-swap.
//   MapGrow.image / .kind
//                    open-addressing tables (slot → entry position + 1, 0 =
//                    empty) over the buffer's image keys and kind-qualified
//                    keys — the two identities MapIndexes.by_image / by_kind
//                    answer, FIRST position winning in both. A table hit is
//                    confirmed against the ENTRY's own key (grow_image_eq /
//                    grow_qkey_eq), not a stored copy of its key strings:
//                    keeping both strings per slot cost ~64 B a member, a
//                    third of a grown set's live size (cx-core-code#133).
//   MapGrow.img_from the image table is built only once the buffer stops
//                    being ONE-KIND (cx-core-code#133): while every entry so
//                    far has the key kind of the first, is not compound and
//                    the buffer is plain, an entry's image key is its
//                    kind-qualified key minus the kind, so an image probe is a
//                    kind-table probe under `one_type` — a set of ints or of
//                    strings never pays a second table (4 B a slot, two slots
//                    or more a member). `img_from` is the first position that
//                    broke the shape (the image table covers every position
//                    from then on), or img_none while none has; a lookup
//                    through a value of length <= img_from derives.
//
// A grown map's entries are the slice `entries[..len]` and its `idx` is a
// MapIndexes whose `grow` names the buffer (by_image / by_kind stay empty).
// Appending an ABSENT key to a value of length n whose entries ARE the first n
// slots claims slot n by moving hw from n to n+1; the winner writes slot n,
// its two keys and its table slots, then publishes the slice of n+1. The value
// grown from is untouched: its slice still ends at n, and a lookup through it
// ignores every table hit at a position >= its own length. A second insertion
// into the same value finds hw != n, loses the claim and copies into a fresh
// buffer — so no insertion observes or clobbers another's entry.
//
// ONE WRITER, MANY READERS. Only the value of the latest length can claim, and
// it exists only once its own claim has published, so the claims into one
// buffer are serialized by construction; readers (any value sharing the
// buffer, in any par_eval worker) only ever read slots below their own
// length, all written before that length was published. Table slots are
// stored and loaded atomically; the tables are sized at creation for the whole
// buffer (load factor <= 1/2) and never resized, so a probe always ends at an
// empty slot. A full buffer copies: amortized O(1) per insertion.
//
// Insertion order, nodes_equal, canonical bytes and iteration all read
// `entries` (the slice), never this structure — it is a lookup cache and an
// allocation strategy, not representation (runtime_representation.md §2).
@[heap]
pub struct MapGrow {
mut:
	entries []MapEntry
	image   []u32
	kind    []u32
	mask    int
	hw      &stdatomic.AtomicVal[u64] = unsafe { nil }
	// set_shaped — every entry written to this buffer is a set member (bound
	// to `true`, no declaration): what cx-stdlib/set's union may share as its
	// own answer. Cleared (never set again) when any other entry is written.
	set_shaped bool
	// plain — every kind-qualified key written to this buffer is distinct and
	// every key is stored in its normalized image: the entries are exactly
	// what a rebuild through (kind, normalized image) would give, so map:merge
	// may take a prefix of the buffer as its accumulator. Cleared (never set
	// again) by a duplicate or a non-normalized key.
	plain bool
	// one_type / img_from — the one-kind shape and where it ended (the file
	// comment). img_from is stored and loaded atomically; `image` is empty
	// until it is set.
	one_type ScalarType
	img_from u32 = img_none
	// keyed / ikeys — the INT SET STORE (cx-core-code#133). A buffer built
	// for a set whose every member is a plain int keeps only the members'
	// ints: `ikeys` (8 B a member) in place of `entries` (a 56 B entry each,
	// every one bound to true), and `kind` indexes ikeys by int_hash. Its
	// `entries` stays empty, `image` is never built, and a value grown from
	// it carries `es` of its length with no data — MapNode.entries() builds
	// the entries on the first generic read and keeps them. Only an int set
	// member is ever appended to a keyed buffer; any other entry copies the
	// value into an ordinary buffer (map_append_absent_q).
	keyed bool
	ikeys []i64
	// chunked / chunks / kcap — the KEY-ONLY SET STORE for a one-kind set of
	// any plain key kind but int (map_chunk_store.v, cx-core-code#133):
	// members as 32 B KeyOnly in fixed chunks behind `chunks` (kcap slots),
	// `kind` indexing them by the hash of their kind-qualified key; `entries`
	// stays empty and a value's `es` carries its length with no data.
	chunked bool
	chunks  []&KeyChunk
	kcap    int
	// valued / vchunks — a VALUED chunked store (cx-core-code#461): the
	// members' values in ValChunks beside their KeyChunks, for a wide plain
	// one-kind map whose values are not all `true` (map_chunk_store.v).
	// set_shaped is false for it; every set fast path reads `valued`.
	valued  bool
	vchunks []&ValChunk
	// rlog — the buffer's REPLACE LOG (cx-core-code#411), nil until a put
	// first replaces a present key of one of its values; published once by
	// compare-and-swap (map_grow_rlog) and never replaced.
	rlog &MapRlog = unsafe { nil }
}

// MapRlog — a grown buffer's replace log (cx-core-code#411). A put of a key
// already in a wide plain map used to answer a whole copy of the map's
// entries with one slot changed (map_replace_present), so a fold of n
// replacing puts allocated n² entries — 146.6 G instructions for 12,000 puts
// against 0.65 G for 12,000 new keys. It now appends ONE record (position,
// new entry) to this log, claimed as an appended key claims its slot: by
// compare-and-swap of the log's high-water mark `hw`, one writer at a time.
//
// A value of the buffer is (len, rlen): its entries are the buffer's first
// `len` slots overlaid, in order, by the log's first `rlen` records. A
// logged value carries len as es.len and len + rlen as es.cap, `es` with no
// data until entries() builds it (as the keyed and chunked stores do), and
// `idx` = the log's own index `ix` (MapIndexes.rlog set). Only the value of
// rlen == hw can claim record rlen, so the records are one linear history,
// and every record below a value's rlen was written by a value it descends
// from — at a position below its own len. A put from an older value loses the
// claim and copies as before. Slots and records below a value's own lengths
// are never written again, so a reader in another thread takes no lock.
//
// `last[p]` is the newest record at position p (index + 1, 0 = none), and a
// record's `prev` the one before it at the same position: the value at p
// through a value of rlen r is the first record of that chain below r, else
// slot p (MapRlog.entry). A full log (rlen == recs.len, half the length of
// the map that made it) is folded into a fresh buffer, so a put stays
// amortized O(1).
@[heap]
pub struct MapRlog {
mut:
	recs []MapRrec
	last []u32
	hw   &stdatomic.AtomicVal[u64] = unsafe { nil }
	ix   &MapIndexes = unsafe { nil }
}

struct MapRrec {
	at   u32
	prev u32
	e    MapEntry
}

// map_rlog_min — the fewest records a log is made with.
const map_rlog_min = 32

// entry answers position p of the value of the buffer `g` whose log length is
// `rlen`.
fn (rl &MapRlog) entry(g &MapGrow, p int, rlen int) MapEntry {
	mut j := int(C.atomic_load_u32(unsafe { &rl.last[p] }))
	for j > rlen {
		j = int(rl.recs[j - 1].prev)
	}
	if j > 0 {
		return rl.recs[j - 1].e
	}
	return g.entries[p]
}

// map_grow_rlog answers buffer g's replace log, making it (sized for a map of
// `len` entries) when it has none.
fn map_grow_rlog(mut g MapGrow, len int) &MapRlog {
	cur := C.atomic_load_ptr(unsafe { &g.rlog })
	if cur != unsafe { nil } {
		return unsafe { &MapRlog(cur) }
	}
	mut n := len / 2
	if n < map_rlog_min {
		n = map_rlog_min
	}
	mut rl := &MapRlog{
		recs: []MapRrec{len: n}
		last: []u32{len: g.entries.len}
		hw:   stdatomic.new_atomic[u64](u64(0))
	}
	rl.ix = &MapIndexes{
		grow: g
		rlog: rl
	}
	mut expected := unsafe { nil }
	gc_store_barrier(unsafe { &g.rlog })
	if C.atomic_compare_exchange_strong_ptr(unsafe { &g.rlog }, &expected, isize(voidptr(rl))) {
		gc_store_barrier(unsafe { &g.rlog })
		return rl
	}
	return unsafe { &MapRlog(C.atomic_load_ptr(&g.rlog)) }
}

// map_rlog_len answers the log length of a LOGGED map (its idx carries the
// buffer's log and es.cap exceeds es.len), else 0.
@[inline]
fn map_rlog_len(m &MapNode) int {
	if isnil(m.idx) || isnil(m.idx.rlog) {
		return 0
	}
	return m.es.cap - m.es.len
}

// map_rlog_view builds the entries of the value (len, rlen) of the log's
// buffer, in an array of capacity `cap` (at least len).
fn map_rlog_view(rl &MapRlog, len int, rlen int, cap int) []MapEntry {
	g := rl.ix.grow
	mut out := []MapEntry{cap: cap}
	out << g.entries[..len]
	for j in 0 .. rlen {
		r := rl.recs[j]
		out[int(r.at)] = r.e
	}
	return out
}

// map_rlog_entries is MapNode.entries() for a logged value: built once and
// kept on the node (compare-and-swap of the data pointer, as
// map_keyed_entries publishes). Its capacity is es.cap, so the published
// array is never shorter than the node says.
fn map_rlog_entries(m &MapNode) []MapEntry {
	len := m.es.len
	out := map_rlog_view(m.idx.rlog, len, m.es.cap - len, m.es.cap)
	mut expected := unsafe { nil }
	gc_store_barrier(unsafe { &m.es.data })
	if C.atomic_compare_exchange_strong_ptr(unsafe { &m.es.data }, &expected, isize(out.data)) {
		gc_store_barrier(unsafe { &m.es.data })
		return m.es
	}
	return m.es
}

// map_rlog_publish answers the logged value (len, rlen) of the log's buffer.
fn map_rlog_publish(rl &MapRlog, len int, rlen int, flags u16) Node {
	m := MapNode{
		es:  unsafe {
			array{
				data:         nil
				len:          len
				cap:          len + rlen
				element_size: int(sizeof(MapEntry))
			}
		}
		idx: rl.ix
	}
	return Node{
		nkind: .map_node
		flags: flags
		u:     NodePayload{
			p_map_node: &m
		}
	}
}

// map_logged_entry_at answers entry `p` of map `n` when `n` is a logged value
// of a grown buffer (cx-core-code#411) — read off the log without building
// the map's entry list — else none (read entries()).
pub fn map_logged_entry_at(n Node, p int) ?MapEntry {
	if n.nkind != .map_node || n.flags & node_flag_shaped != 0 {
		return none
	}
	m := n.map_raw()
	rlen := map_rlog_len(m)
	if rlen <= 0 || p < 0 || p >= m.es.len {
		return none
	}
	if unsafe { m.es.data != nil } {
		return m.es[p]
	}
	return m.idx.rlog.entry(m.idx.grow, p, rlen)
}

// map_is_logged reports whether map `n` is a logged value of a grown buffer
// (cx-core-code#411): its entries are read through map_logged_entry_at, or
// built by entries() on the first generic read.
pub fn map_is_logged(n Node) bool {
	if n.nkind != .map_node || n.flags & node_flag_shaped != 0 {
		return false
	}
	return map_rlog_len(n.map_raw()) > 0
}

// img_none — no position has broken the buffer's one-kind shape yet.
const img_none = u32(0xffffffff)

// map_grow_factor_num / _den — a full buffer is copied into one of
// (len + 1) * num / den slots. 3/2, not 2: a grown map's entries are 72 B
// each and the slack is live (cx-core-code#133); the extra copies a smaller
// factor costs are still amortized O(1) per insertion.
const map_grow_factor_num = 3
const map_grow_factor_den = 2

// map_keyed_factor — a full keyed buffer doubles: a slot is 8 B, so the
// slack is cheap, and every copy holds the old buffer and the new one live at
// once — fewer copies is the smaller peak.
const map_keyed_factor = 2

// map_grow_min_cap — a grown buffer holds at least twice the index threshold,
// so the first growth past the threshold does not copy again at once.
const map_grow_min_cap = 2 * map_index_threshold

@[inline]
fn map_grow_hash(s string) u64 {
	// FNV-1a, 64-bit.
	mut h := u64(0xcbf29ce484222325)
	for i in 0 .. s.len {
		h ^= u64(unsafe { s.str[i] })
		h *= u64(0x100000001b3)
	}
	return h
}

@[inline]
fn map_entry_is_set_member(e MapEntry) bool {
	if e.decl_kind() != '' || !e.value.is_scalar_node() {
		return false
	}
	sv := e.value.scalar_value()
	return sv.is_bool() && sv.bool_value()
}

// grow_image_eq reports whether entry `e`'s image key (e.key_str()) is `k`,
// without formatting it for a string or int key (key_image_is). A compound
// key's image is its canonical text, compared as stored.
@[inline]
fn grow_image_eq(e MapEntry, k string) bool {
	if e.is_compound() {
		return e.key_str() == k
	}
	return e.key_image_is(k)
}

// grow_qkey_eq reports whether entry `e`'s kind-qualified key
// (map_index_key(e)) is `qk`. While the buffer is `plain` every key in it is
// stored in its normalized image, so its qualified key is exactly
// kind + NUL + image and the image compares without formatting; otherwise
// the key is built and compared.
@[inline]
fn grow_qkey_eq(e MapEntry, qk string, plain bool) bool {
	if plain && !e.is_compound() {
		kind := scalar_type_name(e.key_type)
		if qk.len <= kind.len || qk[kind.len] != 0 || !qk.starts_with(kind) {
			return false
		}
		return e.key_image_is(qk.substr_unsafe(kind.len + 1, qk.len))
	}
	return map_index_key(e) == qk
}

// key_eq reports whether entry `p`'s key (image when `by_kind` is false,
// kind-qualified otherwise) is `key`.
@[inline]
fn (g &MapGrow) key_eq(p int, key string, by_kind bool) bool {
	if g.keyed {
		v := keyed_probe_int(key, by_kind) or { return false }
		return g.ikeys[p] == v
	}
	if g.chunked {
		mut img := key
		if by_kind {
			kname := scalar_type_name(g.one_type)
			if key.len <= kname.len || key[kname.len] != 0 || !key.starts_with(kname) {
				return false
			}
			img = key.substr_unsafe(kname.len + 1, key.len)
		}
		return key_only_image(g.kat(p)) == img
	}
	if by_kind {
		return grow_qkey_eq(g.entries[p], key, g.plain)
	}
	return grow_image_eq(g.entries[p], key)
}

// find answers the position of the first entry below `len` whose key (image
// when `by_kind` is false, kind-qualified otherwise) is `key`.
fn (g &MapGrow) find(key string, len int, by_kind bool) ?int {
	if g.keyed {
		v := keyed_probe_int(key, by_kind) or { return none }
		return g.find_int(v, len)
	}
	if g.chunked {
		return g.find_chunked(key, len, by_kind)
	}
	if !by_kind && u64(len) <= u64(C.atomic_load_u32(unsafe { &g.img_from })) {
		return g.find_image_one_kind(key, len)
	}
	tab := if by_kind { g.kind } else { g.image }
	mut i := int(map_grow_hash(key) & u64(g.mask))
	for {
		v := C.atomic_load_u32(unsafe { &tab[i] })
		if v == 0 {
			return none
		}
		p := int(v) - 1
		if p < len && g.key_eq(p, key, by_kind) {
			return p
		}
		i = (i + 1) & g.mask
	}
	return none
}

// find_image_one_kind answers an image probe through the kind table, for a
// value whose entries are all one-kind (len <= img_from): the qualified key
// of an entry whose image is `key` is one_type's name, NUL and `key`, so the
// probe hashes that without building it, and a hit is confirmed against the
// entry's own image (key_image_is — the comparison grow_image_eq makes). The
// buffer is plain below img_from, so a qualified key is held by one entry
// only, the first.
fn (g &MapGrow) find_image_one_kind(key string, len int) ?int {
	kname := scalar_type_name(g.one_type)
	mut h := u64(0xcbf29ce484222325)
	for j in 0 .. kname.len {
		h ^= u64(unsafe { kname.str[j] })
		h *= u64(0x100000001b3)
	}
	h *= u64(0x100000001b3) // the NUL byte
	for j in 0 .. key.len {
		h ^= u64(unsafe { key.str[j] })
		h *= u64(0x100000001b3)
	}
	mut i := int(h & u64(g.mask))
	for {
		v := C.atomic_load_u32(unsafe { &g.kind[i] })
		if v == 0 {
			return none
		}
		p := int(v) - 1
		if p < len && g.entries[p].key_image_is(key) {
			return p
		}
		i = (i + 1) & g.mask
	}
	return none
}

// index_slot records position `p` under `key` unless an earlier position
// already holds that key (first position wins). Writer only.
// It answers false when the key was already recorded.
fn (mut g MapGrow) index_slot(key string, p int, by_kind bool) bool {
	mut tab := if by_kind { g.kind } else { g.image }
	mut i := int(map_grow_hash(key) & u64(g.mask))
	for {
		v := C.atomic_load_u32(unsafe { &tab[i] })
		if v == 0 {
			C.atomic_store_u32(unsafe { &tab[i] }, u32(p + 1))
			return true
		}
		if g.key_eq(int(v) - 1, key, by_kind) {
			return false
		}
		i = (i + 1) & g.mask
	}
	return false
}

// index_entry records entry `p` (already in the buffer) in both tables and
// keeps the buffer's two shape flags. Writer only. Its two keys are built
// here and dropped: the tables confirm a hit against the entry itself.
fn (mut g MapGrow) index_entry(p int) {
	g.index_entry_q(p, map_index_key(g.entries[p]))
}

// index_entry_q is index_entry with entry p's kind-qualified key already
// built (`qk` == map_index_key(entry p)). Plain-ness is read off the entry
// without formatting its image (grow_qkey_eq's comparison), and the image key
// is built only for a buffer that keeps an image table.
fn (mut g MapGrow) index_entry_q(p int, qk string) {
	e := g.entries[p]
	fresh := g.index_slot(qk, p, true)
	if g.plain {
		if !fresh || e.is_compound() || !grow_qkey_eq(e, qk, true) {
			g.plain = false
		}
	}
	if g.img_from != img_none {
		g.index_slot(e.key_str(), p, false)
	} else if !g.plain || e.is_compound() || e.key_type != g.one_type {
		// the one-kind shape ends at p: build the image table over 0..p, then
		// publish img_from (a value of length <= p still derives).
		g.image = []u32{len: g.mask + 1}
		for q in 0 .. p + 1 {
			g.index_slot(g.entries[q].key_str(), q, false)
		}
		C.atomic_store_u32(unsafe { &g.img_from }, u32(p))
	}
	if g.set_shaped && !map_entry_is_set_member(g.entries[p]) {
		g.set_shaped = false
	}
}

// map_grow_new builds a buffer of capacity `cap` holding `entries` and then
// `more` (map_append_absent's one new entry: built straight into the buffer,
// not into an intermediate copy the size of the map — cx-core-code#133).
fn map_grow_new(entries []MapEntry, more []MapEntry, cap_in int) &MapGrow {
	n := entries.len + more.len
	mut buf := []MapEntry{cap: map_grow_cap(n, cap_in)}
	buf << entries
	buf << more
	return map_grow_adopt(mut buf, n)
}

// map_grow_cap is the capacity a buffer for `n` entries asked `cap_in` takes.
fn map_grow_cap(n int, cap_in int) int {
	mut cap := cap_in
	if cap < map_grow_min_cap {
		cap = map_grow_min_cap
	}
	if cap < n {
		cap = n
	}
	return cap
}

// map_grow_adopt makes the buffer of `buf`, whose first `n` elements are its
// entries and whose capacity (map_grow_cap's) is the buffer's.
fn map_grow_adopt(mut buf []MapEntry, n int) &MapGrow {
	cap := buf.cap
	mut size := 16
	for size < 2 * cap {
		size *= 2
	}
	filler := if buf.len > 0 { buf[0] } else { MapEntry{} }
	for buf.len < cap {
		buf << filler
	}
	mut g := &MapGrow{
		entries:    buf
		kind:       []u32{len: size}
		mask:       size - 1
		hw:         stdatomic.new_atomic[u64](u64(n))
		set_shaped: true
		plain:      true
		one_type:   if n > 0 { buf[0].key_type } else { ScalarType.invalid_type }
	}
	for i in 0 .. n {
		g.index_entry(i)
	}
	return g
}

// int_hash mixes an int key for the keyed table (the 64-bit finalizer of
// MurmurHash3).
@[inline]
fn int_hash(v i64) u64 {
	mut x := u64(v)
	x ^= x >> 33
	x *= u64(0xff51afd7ed558ccd)
	x ^= x >> 33
	x *= u64(0xc4ceb9fe1a85ec53)
	x ^= x >> 33
	return x
}

// map_entry_int_member reports whether `e` is what a keyed buffer stores: a
// set member (bound to true, no declaration) keyed by a plain int.
@[inline]
fn map_entry_int_member(e MapEntry) bool {
	return e.key_type == .int_type && e.key_value.is_int() && map_entry_is_set_member(e)
}

// keyed_probe_int reads a lookup key as the int a keyed buffer would hold
// for it, or none when no int member can have that key: an image probe
// (`by_kind` false) matches an int member whose image — its canonical
// decimal — is `key`, a kind-qualified probe one whose qualified key is
// `int`, NUL and that decimal (map_index_key). A spelling that is not the
// canonical decimal of an i64 is no int member's key.
fn keyed_probe_int(key string, by_kind bool) ?i64 {
	mut img := key
	if by_kind {
		if key.len < 5 || key[3] != 0 || !key.starts_with('int') {
			return none
		}
		img = key.substr_unsafe(4, key.len)
	}
	if img.len == 0 || img.len > 20 {
		return none
	}
	mut i := 0
	neg := img[0] == `-`
	if neg {
		i = 1
		if img.len == 1 {
			return none
		}
	}
	if img[i] == `0` && img.len > i + 1 {
		return none
	}
	mut v := u64(0)
	for ; i < img.len; i++ {
		c := img[i]
		if c < `0` || c > `9` {
			return none
		}
		d := u64(c - `0`)
		if v > (u64(0xffffffffffffffff) - d) / 10 {
			return none
		}
		v = v * 10 + d
	}
	if neg {
		if v > u64(0x8000000000000000) || v == 0 {
			// '-0' is not the canonical image of any int
			return none
		}
		return i64(-v)
	}
	if v > u64(0x7fffffffffffffff) {
		return none
	}
	return i64(v)
}

// find_int answers the position of int member `v` among a keyed buffer's
// first `len` slots.
fn (g &MapGrow) find_int(v i64, len int) ?int {
	mut i := int(int_hash(v) & u64(g.mask))
	for {
		s := C.atomic_load_u32(unsafe { &g.kind[i] })
		if s == 0 {
			return none
		}
		p := int(s) - 1
		if p < len && g.ikeys[p] == v {
			return p
		}
		i = (i + 1) & g.mask
	}
	return none
}

// index_int records slot `p` (already written) in a keyed buffer's table. The
// caller has established that no earlier slot holds the same int. Writer only.
fn (mut g MapGrow) index_int(p int) {
	mut i := int(int_hash(g.ikeys[p]) & u64(g.mask))
	for {
		if C.atomic_load_u32(unsafe { &g.kind[i] }) == 0 {
			C.atomic_store_u32(unsafe { &g.kind[i] }, u32(p + 1))
			return
		}
		i = (i + 1) & g.mask
	}
}

// map_grow_new_keyed builds a keyed buffer of capacity >= `cap_in` holding
// `keys` and then `more` — distinct ints, each the key of a set member.
fn map_grow_new_keyed(keys []i64, more []i64, cap_in int) &MapGrow {
	n := keys.len + more.len
	mut cap := cap_in
	if cap < map_grow_min_cap {
		cap = map_grow_min_cap
	}
	if cap < n {
		cap = n
	}
	// load factor <= 2/3: the table is 4 B a slot, the keys 8.
	mut size := 16
	for size * 2 < 3 * cap {
		size *= 2
	}
	mut buf := []i64{len: cap}
	for i, k in keys {
		buf[i] = k
	}
	for i, k in more {
		buf[keys.len + i] = k
	}
	mut g := &MapGrow{
		kind:       []u32{len: size}
		mask:       size - 1
		hw:         stdatomic.new_atomic[u64](u64(n))
		set_shaped: true
		plain:      true
		one_type:   .int_type
		keyed:      true
		ikeys:      buf
	}
	for i in 0 .. n {
		g.index_int(i)
	}
	return g
}

// map_keyed_ints answers the ints of a grown map's members when every one of
// them is an int set member and they are distinct and normalized (the
// buffer's plain one-kind int shape), else none.
fn map_keyed_ints(entries []MapEntry, g &MapGrow) ?[]i64 {
	if isnil(g) {
		return none
	}
	if g.keyed {
		return g.ikeys[..entries.len]
	}
	if !g.set_shaped || !g.plain || g.one_type != .int_type
		|| u64(entries.len) > u64(C.atomic_load_u32(unsafe { &g.img_from })) {
		return none
	}
	mut out := []i64{cap: entries.len}
	for e in entries {
		if !map_entry_int_member(e) {
			return none
		}
		out << e.key_value.int_value()
	}
	return out
}

// map_keyed_entries is MapNode.entries() for a value of a keyed buffer: its
// members as entries (each key's int, bound to true), built once and kept on
// the node — published by compare-and-swap of the data pointer, so a
// concurrent reader either builds its own identical copy or reads the one
// published.
fn map_keyed_entries(m &MapNode) []MapEntry {
	ix := m.idx
	if !isnil(ix) && !isnil(ix.lazy) {
		return map_lazy_entries(m, ix.lazy)
	}
	if isnil(ix) || isnil(ix.grow) {
		return m.es
	}
	if ix.grow.chunked {
		return map_chunked_entries(m, ix.grow)
	}
	if !isnil(ix.rlog) {
		return map_rlog_entries(m)
	}
	if !ix.grow.keyed {
		return m.es
	}
	g := ix.grow
	n := m.es.len
	mut out := []MapEntry{cap: n}
	for i in 0 .. n {
		out << MapEntry{
			key_type:  .int_type
			key_value: sv_of(g.ikeys[i])
			value:     mk_bool(true)
		}
	}
	mut expected := unsafe { nil }
	gc_store_barrier(unsafe { &m.es.data })
	if C.atomic_compare_exchange_strong_ptr(unsafe { &m.es.data }, &expected, isize(out.data)) {
		gc_store_barrier(unsafe { &m.es.data })
		return m.es
	}
	return out
}

// map_keyed_publish answers the value of a keyed buffer's first `len` slots:
// `es` carries the length and no data (map_keyed_entries builds it).
fn map_keyed_publish(ix &MapIndexes, len int) Node {
	return map_keyed_publish_flags(ix, len, 0)
}

// map_keyed_publish_flags is map_keyed_publish with the value's propagated
// bits (a valued chunked store's values may carry has_err / has_fn).
fn map_keyed_publish_flags(ix &MapIndexes, len int, flags u16) Node {
	m := MapNode{
		es:  unsafe {
			array{
				data:         nil
				len:          len
				cap:          len
				element_size: int(sizeof(MapEntry))
			}
		}
		idx: ix
	}
	return Node{
		nkind: .map_node
		flags: flags
		u:     NodePayload{
			p_map_node: &m
		}
	}
}

// map_set_add_int answers set `n` with int member `v`, and whether it was
// already there, when `n` is a grown set that holds only int members (the
// set:add fast path: no key image is built). none = not such a set; the
// caller takes the general path.
pub fn map_set_add_int(n Node, v i64) ?(Node, bool) {
	if n.nkind != .map_node {
		return none
	}
	m := n.map_node()
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) || n.flags & node_flag_has_err != 0 {
		return none
	}
	mut g := ix.grow
	len := m.es.len
	if g.chunked {
		return none
	}
	if g.keyed {
		if _ := g.find_int(v, len) {
			return n, true
		}
		if len < g.ikeys.len && g.hw.compare_and_swap(u64(len), u64(len + 1)) {
			// Slot `len` is ours alone — see the file comment.
			g.ikeys[len] = v
			g.index_int(len)
			return map_keyed_publish(ix, len + 1), false
		}
		ng := map_grow_new_keyed(g.ikeys[..len], [v], (len + 1) * map_keyed_factor)
		return map_keyed_publish(&MapIndexes{
			grow: ng
		}, len + 1), false
	}
	if unsafe { m.es.data != g.entries.data } {
		return none
	}
	keys := map_keyed_ints(m.es, g) or { return none }
	if _ := g.find(map_index_key(MapEntry{ key_type: .int_type, key_value: sv_of(v) }), len, true) {
		return n, true
	}
	ng := map_grow_new_keyed(keys, [v], (len + 1) * map_keyed_factor)
	return map_keyed_publish(&MapIndexes{
		grow: ng
	}, len + 1), false
}

// map_set_has_int answers whether grown set `n` holds int member `v`, or
// none when `n` is not a keyed set (the caller probes the general way).
pub fn map_set_has_int(n Node, v i64) ?bool {
	if n.nkind != .map_node {
		return none
	}
	m := n.map_node()
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) || !ix.grow.keyed {
		return none
	}
	if _ := ix.grow.find_int(v, m.es.len) {
		return true
	}
	return false
}

// map_set_member_ints answers a keyed set's members' ints in insertion order
// (shared with the buffer — read only), or none when `n` is not keyed.
pub fn map_set_member_ints(n Node) ?[]i64 {
	if n.nkind != .map_node {
		return none
	}
	m := n.map_node()
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) || !ix.grow.keyed {
		return none
	}
	return ix.grow.ikeys[..m.es.len]
}

// map_grow_publish answers the grown map of the first `len` slots. `flags` is
// its contains-err bit (RULED: 1239-a, cx-core-data#45): the caller ORs the
// map it grew from with the entry it appended — O(1), where a rescan of the
// entries would make n insertions quadratic again.
fn map_grow_publish(ix &MapIndexes, g &MapGrow, len int, flags u16) Node {
	m := MapNode{
		es: g.entries[..len]
		idx:     ix
	}
	return Node{
		nkind: .map_node
		flags: flags
		u:     NodePayload{
			p_map_node: &m
		}
	}
}

// map_growable answers the map of `entries` — the value mk_map answers —
// built so that inserting an absent key into it later shares its buffer.
// Below the index threshold it is mk_map's own answer.
pub fn map_growable(entries []MapEntry) Node {
	if entries.len < map_index_threshold {
		return mk_map(entries)
	}
	g := map_grow_new(entries, []MapEntry{}, entries.len * map_grow_factor_num / map_grow_factor_den)
	return map_grow_publish(&MapIndexes{
		grow: g
	}, g, entries.len, entries_flags(entries))
}

// replace_flags is the propagated bits of `out` — `cur` with `was`
// replaced by `now` — read off the source's bit without a scan unless the
// replaced value was the one carrying it.
// replace_flags: the propagated bits (node_flag_propagated: has_err, has_fn,
// compound) of a map after entry `was` became `now` (`out` = the entries after
// the replacement, `src` = the map's bits before). Per bit: set when `now`
// carries it; kept when `src` had it and `was` did not contribute it (another
// entry does); otherwise recomputed from `out`.
fn replace_flags(src u16, was MapEntry, now MapEntry, out []MapEntry) u16 {
	nf := entry_flags(now)
	wf := entry_flags(was)
	keep := src & node_flag_propagated & ~wf
	need := src & wf & ~nf
	if need == 0 {
		return keep | nf
	}
	return keep | nf | (entries_flags(out) & need)
}

// map_append_absent answers map `n` with entry `e` appended. The caller has
// established that `n` holds no entry with e's kind-qualified key (the
// map:put / set:union / map:merge probe), so the answer is the map an
// ordinary rebuild of n's entries plus `e` would be.
pub fn map_append_absent(n Node, e MapEntry) Node {
	return map_append_absent_q(n, e, '')
}

// map_append_absent_owned is map_append_absent_q for a map node its caller
// alone holds — a transient fold's accumulator that the fold's own previous
// step made (cx-core-code#461): when the append claims its slot in the
// buffer or the valued chunked store the node already shares, the node takes
// the new length IN PLACE and is answered again (no new node a put); any
// other case is map_append_absent_q's. Readers below the old length are
// unaffected: the slot written is past every other value's length.
pub fn map_append_absent_owned(n Node, e MapEntry, qk string) Node {
	if n.nkind != .map_node || n.map_is_shaped() {
		return map_append_absent_q(n, e, qk)
	}
	mut m := n.map_raw()
	ix := m.idx
	len := m.es.len
	if isnil(ix) || isnil(ix.grow) || !isnil(ix.rlog) || !isnil(ix.lazy) {
		return map_append_absent_q(n, e, qk)
	}
	mut g := ix.grow
	if g.keyed {
		return map_append_absent_q(n, e, qk)
	}
	flags := (n.flags | entry_flags(e)) & node_flag_propagated
	if g.chunked {
		// a valued store's node carries its length and no data until a
		// generic read builds its entries (map_keyed_entries): a node whose
		// entries were built answers a new node as before
		if !g.valued || !map_chunk_valued_member(e, g.one_type) || m.es.data != unsafe { nil }
			|| len >= g.kcap || !g.hw.compare_and_swap(u64(len), u64(len + 1)) {
			return map_append_absent_q(n, e, qk)
		}
		g.put_key(len, e)
		unsafe {
			m.es.len = len + 1
			m.es.cap = len + 1
		}
		return Node{
			nkind: .map_node
			flags: flags
			u:     n.u
		}
	}
	if len > 0 && len < g.entries.len && unsafe { m.es.data == g.entries.data }
		&& g.hw.compare_and_swap(u64(len), u64(len + 1)) {
		// Slot `len` is ours alone — see the file comment.
		g.entries[len] = e
		g.index_entry_q(len, if qk == '' { map_index_key(e) } else { qk })
		m.es = g.entries[..len + 1]
		return Node{
			nkind: .map_node
			flags: flags
			u:     n.u
		}
	}
	return map_append_absent_q(n, e, qk)
}

// map_append_absent_q is map_append_absent for a caller that already built
// e's kind-qualified key for its absence probe: `qk` is map_index_key(e)
// (or '' to have it built here), so an in-place append does not build it a
// second time.
pub fn map_append_absent_q(n Node, e MapEntry, qk string) Node {
	m := n.map_node()
	len := m.len()
	if len + 1 < map_index_threshold {
		mut out := []MapEntry{cap: len + 1}
		out << m.entries()
		out << e
		return mk_map(out)
	}
	// a shape-shared map (cx-private#1925) is never a grown map: `m` is its
	// materialized view (map_node_mut would materialize it INTO the shared
	// node), and the answer is a fresh buffer below
	mut ix := unsafe { &MapIndexes(nil) }
	if !n.map_is_shaped() {
		ix = n.map_raw().idx
	}
	if !isnil(ix) && !isnil(ix.grow) && ix.grow.keyed {
		// a keyed set (the int set store): an int member appends to it, any
		// other entry copies the set into an ordinary buffer
		mut g := ix.grow
		if map_entry_int_member(e) {
			v := e.key_value.int_value()
			if len < g.ikeys.len && g.hw.compare_and_swap(u64(len), u64(len + 1)) {
				g.ikeys[len] = v
				g.index_int(len)
				return map_keyed_publish(ix, len + 1)
			}
			ng := map_grow_new_keyed(g.ikeys[..len], [v], (len + 1) * map_keyed_factor)
			return map_keyed_publish(&MapIndexes{
				grow: ng
			}, len + 1)
		}
		gn := map_grow_new(m.entries(), [e], (len + 1) * map_grow_factor_num / map_grow_factor_den)
		return map_grow_publish(&MapIndexes{
			grow: gn
		}, gn, len + 1, (n.flags | entry_flags(e)) & node_flag_propagated)
	}
	if !isnil(ix) && !isnil(ix.grow) && ix.grow.chunked {
		// a chunked set (the key-only store, map_chunk_store.v): a member of
		// its kind appends to it, any other entry copies the set into an
		// ordinary buffer
		if (ix.grow.valued && map_chunk_valued_member(e, ix.grow.one_type))
			|| (!ix.grow.valued && map_chunk_member(e, ix.grow.one_type)) {
			return map_chunked_append(n, ix, len, e)
		}
		gn := map_grow_new(m.entries(), [e], (len + 1) * map_grow_factor_num / map_grow_factor_den)
		return map_grow_publish(&MapIndexes{
			grow: gn
		}, gn, len + 1, (n.flags | entry_flags(e)) & node_flag_propagated)
	}
	if !isnil(ix) && !isnil(ix.grow) && !isnil(ix.rlog) {
		// a value read through the buffer's replace log (cx-core-code#411):
		// a logged value of the buffer's newest length appends in place and
		// keeps its log length; any other copies its entries
		mut g := ix.grow
		rlen := map_rlog_len(m)
		if rlen > 0 && len < g.entries.len && g.hw.compare_and_swap(u64(len), u64(len + 1)) {
			g.entries[len] = e
			g.index_entry_q(len, if qk == '' { map_index_key(e) } else { qk })
			return map_rlog_publish(ix.rlog, len + 1, rlen, (n.flags | entry_flags(e)) & node_flag_propagated)
		}
		gn := map_grow_new(m.entries(), [e], (len + 1) * map_grow_factor_num / map_grow_factor_den)
		return map_grow_publish(&MapIndexes{
			grow: gn
		}, gn, len + 1, (n.flags | entry_flags(e)) & node_flag_propagated)
	}
	cur := m.es
	if !isnil(ix) && !isnil(ix.grow) {
		mut g := ix.grow
		if len < g.entries.len && len > 0 && unsafe { cur.data == g.entries.data }
			&& g.hw.compare_and_swap(u64(len), u64(len + 1)) {
			// Slot `len` is ours alone — see the file comment.
			g.entries[len] = e
			g.index_entry_q(len, if qk == '' { map_index_key(e) } else { qk })
			return map_grow_publish(ix, g, len + 1, (n.flags | entry_flags(e)) & node_flag_propagated)
		}
		// the copy a full buffer or a lost claim takes: a plain one-kind SET of
		// a chunkable key kind goes to the key-only store from here on
		// (map_chunk_store.v, cx-core-code#133) — the one copy of its members
		if g.set_shaped && g.plain && g.img_from == img_none && map_chunkable_kind(g.one_type)
			&& map_chunk_member(e, g.one_type) && unsafe { cur.data == g.entries.data } {
			cg := map_chunked_from_entries(cur, e, (len + 1) * map_keyed_factor, false)
			return map_keyed_publish(&MapIndexes{
				grow: cg
			}, len + 1)
		}
		// cx-core-code#461: a wide plain one-kind MAP (its values not all
		// true) goes to the valued chunked store from here on — no full copy
		// and no 1.5x slack again (map_chunk_store.v ValChunk)
		if g.plain && g.img_from == img_none && len >= map_valued_min
			&& map_chunkable_kind(g.one_type) && map_chunk_valued_member(e, g.one_type)
			&& unsafe { cur.data == g.entries.data } {
			if r := map_valued_from_buffer(n, cur, e, (len + 1) * map_keyed_factor) {
				return r
			}
		}
	}
	g := map_grow_new(cur, [e], (len + 1) * map_grow_factor_num / map_grow_factor_den)
	return map_grow_publish(&MapIndexes{
		grow: g
	}, g, len + 1, (n.flags | entry_flags(e)) & node_flag_propagated)
}

// map_replace_present answers map `n` with the entry at position `at`
// replaced by `e`, whose kind-qualified key is the one already there (the
// map:put / set probe found it). cx-core-data#44 (RULED: 1241-a): the entries
// are copied — the value replaced from is untouched — but a wide map's lookup
// tables are NOT rebuilt: the keys at every position are the ones the tables
// already index, so the answer SHARES its source's MapGrow as a lookup index.
// Rebuilding them hashed every key on every put of a present key, so a fold
// that updated a 1,000-key map 20,000 times paid 20 million key hashes.
// Sharing needs the buffer's keys stored in their normalized form (`plain`)
// and the replacement's two keys equal to the stored ones; otherwise the map
// is rebuilt as map_growable builds it. The answer's entries are not the
// buffer's prefix, so an insertion into it copies (map_append_absent's data
// check) and the buffer's set shape is never read for it (map_set_shaped).
pub fn map_replace_present(n Node, at int, e MapEntry) Node {
	// cx-private#1925: a shape-shared map answers a map of the same shape,
	// its values copied with one replaced — when the replacement's key is the
	// shape's own at `at` (same kind, same stored image); the shape is never
	// written. Otherwise the plain path below, over the materialized entries.
	sh := n.map_shape_or_nil()
	if !isnil(sh) && at >= 0 && at < sh.keys.len && !e.is_decl() {
		k := sh.keys[at]
		if k.key_type == e.key_type && k.key_str() == e.key_str() {
			mut vals := n.map_shaped_vals().clone()
			vals[at] = e.value
			return mk_shaped_map(sh, vals)
		}
	}
	m := n.map_node()
	if r := map_replace_logged(n, m, at, e, false) {
		return r
	}
	cur := m.entries()
	mut out := []MapEntry{cap: cur.len}
	out << cur
	out[at] = e
	ix := m.idx
	if cur.len >= map_index_threshold && !isnil(ix) && !isnil(ix.grow) && !ix.grow.keyed
		&& !ix.grow.chunked {
		g := ix.grow
		if g.plain && at < g.entries.len && grow_qkey_eq(g.entries[at], map_index_key(e), true)
			&& grow_image_eq(g.entries[at], e.key_str()) {
			// the log's own index is never shared by a copied value: its
			// es.cap would read as a log length
			rm := MapNode{
				es:  out
				idx: if isnil(ix.rlog) {
					ix
				} else {
					&MapIndexes{
						grow: g
					}
				}
			}
			return Node{
				nkind: .map_node
				flags: replace_flags(n.flags, cur[at], e, out)
				u:     NodePayload{
					p_map_node: &rm
				}
			}
		}
	}
	return map_growable(out)
}

// map_replace_logged is map_replace_present through the buffer's replace log
// (cx-core-code#411, MapRlog): for a wide plain grown map that is either the
// buffer's own prefix or a logged value, one record is appended to the log
// and the answer is the logged value one record longer — no entry is copied.
// none = not such a map, a lost claim, or a replacement that drops a
// propagated bit only a scan can recompute: the caller copies as before.
fn map_replace_logged(n Node, m &MapNode, at int, e MapEntry, own bool) ?Node {
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) || !isnil(ix.lazy) {
		return none
	}
	mut g := ix.grow
	len := m.es.len
	if g.keyed || g.chunked || !g.plain || len < map_index_threshold || at < 0 || at >= len
		|| at >= g.entries.len {
		return none
	}
	rlen := map_rlog_len(m)
	if isnil(ix.rlog) {
		if unsafe { m.es.data != g.entries.data } {
			return none
		}
	} else if rlen <= 0 {
		return none
	}
	slot := g.entries[at]
	if !grow_qkey_eq(slot, map_index_key(e), true) || !grow_image_eq(slot, e.key_str()) {
		return none
	}
	mut rl := map_grow_rlog(mut g, len)
	was := rl.entry(g, at, rlen)
	nf := entry_flags(e)
	wf := entry_flags(was)
	if n.flags & wf & ~nf != 0 {
		return none
	}
	flags := (n.flags & node_flag_propagated & ~wf) | nf
	if rlen >= rl.recs.len {
		// a full log: fold the value into a fresh buffer
		mut buf := map_rlog_view(rl, len, rlen, map_grow_cap(len, len * map_grow_factor_num / map_grow_factor_den))
		buf[at] = e
		ng := map_grow_adopt(mut buf, len)
		return map_grow_publish(&MapIndexes{
			grow: ng
		}, ng, len, flags)
	}
	if !rl.hw.compare_and_swap(u64(rlen), u64(rlen + 1)) {
		return none
	}
	// record rlen is ours alone — see MapRlog
	rl.recs[rlen] = MapRrec{
		at:   u32(at)
		prev: C.atomic_load_u32(unsafe { &rl.last[at] })
		e:    e
	}
	C.atomic_store_u32(unsafe { &rl.last[at] }, u32(rlen + 1))
	if own && m.idx == rl.ix && unsafe { m.es.data == nil } {
		// map_replace_present_owned: the caller alone holds this logged
		// value, so it takes the record in place (its es.cap is its log
		// length) instead of a new node a put (cx-core-code#461)
		mut mm := unsafe { m }
		unsafe {
			mm.es.cap = len + rlen + 1
		}
		return Node{
			nkind: .map_node
			flags: flags
			u:     n.u
		}
	}
	return map_rlog_publish(rl, len, rlen + 1, flags)
}

// map_replace_present_owned is map_replace_present for a map node its caller
// alone holds (a transient fold's accumulator its own previous step made,
// cx-core-code#461): a replacement through the buffer's replace log that the
// node is already a logged value of moves the node's log length in place and
// answers it again; any other case is map_replace_present's.
pub fn map_replace_present_owned(n Node, at int, e MapEntry) Node {
	if n.nkind != .map_node || n.map_is_shaped() {
		return map_replace_present(n, at, e)
	}
	m := n.map_node()
	if r := map_replace_logged(n, m, at, e, true) {
		return r
	}
	return map_replace_present(n, at, e)
}

// map_set_shaped reports whether map `n` is a grown map whose every entry is a
// set member — what set:union may share as its answer's prefix.
pub fn map_set_shaped(n Node) bool {
	if n.nkind != .map_node {
		return false
	}
	m := n.map_node()
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) {
		return false
	}
	// every value of a keyed or chunked buffer is a prefix of it
	// (map_replace_present never shares such a buffer's table)
	if ix.grow.keyed || ix.grow.chunked {
		return !ix.grow.valued
	}
	// A map that shares the buffer's tables but not its entries
	// (map_replace_present, or a value read through its replace log) holds
	// values the buffer's shape never saw.
	if !isnil(ix.rlog) {
		return false
	}
	if unsafe { m.entries().data != ix.grow.entries.data } {
		return false
	}
	return ix.grow.set_shaped
}

// map_grown_plain reports whether map `n` is a grown map whose entries are
// distinct-keyed and stored in normalized form — what map:merge may take as
// its accumulator.
pub fn map_grown_plain(n Node) bool {
	if n.nkind != .map_node {
		return false
	}
	ix := n.map_node().idx
	if isnil(ix) || isnil(ix.grow) {
		return false
	}
	return ix.grow.plain
}

// map_entries_int_keyed reports whether every one of `entries` (one at
// least) is keyed by a plain int — the maps whose index is the int-keyed
// table (MapIndexes, cx-core-data#87).
fn map_entries_int_keyed(entries []MapEntry) bool {
	if entries.len == 0 {
		return false
	}
	for e in entries {
		if e.key_type != .int_type || !e.key_value.is_int() {
			return false
		}
	}
	return true
}

// int_rehash sizes an int-keyed index's table for `cap` ints (load <= 2/3)
// and records every position of `ints` in it, first position winning.
fn (mut ix MapIndexes) int_rehash(cap int) {
	mut size := 16
	for size * 2 < 3 * cap {
		size *= 2
	}
	ix.slots = []u32{len: size}
	ix.mask = size - 1
	for p in 0 .. ix.ints.len {
		ix.int_record(p)
	}
}

// int_record records position `p` of an int-keyed index under its int,
// unless an earlier position holds that int (first position wins).
fn (mut ix MapIndexes) int_record(p int) {
	v := ix.ints[p]
	mut i := int(int_hash(v) & u64(ix.mask))
	for {
		s := ix.slots[i]
		if s == 0 {
			ix.slots[i] = u32(p + 1)
			return
		}
		if ix.ints[int(s) - 1] == v {
			return
		}
		i = (i + 1) & ix.mask
	}
}

// int_pos answers the FIRST position of an int-keyed index holding `v`.
fn (ix &MapIndexes) int_pos(v i64) ?int {
	mut i := int(int_hash(v) & u64(ix.mask))
	for {
		s := ix.slots[i]
		if s == 0 {
			return none
		}
		p := int(s) - 1
		if ix.ints[p] == v {
			return p
		}
		i = (i + 1) & ix.mask
	}
	return none
}

// append_entry records entry `e` at position `at` — the count of entries the
// index covers — so the index answers what map_build_indexes over the entries
// plus `e` answers. Only for an index map_build_indexes built whose holder
// owns it alone (cx-core-code stdlib_set.v's closure handover: no other value
// reads it); a grown map's index is shared and refuses. An int-keyed index
// that meets a key other than a plain int becomes the two string indexes.
pub fn (mut ix MapIndexes) append_entry(e MapEntry, at int) ! {
	if !isnil(ix.lazy) {
		return error('append_entry: a lazy map\'s index is built from its source (map_lazy.v), never appended to')
	}
	if !isnil(ix.grow) {
		return error('append_entry: a grown map\'s index is shared by every value grown from its buffer')
	}
	if ix.int_keyed {
		if at != ix.ints.len {
			return error('append_entry: position ${at} is not the next of an int-keyed index of ${ix.ints.len}')
		}
		if e.key_type == .int_type && e.key_value.is_int() {
			ix.ints << e.key_value.int_value()
			if 3 * ix.ints.len > 2 * (ix.mask + 1) {
				ix.int_rehash(2 * ix.ints.len)
			} else {
				ix.int_record(at)
			}
			return
		}
		// the int-keyed shape ends at `at`: the two string indexes of the
		// ints so far, then `e` below
		for p, v in ix.ints {
			ie := MapEntry{
				key_type:  .int_type
				key_value: sv_of(v)
			}
			k := ie.key_str()
			if k !in ix.by_image {
				ix.by_image[k] = p
			}
			qk := map_index_key(ie)
			if qk !in ix.by_kind {
				ix.by_kind[qk] = p
			}
		}
		ix.int_keyed = false
		ix.ints = []i64{}
		ix.slots = []u32{}
		ix.mask = 0
	}
	k := e.key_str()
	if k !in ix.by_image && !e.is_compound() {
		ix.by_image[k] = at
	}
	qk := map_index_key(e)
	if qk !in ix.by_kind {
		ix.by_kind[qk] = at
	}
}

// image_pos answers the position of the FIRST of the map's first `len`
// entries whose key image is `key` — MapIndexes.by_image's question for both
// kinds of index.
pub fn (ix &MapIndexes) image_pos(key string, len int) ?int {
	if !isnil(ix.lazy) {
		return ix.lazy.built().ix.image_pos(key, len)
	}
	if ix.int_keyed {
		v := keyed_probe_int(key, false) or { return none }
		return ix.int_pos(v)
	}
	if isnil(ix.grow) {
		if i := ix.by_image[key] {
			return i
		}
		return none
	}
	return ix.grow.find(key, len, false)
}

// kind_pos answers the position of the FIRST of the map's first `len` entries
// whose kind-qualified key (map_index_key) is `qk` — by_kind's question.
pub fn (ix &MapIndexes) kind_pos(qk string, len int) ?int {
	if !isnil(ix.lazy) {
		return ix.lazy.built().ix.kind_pos(qk, len)
	}
	if ix.int_keyed {
		v := keyed_probe_int(qk, true) or { return none }
		return ix.int_pos(v)
	}
	if isnil(ix.grow) {
		if i := ix.by_kind[qk] {
			return i
		}
		return none
	}
	return ix.grow.find(qk, len, true)
}
