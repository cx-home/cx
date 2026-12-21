module cx

import sync.stdatomic

// map_chunk_store.v — the KEY-ONLY SET STORE for one-kind sets of any plain
// scalar key kind but int (cx-core-code#133, design §2; ints have the int
// store beside it, map_grow.v).
//
// A set is a map whose every entry binds a plain key to `true`: a MapEntry
// (72 B) per member carries a value Node and a declaration slot the set never
// reads. A grown set whose members are all one kind (strings, say) keeps
// each member as a KeyOnly instead — its kind and its ScalarValue, 32 B —
// in FIXED CHUNKS of map_chunk_size members (64 KB) behind an outer array
// of chunk pointers. Growth never copies a full chunk: a bigger store takes
// the full chunks by pointer, copies the one partial chunk, and sizes a new
// table; so no value ever holds its members twice, old and new, at once (the
// copy transient the contiguous int store pays at 8 B a member would be
// 32 B x (n + 2n) here). A chunk is allocated by the writer that claims its
// first slot, so a store's reserve costs nothing resident until it is used.
//
// The protocol is map_grow.v's, unchanged: one writer per length (the CAS of
// hw from n to n+1 claims slot n), many readers below their own length; a
// losing claim, a full store or a member the store cannot hold (another kind,
// a compound key, a non-member value) copies into a fresh buffer. The table
// is one open-addressing table over the members' kind-qualified keys
// (map_grow_hash of kind, NUL, normalized image — the key map_index_key
// builds), sized at creation for the whole store (load factor <= 1/2) and
// never resized; a hit is confirmed against the member's own key. An image
// probe of a one-kind store hashes its kind in front of the image, as
// find_image_one_kind does, so neither probe builds a string.
//
// A value of the store is a MapNode whose `es` carries its length with no
// data: entries() builds the entries once on the first generic read
// (map_keyed_entries) and keeps them; map_len, the two probes, set:add,
// set:contains and the set algebra never build them. Insertion order, the
// canonical bytes and iteration read the entries a member denotes — the
// store is a lookup cache and an allocation strategy, not representation
// (runtime_representation.md §2).

// map_chunk_shift / map_chunk_size — 2,048 members (64 KB of keys) a chunk.
// cx-core-code#461 (the vmmap peak bar): 4,096 kept a valued map contiguous
// to 4,096 entries, and the 1.5x full copies of that growth were the garbage
// a 12,000-member fold's peak held (172 B a member against 150); at 2,048 it
// reads 142, and a map of fewer than 2,048 entries is untouched
const map_chunk_shift = 11
const map_chunk_size = 1 << map_chunk_shift
const map_chunk_mask = map_chunk_size - 1

// KeyOnly is one member of a chunked store: its key's kind and value, and
// the low 32 bits of its table hash (so a bigger store re-indexes it without
// formatting its image). 32 bytes.
struct KeyOnly {
mut:
	key_type  ScalarType
	hash      u32
	key_value ScalarValue
}

// KeyChunk holds map_chunk_size members; allocated whole, written in slot
// order by the store's writers, never moved.
@[heap]
struct KeyChunk {
mut:
	keys [map_chunk_size]KeyOnly
}

// ValChunk — the values of a VALUED chunked store's map_chunk_size members,
// beside their KeyChunk (cx-core-code#461): a wide one-kind map whose values
// are not all `true` keeps each member as its KeyOnly (32 B) and its value
// Node (24 B) in chunks, so growth never copies a full buffer and no map
// holds 1.5x its entries in slack. Allocated whole by the writer that claims
// its first slot, written in slot order, never moved.
@[heap]
struct ValChunk {
mut:
	vals [map_chunk_size]Node
}

// map_valued_min — a wide one-kind map moves into a valued chunked store at
// the first full copy at or past this many entries (one chunk): below it the
// contiguous buffer's slack is smaller than a chunk.
const map_valued_min = map_chunk_size

// map_chunk_valued_member reports whether entry `e` is what a VALUED chunked
// store of kind `t` holds: a plain (non-compound) key of kind `t` (not int,
// not invalid) bound to a value — any value, but no declaration.
@[inline]
fn map_chunk_valued_member(e MapEntry, t ScalarType) bool {
	return e.key_type == t && map_chunkable_kind(t) && !e.is_compound() && !e.is_decl()
}

// map_chunk_member reports whether entry `e` is what a chunked store of kind
// `t` holds: a set member (bound to true, no declaration) with a plain
// (non-compound) key of kind `t`, `t` not int (the int store's) and not
// invalid.
@[inline]
fn map_chunk_member(e MapEntry, t ScalarType) bool {
	return e.key_type == t && t != .int_type && t != .invalid_type && !e.is_compound()
		&& map_entry_is_set_member(e)
}

// map_chunkable_kind reports whether a one-kind set of key kind `t` is kept
// chunked once it outgrows an ordinary buffer.
@[inline]
fn map_chunkable_kind(t ScalarType) bool {
	return t != .int_type && t != .invalid_type
}

// chunk_hash is the table hash of a member of kind `t` whose normalized
// image is `img`: map_grow_hash over kind, NUL, image — without building
// that string.
fn chunk_hash(t ScalarType, img string) u64 {
	kname := scalar_type_name(t)
	mut h := u64(0xcbf29ce484222325)
	for j in 0 .. kname.len {
		h ^= u64(unsafe { kname.str[j] })
		h *= u64(0x100000001b3)
	}
	h *= u64(0x100000001b3) // the NUL byte
	for j in 0 .. img.len {
		h ^= u64(unsafe { img.str[j] })
		h *= u64(0x100000001b3)
	}
	return h
}

// key_only_image is the member's normalized image: a string key's string
// as stored (the buffer is plain), every other kind's canonical rendering.
@[inline]
fn key_only_image(k &KeyOnly) string {
	if k.key_value.is_string() {
		return k.key_value.string_value()
	}
	return scalar_value_str(k.key_value)
}

// kat is member `p` of a chunked store (p below the caller's length).
@[inline]
fn (g &MapGrow) kat(p int) &KeyOnly {
	ch := unsafe { &KeyChunk(C.atomic_load_ptr(voidptr(&g.chunks[p >> map_chunk_shift]))) }
	return unsafe { &ch.keys[p & map_chunk_mask] }
}

// chunk_for hands the writer chunk `c`, allocating it on its first slot.
// Writer only (the claim of the chunk's first slot is this writer's).
// vat answers the value of member `p` of a valued store.
@[inline]
fn (g &MapGrow) vat(p int) Node {
	ch := unsafe { &ValChunk(C.atomic_load_ptr(voidptr(&g.vchunks[p >> map_chunk_shift]))) }
	return unsafe { ch.vals[p & map_chunk_mask] }
}

// vchunk_for is chunk_for for a valued store's value chunks.
fn (mut g MapGrow) vchunk_for(c int) &ValChunk {
	cur := C.atomic_load_ptr(voidptr(&g.vchunks[c]))
	if cur != unsafe { nil } {
		return unsafe { &ValChunk(cur) }
	}
	ch := &ValChunk{}
	gc_store_barrier(voidptr(&g.vchunks[c]))
	C.atomic_store_ptr(voidptr(&g.vchunks[c]), voidptr(ch))
	gc_store_barrier(voidptr(&g.vchunks[c]))
	return ch
}

fn (mut g MapGrow) chunk_for(c int) &KeyChunk {
	cur := C.atomic_load_ptr(voidptr(&g.chunks[c]))
	if cur != unsafe { nil } {
		return unsafe { &KeyChunk(cur) }
	}
	ch := &KeyChunk{}
	gc_store_barrier(voidptr(&g.chunks[c]))
	C.atomic_store_ptr(voidptr(&g.chunks[c]), voidptr(ch))
	gc_store_barrier(voidptr(&g.chunks[c]))
	return ch
}

// put_key writes member `p` (this writer's claimed slot) and records it in
// the table. The caller established no earlier slot holds its key.
fn (mut g MapGrow) put_key(p int, e MapEntry) {
	mut ch := g.chunk_for(p >> map_chunk_shift)
	k := KeyOnly{
		key_type:  e.key_type
		hash:      u32(chunk_hash(e.key_type, e.key_image_plain()))
		key_value: e.key_value
	}
	ch.keys[p & map_chunk_mask] = k
	if g.valued {
		mut vc := g.vchunk_for(p >> map_chunk_shift)
		vc.vals[p & map_chunk_mask] = e.value
	}
	g.index_key(p, k.hash)
}

// key_image_plain is a plain (normalized) entry's key image without the
// compound check: the string as stored, or the canonical rendering.
@[inline]
fn (e MapEntry) key_image_plain() string {
	if e.key_value.is_string() {
		return e.key_value.string_value()
	}
	return scalar_value_str(e.key_value)
}

// index_key records slot `p` (already written) under its hash. Writer only.
fn (mut g MapGrow) index_key(p int, h u32) {
	mut i := int(h & u32(g.mask))
	for {
		if C.atomic_load_u32(unsafe { &g.kind[i] }) == 0 {
			C.atomic_store_u32(unsafe { &g.kind[i] }, u32(p + 1))
			return
		}
		i = (i + 1) & g.mask
	}
}

// find_chunked answers the position of the member below `len` whose key is
// `key` (image when `by_kind` is false, kind-qualified otherwise).
fn (g &MapGrow) find_chunked(key string, len int, by_kind bool) ?int {
	mut img := key
	if by_kind {
		kname := scalar_type_name(g.one_type)
		if key.len <= kname.len || key[kname.len] != 0 || !key.starts_with(kname) {
			return none
		}
		img = key.substr_unsafe(kname.len + 1, key.len)
	}
	h := u32(chunk_hash(g.one_type, img))
	mut i := int(h & u32(g.mask))
	for {
		v := C.atomic_load_u32(unsafe { &g.kind[i] })
		if v == 0 {
			return none
		}
		p := int(v) - 1
		if p < len {
			k := g.kat(p)
			if k.hash == h && key_only_image(k) == img {
				return p
			}
		}
		i = (i + 1) & g.mask
	}
	return none
}

// map_chunk_table_size is the table for a store of `cap` members: a power
// of two, load factor <= 1/2.
fn map_chunk_table_size(cap int) int {
	mut size := 16
	for size < 2 * cap {
		size *= 2
	}
	return size
}

// map_chunked_new builds an EMPTY chunked store of kind `t` for at least
// `cap_in` members (no chunk allocated yet).
fn map_chunked_new(t ScalarType, cap_in int, valued bool) &MapGrow {
	mut cap := cap_in
	if cap < map_grow_min_cap {
		cap = map_grow_min_cap
	}
	nchunks := (cap + map_chunk_mask) >> map_chunk_shift
	size := map_chunk_table_size(nchunks << map_chunk_shift)
	return &MapGrow{
		kind:       []u32{len: size}
		mask:       size - 1
		hw:         stdatomic.new_atomic[u64](0)
		set_shaped: !valued
		plain:      true
		one_type:   t
		chunked:    true
		valued:     valued
		vchunks:    if valued { unsafe { []&ValChunk{len: nchunks} } } else { []&ValChunk{} }
		// the chunk slots start nil and are claimed by CAS (map_chunk_claim): the
		// pointer array is sized up front, inside unsafe as V asks for arrays of
		// references that are not initialised at once
		chunks:     unsafe { []&KeyChunk{len: nchunks} }
		kcap:       nchunks << map_chunk_shift
	}
}

// map_chunked_from_entries builds a chunked store holding `entries` (a
// plain one-kind set's members, map_chunk_member each) and then `e`, for a
// capacity of at least `cap_in`: the one copy of the members, 72 B -> 32 B.
fn map_chunked_from_entries(entries []MapEntry, e MapEntry, cap_in int, valued bool) &MapGrow {
	n := entries.len + 1
	mut g := map_chunked_new(e.key_type, if cap_in < n { n } else { cap_in }, valued)
	for i, x in entries {
		g.put_key(i, x)
	}
	g.put_key(entries.len, e)
	g.hw.store(u64(n))
	return g
}

// map_chunked_grow builds the store that holds `src`'s first `len` members
// and then `e`, for a capacity of at least `cap_in`: full chunks go by
// pointer, the partial last chunk is copied (another writer may own its next
// slot in `src`), the table is re-indexed from the stored hashes.
fn map_chunked_grow(src &MapGrow, len int, e MapEntry, cap_in int) &MapGrow {
	n := len + 1
	mut g := map_chunked_new(src.one_type, if cap_in < n { n } else { cap_in }, src.valued)
	full := len >> map_chunk_shift
	for c in 0 .. full {
		gc_store_barrier(voidptr(&g.chunks[c]))
		C.atomic_store_ptr(voidptr(&g.chunks[c]), C.atomic_load_ptr(voidptr(&src.chunks[c])))
		gc_store_barrier(voidptr(&g.chunks[c]))
		if src.valued {
			gc_store_barrier(voidptr(&g.vchunks[c]))
			C.atomic_store_ptr(voidptr(&g.vchunks[c]), C.atomic_load_ptr(voidptr(&src.vchunks[c])))
			gc_store_barrier(voidptr(&g.vchunks[c]))
		}
	}
	rest := len & map_chunk_mask
	if rest > 0 {
		mut ch := g.chunk_for(full)
		sc := unsafe { &KeyChunk(C.atomic_load_ptr(voidptr(&src.chunks[full]))) }
		for j in 0 .. rest {
			ch.keys[j] = sc.keys[j]
		}
		if src.valued {
			mut vc := g.vchunk_for(full)
			sv := unsafe { &ValChunk(C.atomic_load_ptr(voidptr(&src.vchunks[full]))) }
			for j in 0 .. rest {
				vc.vals[j] = sv.vals[j]
			}
		}
	}
	for p in 0 .. len {
		g.index_key(p, g.kat(p).hash)
	}
	g.put_key(len, e)
	g.hw.store(u64(n))
	return g
}

// map_chunked_entries is MapNode.entries() for a value of a chunked store:
// its members as entries, built once and kept on the node (published by
// compare-and-swap of the data pointer — map_keyed_entries' discipline).
fn map_chunked_entries(m &MapNode, g &MapGrow) []MapEntry {
	n := m.es.len
	mut out := []MapEntry{cap: n}
	for p in 0 .. n {
		k := g.kat(p)
		out << MapEntry{
			key_type:  k.key_type
			key_value: k.key_value
			value:     if g.valued { g.vat(p) } else { mk_bool(true) }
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

// map_chunked_append answers set `n` (a value of chunked store `g`, length
// `len`) with member `e` (map_chunk_member of g's kind) appended.
fn map_chunked_append(n Node, ix &MapIndexes, len int, e MapEntry) Node {
	mut g := ix.grow
	// a valued store's values may carry a propagated bit (has_err, has_fn);
	// a set member never does
	flags := if g.valued { (n.flags | entry_flags(e)) & node_flag_propagated } else { u16(0) }
	if len < g.kcap && g.hw.compare_and_swap(u64(len), u64(len + 1)) {
		// Slot `len` is ours alone — see map_grow.v's file comment.
		g.put_key(len, e)
		return map_keyed_publish_flags(ix, len + 1, flags)
	}
	ng := map_chunked_grow(g, len, e, (len + 1) * map_keyed_factor)
	return map_keyed_publish_flags(&MapIndexes{
		grow: ng
	}, len + 1, flags)
}

// map_valued_from_buffer answers the value of `cur` (a wide plain one-kind
// map's entries, the newest of its buffer) with `e` appended, moved into a
// valued chunked store (cx-core-code#461) — or none when an entry is a
// declaration (a valued store holds values only).
fn map_valued_from_buffer(n Node, cur []MapEntry, e MapEntry, cap_in int) ?Node {
	for x in cur {
		if x.is_decl() {
			return none
		}
	}
	cg := map_chunked_from_entries(cur, e, cap_in, true)
	return map_keyed_publish_flags(&MapIndexes{
		grow: cg
	}, cur.len + 1, (n.flags | entry_flags(e)) & node_flag_propagated)
}

// map_is_valued_chunked reports whether `n` is a value of a valued chunked
// store (cx-core-code#461).
pub fn map_is_valued_chunked(n Node) bool {
	// a shape-shared map is never a grown map, and map_node() would build
	// its view (cx-private#1925): answer before reading it
	if n.nkind != .map_node || n.map_is_shaped() {
		return false
	}
	ix := n.map_node().idx
	return !isnil(ix) && !isnil(ix.grow) && ix.grow.chunked && ix.grow.valued
}

// map_valued_entry_at answers entry `i` of a value of a valued chunked store
// without building its entry list (map:get's hit, map:keys); none = not such
// a map or `i` out of its range.
pub fn map_valued_entry_at(n Node, i int) ?MapEntry {
	if n.nkind != .map_node || n.map_is_shaped() {
		return none
	}
	m := n.map_node()
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) || !ix.grow.chunked || !ix.grow.valued || i < 0
		|| i >= m.es.len {
		return none
	}
	k := ix.grow.kat(i)
	return MapEntry{
		key_type:  k.key_type
		key_value: k.key_value
		value:     ix.grow.vat(i)
	}
}

// map_set_is_chunked reports whether `n` is a value of a chunked store
// (tests and the set verbs' fast paths).
pub fn map_set_is_chunked(n Node) bool {
	if n.nkind != .map_node {
		return false
	}
	ix := n.map_node().idx
	return !isnil(ix) && !isnil(ix.grow) && ix.grow.chunked && !ix.grow.valued
}

// map_set_member_key_at answers member `i`'s key of a chunked set as an
// entry (bound to true) without building the entries: set:members reads
// them one by one.
pub fn map_set_member_key_at(n Node, i int) ?MapEntry {
	if n.nkind != .map_node {
		return none
	}
	m := n.map_node()
	ix := m.idx
	if isnil(ix) || isnil(ix.grow) || !ix.grow.chunked || ix.grow.valued || i < 0
		|| i >= m.es.len {
		return none
	}
	k := ix.grow.kat(i)
	return MapEntry{
		key_type:  k.key_type
		key_value: k.key_value
		value:     mk_bool(true)
	}
}
