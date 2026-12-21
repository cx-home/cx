module cxstore

// CXStore sequence spine — bounded-fanout B+tree content-addressing for a
// node's child sequence (object_model.md §3 + Appendix A.2). This is the
// mechanism that removes the "wide-table cliff": a Node with N children does
// not reference all N child hashes directly; the children are addressed
// through a fixed-fanout B+tree so that
//   • editing one child rehashes only the root→leaf path  → O(log_B N)
//   • two versions sharing unchanged children share every untouched
//     seq-node and leaf  → fine-grained structural dedup.
//
// Object payload layout (A.1 [kind][version][body]):
//   seq-node: [obj_seqnode][ver=1][level:u8][count:u16][child_hash:32 × count]
//   level 0 = leaf (children are element refs); level > 0 = internal
//   (children are seq-node refs). count ≤ B.
//
// This layer is deliberately cx-agnostic: it addresses a sequence of already
// content-addressed object hashes. The cx.Node → object-graph adapter
// (emit_node_bin) layers on top.

// object kinds — the first payload byte (A.1). Distinct from pack entry_kind.
pub const obj_leaf = u8(0)
pub const obj_blob = u8(1)
pub const obj_node = u8(2)
pub const obj_seqnode = u8(3)
// obj_node_inline (#129 D6) — an element whose child sequence is stored INLINE
// rather than through a seq-tree spine, used when the element has ≤ fanout
// children (the overwhelming majority of elements). Each child entry is tagged:
//   [0x00][child_hash:32]            — a child stored as its own object
//   [0x01][len:u16][leaf ast_bin]    — a SMALL leaf inlined here (≤ leaf_inline_max)
// Layout: [obj_node_inline][ver][child_count:u16][entries…][own ast_bin].
// This elides (a) the seq-node object every small element used to allocate and
// (b) the separate leaf object for every tiny scalar — the dominant per-scalar
// object-count + byte overhead (D6 bench: ~−65% objects / ~−40% bytes on
// fine-grained data). Large child lists (> fanout) keep the seq-tree (obj_node),
// where its O(log N) structural sharing earns its keep. Reads stay back-compat:
// the reader dispatches on the kind byte, so packs written before D6 still open.
pub const obj_node_inline = u8(5)

// Inline a leaf child iff its ast_bin payload is ≤ this many bytes. The break-even
// is the content-address size: a scalar smaller than its own 32-byte hash (plus a
// ~44-byte footer index entry) costs MORE to reference than to inline, and below
// the hash size deduplicating it never recovers the per-occurrence reference cost
// (D6 analysis). 48 captures typical scalars (ints, dates, short strings) while
// leaving larger / repeated values as shared, dedup-bearing objects.
pub const leaf_inline_max = 48

// child entry tags for obj_node_inline.
pub const child_tag_hash = u8(0)
pub const child_tag_leaf = u8(1)

pub const seqnode_header = 5 // [kind][ver][level][count:u16]

// default fanout. The #129 D6 bench confirmed 32 is at the knee: f32→f128 saves
// <0.2% objects / <0.1% bytes (pure diminishing returns) while preserving
// excellent edit locality (a one-field change touches ~7 objects). It also
// doubles as the seqtree-elision threshold — an element with ≤ fanout children
// is stored inline (obj_node_inline) rather than via a one-node seq spine.
pub const default_fanout = 32

// ObjectSink accumulates content-addressed objects during a build. Identical
// payloads collapse to one entry (logical dedup, §5).
//
// https://github.com/cx-home/cx-platform-store/issues/174: the objects are kept in insertion
// order as ONE flat list of 32-byte names and a list of payloads, found through an
// open-addressed table of indexes — no hex key a object. The map of hex keys and the order list
// beside it cost ~450 B an object (the key once for each, the map's table); this keeps ~140.
// The insertion order is what a durability watermark reads (persist_objects_from: the tail
// past it in O(delta), cx-platform-store#11).
pub struct ObjectSink {
mut:
	names []u8   // 32 B an object, insertion order
	pays  [][]u8 // the payloads, insertion order
	slots []u32  // index + 1 an occupied slot, 0 a free one; a power of two, at most half full
}

// sink_of_map is a sink holding the objects of `m` (hex name → payload, as mark_live answers),
// in m's order; a key that is not a 32-byte hex name is skipped
pub fn sink_of_map(m map[string][]u8) ObjectSink {
	mut s := ObjectSink{}
	for hx, p in m {
		mut nb := [32]u8{}
		if !hex_name_into(hx, mut nb) {
			continue
		}
		h := unsafe { (&nb[0]).vbytes(32) }
		if s.find(h) < 0 {
			s.add(h, p)
		}
	}
	return s
}

// len is the number of objects held
@[inline]
pub fn (s &ObjectSink) len() int {
	return s.pays.len
}

// name_at is the name of the i-th object put (a view of the sink's list: not to be kept past
// the next put)
@[inline]
pub fn (s &ObjectSink) name_at(i int) []u8 {
	return s.names[32 * i..32 * i + 32]
}

// names_from — a copy of the names of objects from..len(), 32 B each, in order
pub fn (s &ObjectSink) names_from(from int) []u8 {
	return s.names[32 * from..].clone()
}

// hex_at is the i-th object's name in lowercase hex
pub fn (s &ObjectSink) hex_at(i int) string {
	return s.names[32 * i..32 * i + 32].hex()
}

// payload_at is the i-th object's payload
@[inline]
pub fn (s &ObjectSink) payload_at(i int) []u8 {
	return s.pays[i]
}

// hex_keys are the names of the objects from the `from`-th on, in hex, in insertion order
pub fn (s &ObjectSink) hex_keys(from int) []string {
	mut out := []string{cap: if from < s.pays.len { s.pays.len - from } else { 0 }}
	for i in from .. s.pays.len {
		out << s.hex_at(i)
	}
	return out
}

// payloads are the payloads in insertion order (a new list; the payloads themselves shared)
pub fn (s &ObjectSink) payloads() [][]u8 {
	return s.pays.clone()
}

// as_map is the objects as hex name → payload, in insertion order
pub fn (s &ObjectSink) as_map() map[string][]u8 {
	mut m := map[string][]u8{}
	for i in 0 .. s.pays.len {
		m[s.hex_at(i)] = s.pays[i]
	}
	return m
}

// retain keeps only the objects whose hex name `live` holds, in their order; answers how many
// were dropped
pub fn (mut s ObjectSink) retain(live map[string][]u8) int {
	mut k := ObjectSink{}
	for i in 0 .. s.pays.len {
		if s.hex_at(i) in live {
			k.add(s.name_at(i), s.pays[i])
		}
	}
	dropped := s.pays.len - k.pays.len
	s.names = k.names
	s.pays = k.pays
	s.slots = k.slots
	return dropped
}

@[direct_array_access; inline]
fn sink_slot0(h []u8) u32 {
	return (u32(h[0]) << 24) | (u32(h[1]) << 16) | (u32(h[2]) << 8) | u32(h[3])
}

// find answers the index of the object named `h` (32 bytes), or -1
@[direct_array_access]
fn (s &ObjectSink) find(h []u8) int {
	if h.len != 32 || s.slots.len == 0 {
		return -1
	}
	mask := u32(s.slots.len - 1)
	mut j := sink_slot0(h) & mask
	for {
		v := s.slots[j]
		if v == 0 {
			return -1
		}
		i := int(v - 1)
		if unsafe { vmemcmp(&s.names[32 * i], &h[0], 32) } == 0 {
			return i
		}
		j = (j + 1) & mask
	}
	return -1
}

// add appends an object the sink does not hold
@[direct_array_access]
fn (mut s ObjectSink) add(h []u8, payload []u8) {
	if 2 * (s.pays.len + 1) > s.slots.len {
		s.grow_slots()
	}
	s.names << h
	s.pays << payload
	s.slot_in(s.pays.len - 1)
}

@[direct_array_access]
fn (mut s ObjectSink) slot_in(i int) {
	mask := u32(s.slots.len - 1)
	mut j := sink_slot0(s.names[32 * i..32 * i + 4]) & mask
	for s.slots[j] != 0 {
		j = (j + 1) & mask
	}
	s.slots[j] = u32(i + 1)
}

fn (mut s ObjectSink) grow_slots() {
	n := if s.slots.len == 0 { 16 } else { 2 * s.slots.len }
	s.slots_to(n)
}

fn (mut s ObjectSink) slots_to(n int) {
	s.slots = []u32{len: n}
	for i in 0 .. s.pays.len {
		s.slot_in(i)
	}
}

// reserve makes room for `extra` more objects at once — the names, the payloads and
// the slot table sized for them, not doubled their way there (cx-platform-store#174:
// the 12,000-child [index]'s sink grew through 11 doublings of each, 0.9 MB of copies)
pub fn (mut s ObjectSink) reserve(extra int) {
	if extra <= 0 {
		return
	}
	want := s.pays.len + extra
	// https://github.com/cx-home/cx-platform-store/issues/209: grown at least twice over. A
	// store's sink lives across puts until a flush releases it, and a list whose children
	// are mostly in it already reserves its whole length again: sized exactly, every such
	// put copied the whole sink's names and payload headers (a suppressed sync:run's 47
	// segment puts at 12,000 records: +55 MB, quadratic in the records)
	if s.pays.cap < want {
		mut pays := [][]u8{cap: if 2 * s.pays.cap > want { 2 * s.pays.cap } else { want }}
		pays << s.pays
		s.pays = pays
	}
	if s.names.cap < 32 * want {
		mut names := []u8{cap: if 2 * s.names.cap > 32 * want { 2 * s.names.cap } else { 32 * want }}
		names << s.names
		s.names = names
	}
	mut n := if s.slots.len == 0 { 16 } else { s.slots.len }
	for n < 2 * want {
		n *= 2
	}
	if n > s.slots.len {
		s.slots_to(n)
	}
}

// put stores a payload and returns its content hash.
pub fn (mut s ObjectSink) put(payload []u8) []u8 {
	h := object_name(payload)
	// cx-platform-store#60: a payload already present (a shared subtree — most
	// of a write's elements) is answered with no copy and no second store
	if s.find(h) < 0 {
		s.add(h, payload.clone())
	}
	return h
}

// put_owned — put, keeping `payload` itself (no copy): for bytes no one
// writes to after (an immutable string's own bytes; cx-platform-store#151 P9)
pub fn (mut s ObjectSink) put_owned(payload []u8) []u8 {
	h := object_name(payload)
	if s.find(h) < 0 {
		s.add(h, payload)
	}
	return h
}

// put_owned_named — put_owned with the payload's object name already made
// (`h` = object_name(payload): a background seal's worker hashed it off the
// op-lock; cx-platform-store#151 P12)
pub fn (mut s ObjectSink) put_owned_named(payload []u8, h []u8) []u8 {
	if s.find(h) < 0 {
		s.add(h, payload)
	}
	return h
}

// put_name_to — put (keep: put_owned), the object name appended to `out` (a parent's child list, a
// seq-node or a flat hash list) rather than answered as its own 32-byte array: the name is
// formed on the stack (https://github.com/cx-home/cx-platform-store/issues/174: a 12,000-child
// put allocated a name and an array header a child)
@[direct_array_access]
fn (mut s ObjectSink) put_name_to(payload []u8, keep bool, mut out []u8) {
	mut st := [8]u32{}
	object_name_state(payload, mut st)
	mut nb := [32]u8{}
	for j in 0 .. 8 {
		nb[4 * j] = u8(st[j] >> 24)
		nb[4 * j + 1] = u8(st[j] >> 16)
		nb[4 * j + 2] = u8(st[j] >> 8)
		nb[4 * j + 3] = u8(st[j])
	}
	h := unsafe { (&nb[0]).vbytes(32) }
	if s.find(h) < 0 {
		s.add(h, if keep { payload } else { payload.clone() })
	}
	out << h
}

// put_owned_to — put_owned, the object name appended to `out`
pub fn (mut s ObjectSink) put_owned_to(payload []u8, mut out []u8) {
	s.put_name_to(payload, true, mut out)
}

// put_to — put (the payload copied when it is new), the object name appended to `out`
pub fn (mut s ObjectSink) put_to(payload []u8, mut out []u8) {
	s.put_name_to(payload, false, mut out)
}

// build_seqtree_flat is build_seqtree over the refs in ONE flat buffer, 32 B a ref (the
// child list store_element collects in place); the same seq-nodes, the same root
pub fn build_seqtree_flat(mut sink ObjectSink, flat []u8, fanout int) []u8 {
	b := if fanout < 2 { 2 } else { fanout }
	n := flat.len / 32
	if n == 0 {
		return sink.put_owned(encode_seqnode(0, [][]u8{}))
	}
	mut level := unsafe { flat }
	mut count := n
	mut lvl := u8(0)
	for {
		nodes := (count + b - 1) / b
		mut up := []u8{cap: nodes * 32}
		mut i := 0
		for i < count {
			end := if i + b < count { i + b } else { count }
			mut node := []u8{cap: seqnode_header + (end - i) * 32}
			node << obj_seqnode
			node << u8(1) // version
			node << lvl
			put_u16(mut node, u16(end - i))
			node << level[i * 32..end * 32]
			sink.put_owned_to(node, mut up)
			i = end
		}
		if nodes == 1 {
			return up
		}
		level = unsafe { up }
		count = nodes
		lvl++
	}
	return []u8{}
}

// absorb adds the objects of `o` that this sink does not hold, in o's order
// (cx-platform-store#57). The sink is then the one o's puts, made on it in
// that order, would have left: the same objects under the same names in the
// same insertion order. A payload is shared with `o`, not copied — neither
// sink writes to a stored payload.
pub fn (mut s ObjectSink) absorb(o &ObjectSink) {
	for i in 0 .. o.pays.len {
		h := o.name_at(i)
		if s.find(h) < 0 {
			s.add(h, o.pays[i])
		}
	}
}

// has answers whether the object `hash` names is in the sink (nothing allocated).
pub fn (s &ObjectSink) has(hash []u8) bool {
	return s.find(hash) >= 0
}

// has_hex answers whether the object the hex name `hx` names is in the sink
pub fn (s &ObjectSink) has_hex(hx string) bool {
	mut nb := [32]u8{}
	if !hex_name_into(hx, mut nb) {
		return false
	}
	return s.find(unsafe { (&nb[0]).vbytes(32) }) >= 0
}

// get answers the payload stored under `hash` (nothing allocated: a query scan reads several
// objects per document it visits, cx-platform-store#40).
pub fn (s &ObjectSink) get(hash []u8) ?[]u8 {
	i := s.find(hash)
	if i < 0 {
		return none
	}
	return s.pays[i]
}

// get_hex answers the payload stored under the hex name `hx`
pub fn (s &ObjectSink) get_hex(hx string) ?[]u8 {
	mut nb := [32]u8{}
	if !hex_name_into(hx, mut nb) {
		return none
	}
	return s.get(unsafe { (&nb[0]).vbytes(32) })
}

// hex_name_into decodes a 64-digit hex name (either case) into `out`; false when `hx` is not one
@[direct_array_access]
fn hex_name_into(hx string, mut out [32]u8) bool {
	if hx.len != 64 {
		return false
	}
	for i in 0 .. 32 {
		hi := sink_hex_nibble(hx[2 * i])
		lo := sink_hex_nibble(hx[2 * i + 1])
		if hi < 0 || lo < 0 {
			return false
		}
		out[i] = u8((hi << 4) | lo)
	}
	return true
}

@[inline]
fn sink_hex_nibble(c u8) int {
	return match c {
		`0`...`9` { int(c - `0`) }
		`a`...`f` { int(c - `a`) + 10 }
		`A`...`F` { int(c - `A`) + 10 }
		else { -1 }
	}
}

const hex_digits = '0123456789abcdef'

fn encode_seqnode(level u8, children [][]u8) []u8 {
	mut b := []u8{cap: seqnode_header + children.len * 32}
	b << obj_seqnode
	b << u8(1) // version
	b << level
	put_u16(mut b, u16(children.len))
	for c in children {
		b << c[..32]
	}
	return b
}

// chunk_level groups child hashes into seq-nodes of ≤ b and returns the
// resulting node hashes (the next level up).
fn chunk_level(mut sink ObjectSink, child_hashes [][]u8, b int, level u8) [][]u8 {
	mut out := [][]u8{}
	mut i := 0
	for i < child_hashes.len {
		end := if i + b < child_hashes.len { i + b } else { child_hashes.len }
		out << sink.put_owned(encode_seqnode(level, child_hashes[i..end]))
		i = end
	}
	return out
}

// build_seqtree builds a fixed-fanout B+tree over elem_hashes (the ordered
// child element refs) and returns the root seq-node hash. The element objects
// themselves are assumed already stored in the sink.
pub fn build_seqtree(mut sink ObjectSink, elem_hashes [][]u8, fanout int) []u8 {
	b := if fanout < 2 { 2 } else { fanout }
	if elem_hashes.len == 0 {
		return sink.put_owned(encode_seqnode(0, [][]u8{})) // canonical empty leaf
	}
	mut level := chunk_level(mut sink, elem_hashes, b, 0)
	mut lvl := u8(1)
	for level.len > 1 {
		level = chunk_level(mut sink, level, b, lvl)
		lvl++
	}
	return level[0]
}

// levels_for returns the seq-node depth for n elements at fanout b.
pub fn levels_for(n int, b int) int {
	if n <= 0 {
		return 1
	}
	mut count := n
	mut levels := 0
	for {
		count = (count + b - 1) / b // ceil division
		levels++
		if count <= 1 {
			break
		}
	}
	return levels
}

// ── traversal (generic over any object getter) ────────────────────────

// Getter resolves an object by content hash (none if absent). It is the public
// read side of the object seam: getter_of() returns one, and load_document_from /
// mark_live / object_graph_stats take one, so any substrate's reader composes.
//
// An INTERFACE, not a `fn (hash []u8) ?[]u8` closure (#1381): V closures are
// mprotect'd trampolines that trap under wasm32 ("table index is out of
// bounds"), and the object getter sits on every document read — a `mem://`
// journal's head refresh reached it from the playground engine. An interface
// value dispatches through a vtable, which every target executes.
pub interface Getter {
	get(hash []u8) ?[]u8
}

fn collect_via(get Getter, node_hash []u8, mut out [][]u8) {
	payload := get.get(node_hash) or { return }
	if payload.len < seqnode_header || payload[0] != obj_seqnode {
		return
	}
	level := payload[2]
	count := int(read_u16(payload, 3))
	mut off := seqnode_header
	for _ in 0 .. count {
		if off + 32 > payload.len {
			return
		}
		child := payload[off..off + 32].clone()
		off += 32
		if level == 0 {
			out << child
		} else {
			collect_via(get, child, mut out)
		}
	}
}

// collect_flat walks the seq-tree from root like collect_via and answers the element refs in
// sequence order in ONE flat buffer, 32 B a ref — no array a hash
// (https://github.com/cx-home/cx-platform-store/issues/174: collect_via's clone a child was 1.5 MB
// of a 12,000-child load). The buffer is sized up front from the root's level and count at the
// default fanout (a store-built tree is full but for its right edge), capped at
// collect_flat_cap_refs; past that it grows. A seqnode whose count overstates its own bytes is
// refused before anything is sized from it (as cx-core-data's count_fits, cx-core-data#84): a
// root of a few dozen bytes — a peer's object as well — cannot size the buffer (judge 10:29 ET
// 12-12 on #174 piece (3)).
const collect_flat_cap_refs = 1 << 16

fn collect_flat(get Getter, root []u8) ![]u8 {
	payload := get.get(root) or { return error('cxstore: seq root ${root.hex()} not found') }
	if payload.len < seqnode_header || payload[0] != obj_seqnode {
		return error('cxstore: seq root ${root.hex()} is not a seqnode')
	}
	seqnode_count_fits(payload)!
	mut refs := int(read_u16(payload, 3))
	for _ in 0 .. int(payload[2]) {
		if refs >= collect_flat_cap_refs {
			break
		}
		refs *= default_fanout
	}
	if refs > collect_flat_cap_refs {
		refs = collect_flat_cap_refs
	}
	mut out := []u8{cap: refs * 32}
	load_depth_in()
	collect_flat_via(payload, get, mut out) or {
		load_depth_out()
		return err
	}
	load_depth_out()
	return out
}

// seqnode_count_fits refuses a seqnode whose declared count needs more bytes than follow its header
fn seqnode_count_fits(payload []u8) ! {
	count := int(read_u16(payload, 3))
	if count > (payload.len - seqnode_header) / 32 {
		return error('cxstore: seqnode count ${count} overstates its ${payload.len - seqnode_header} bytes')
	}
}

fn collect_flat_via(payload []u8, get Getter, mut out []u8) ! {
	if payload.len < seqnode_header || payload[0] != obj_seqnode {
		return error('cxstore: a seq-tree child is not a seqnode')
	}
	seqnode_count_fits(payload)!
	level := payload[2]
	count := int(read_u16(payload, 3))
	mut off := seqnode_header
	for _ in 0 .. count {
		if level == 0 {
			out << payload[off..off + 32]
		} else {
			h := payload[off..off + 32]
			child := get.get(h) or { return error('cxstore: seqnode ${h.hex()} not found') }
			load_depth_in()
			collect_flat_via(child, get, mut out) or {
				load_depth_out()
				return err
			}
			load_depth_out()
		}
		off += 32
	}
}

// collect_elements walks the seq-tree from root and returns the element refs
// in sequence order, resolving objects from the sink.
pub fn collect_elements(sink &ObjectSink, root []u8) [][]u8 {
	mut out := [][]u8{}
	collect_via(sink, root, mut out)
	return out
}

// collect_elements_from_pack walks the seq-tree from root, resolving objects
// from a persisted pack — proving the in-memory and on-disk object graphs are
// the same model (object_model.md §7).
pub fn collect_elements_from_pack(r &PackReader, root []u8) [][]u8 {
	mut out := [][]u8{}
	collect_via(r, root, mut out)
	return out
}
