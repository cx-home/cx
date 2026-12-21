@[has_globals]
module cx

// map_shape.v — shape-shared record maps (cx-private#1925, cx-core-data#46;
// RP-6 = (a)).
//
// A reader that makes many records of ONE key vector (cx-stdlib/csv's rows,
// a page of JSON objects, an SQL result) builds that vector once as a
// MapShape and makes each record a MapNode carrying its values only
// (`shape` + `vals`, `entries` empty). The map such a node denotes is the one
// whose entries are (shape.keys[i]'s key, vals[i]) in order — every
// observable reads that view: map_node() materializes it, map_get / map_has /
// map_len / map_entry_at answer it without building it.
//
// The intern is the READER's: no global table and no lock. The strict JSON
// parser keeps its shapes on its pooled scratch, across the parses that reuse
// it (parser_json_scratch.v); cx-stdlib/csv's rows make one per call. Two
// readers with equal key vectors make two shapes, which is harmless —
// nothing compares shapes, everything compares keys.

// mk_map_shape builds a shape from key entries (their values are ignored),
// or none when the vector cannot be shared: fewer than two keys, a
// declaration-only entry, a compound key, or two entries with one
// kind-qualified key (a duplicate keeps its own plain map, where the FIRST
// entry wins for a probe and both stay for iteration).
// mk_map_shape_plain_unique is mk_map_shape for keys a reader has already
// proven plain string keys, pairwise distinct (the strict JSON parser's entry
// stack after its duplicate check): the key vector copied, no hash set built —
// that set was most of a small page's shape cost (cx-private#1925: 1 KB parse
// x100k 573 -> 840 ms with it).
fn mk_map_shape_plain_unique(keys []MapEntry) &MapShape {
	mut ks := []MapEntry{len: keys.len}
	unsafe {
		mut pk := &MapEntry(ks.data)
		for i, k in keys {
			pk[i] = MapEntry{
				key_type:  k.key_type
				key_value: k.key_value
				value:     mk_null()
			}
		}
	}
	if ks.len >= map_index_threshold {
		return &MapShape{
			keys: ks
			idx:  map_build_indexes(ks)
		}
	}
	return &MapShape{
		keys: ks
	}
}

pub fn mk_map_shape(keys []MapEntry) ?&MapShape {
	if keys.len < 2 {
		return none
	}
	mut ks := []MapEntry{cap: keys.len}
	mut seen := map[string]bool{}
	for k in keys {
		if k.is_decl() || k.is_compound() {
			return none
		}
		qk := map_index_key(k)
		if qk in seen {
			return none
		}
		seen[qk] = true
		ks << MapEntry{
			key_type:  k.key_type
			key_value: k.key_value
			value:     mk_null()
		}
	}
	if ks.len >= map_index_threshold {
		return &MapShape{
			keys: ks
			idx:  map_build_indexes(ks)
		}
	}
	return &MapShape{
		keys: ks
	}
}

// mk_struct_shape is a struct column's (a chunk's) shape: mk_map_shape's, or for ONE key a
// one-key shape (cx-private#2047, TPC-H q13/q22: a load keeping one field). The two-key floor is a
// reader's sharing threshold — a one-key record is cheap as a plain map — but a chunk's records
// are made from its columns, never from maps, and the columnar passes read their shape (the
// fused load's chunk_over, a sealed copy). A declaration-only or compound key makes none.
pub fn mk_struct_shape(keys []MapEntry) ?&MapShape {
	if keys.len != 1 {
		return mk_map_shape(keys)
	}
	k := keys[0]
	if k.is_decl() || k.is_compound() {
		return none
	}
	return &MapShape{
		keys: [MapEntry{
			key_type:  k.key_type
			key_value: k.key_value
			value:     mk_null()
		}]
	}
}

// mk_map_shape_strings is mk_map_shape over string keys (a CSV header, SQL
// column names).
pub fn mk_map_shape_strings(names []string) ?&MapShape {
	mut ks := []MapEntry{cap: names.len}
	for nm in names {
		ks << mk_entry(nm, mk_null())
	}
	return mk_map_shape(ks)
}


// mk_shaped_map is the map of `shape`'s keys bound to `vals` (one per key, in
// key order). A vals length unlike the shape's is a caller bug: answered as
// the plain map of the pairs that exist, never a malformed node. The record
// holds `vals`' storage (cx-core-data#91: a pointer, its length the shape's):
// the caller never writes it after.
pub fn mk_shaped_map(shape &MapShape, vals []Node) Node {
	if isnil(shape) || vals.len != shape.keys.len {
		mut es := []MapEntry{cap: vals.len}
		if !isnil(shape) {
			for i, v in vals {
				if i >= shape.keys.len {
					break
				}
				k := shape.keys[i]
				es << MapEntry{
					key_type:  k.key_type
					key_value: k.key_value
					value:     v
				}
			}
		}
		return mk_map(es)
	}
	return mk_shaped_map_node(&ShapedMap{
		shape: shape
		vals:  unsafe { &Node(vals.data) }
	})
}

// mk_shaped_map_block is mk_shaped_map's one-allocation form, for a reader that
// writes each record's values in place (cx-core-code#242: csv:rows' row). ONE
// allocation holds the ShapedMap and its values (one node per key of `shape`,
// each null): a record is one block where it was two. The bytes a value's
// string points into stay the caller's own allocation: in the block they would
// keep the whole record alive for the one field a program keeps of it. The
// caller sets the values through block_vals before the map is read and answers
// it through mk_shaped_map_node. `shape` is never nil.
pub fn mk_shaped_map_block(shape &MapShape) &ShapedMap {
	n := shape.keys.len
	ss := (int(sizeof(ShapedMap)) + 7) & ~7
	blk := unsafe { vcalloc(ss + n * int(sizeof(Node))) }
	vp := unsafe { &Node(blk + ss) }
	for i in 0 .. n {
		unsafe {
			vp[i] = mk_null()
		}
	}
	mut m := unsafe { &ShapedMap(blk) }
	unsafe {
		*m = ShapedMap{
			shape: shape
			vals:  vp
		}
	}
	return m
}

// block_vals is the first of the values mk_shaped_map_block allocated (one per
// key of the shape), for a writer that sets them in place before the map is
// published (cx-core-data#91: the writer names no field of the block).
pub fn (m &ShapedMap) block_vals() &Node {
	return m.vals
}

// mk_shaped_map_node is the map node of a shaped map whose values are set
// (mk_shaped_map, mk_shaped_map_block): node_flag_shaped, and the contains-err
// bit its values'.
pub fn mk_shaped_map_node(m &ShapedMap) Node {
	mut f := node_flag_shaped
	for i in 0 .. m.shape.keys.len {
		if unsafe { m.vals[i] }.flags & node_flag_has_err != 0 {
			f |= node_flag_has_err
			break
		}
	}
	return Node{
		nkind: .map_node
		flags: f
		u:     NodePayload{
			p_shaped_map: m
		}
	}
}

// map_entry_views_built counts entry_view() calls in a test build only
// (`$if test`); map_shape_test holds a conversion of shaped records to zero.
__global map_entry_views_built = u64(0)

// materialized is a shape-shared map's plain entry view: a fresh MapNode the
// caller owns, its index the shape's (the positions are the same).
fn (m &ShapedMap) materialized() &MapNode {
	n := m.shape.keys.len
	mut es := []MapEntry{cap: n}
	for i in 0 .. n {
		k := m.shape.keys[i]
		es << MapEntry{
			key_type:  k.key_type
			key_value: k.key_value
			value:     unsafe { m.vals[i] }
		}
	}
	return &MapNode{
		es:  es
		idx: m.shape.idx
	}
}

// shaped_val_view_proto is the empty []Node val_view copies its header from (its
// element size and flags), made once: under -gc e a []Node{} literal allocates
// its (empty) data block every time, 9 B a read of a shared record (cx-core-data#91).
const shaped_val_view_proto = []Node{}

// val_view is the record's values as an array that reads the record's own
// storage (no copy): .nofree (the storage is the record's) and not .managed,
// its capacity its length (a push copies the values out).
@[inline]
fn (m &ShapedMap) val_view() []Node {
	// the header is copied from shaped_val_view_proto, not made from a []Node{}
	// literal: under -gc e an empty literal allocates its data block (9 B a read)
	mut a := unsafe { shaped_val_view_proto }
	unsafe {
		a.data = voidptr(m.vals)
		a.len = m.shape.keys.len
		a.cap = a.len
		a.flags.clear(.managed | .is_slice)
		a.flags.set(.nofree)
	}
	return a
}

// map_is_shaped reports whether this map value is stored shape-shared
// (node_flag_shaped, cx-core-data#91).
@[inline]
pub fn (n Node) map_is_shaped() bool {
	return n.nkind == .map_node && n.flags & node_flag_shaped != 0
}

// map_shaped_vals is a shape-shared map's values, one per key of its shape in
// key order, and empty for any other node (cx-core-data#91). Every reader
// outside this file and ast.v reads a shaped map through map_is_shaped,
// map_shape_or_nil and this, never through the record's fields. The answer
// reads the stored values, not a copy: a reader never writes it (a changed
// record is a new map, mk_shaped_map).
pub fn (n Node) map_shaped_vals() []Node {
	if !n.map_is_shaped() {
		return []Node{}
	}
	return n.shaped_map().val_view()
}

// map_len is the map's entry count, either form, without materializing.
pub fn (n Node) map_len() int {
	if n.nkind != .map_node {
		return 0
	}
	if n.flags & node_flag_shaped != 0 {
		return n.shaped_map().shape.keys.len
	}
	return n.map_raw().len()
}

// map_entry_at is the entry at position i (0 <= i < map_len()), either form.
pub fn (n Node) map_entry_at(i int) MapEntry {
	if n.map_is_shaped() {
		m := n.shaped_map()
		k := m.shape.keys[i]
		return MapEntry{
			key_type:  k.key_type
			key_value: k.key_value
			value:     unsafe { m.vals[i] }
		}
	}
	if e := map_logged_entry_at(n, i) {
		return e
	}
	return n.map_raw().entries()[i]
}

// map_value_at is the value at position i, either form.
pub fn (n Node) map_value_at(i int) Node {
	if n.map_is_shaped() {
		m := n.shaped_map()
		if i < 0 || i >= m.shape.keys.len {
			panic('map_value_at: position ${i} of a ${m.shape.keys.len}-key shaped map')
		}
		return unsafe { m.vals[i] }
	}
	if e := map_logged_entry_at(n, i) {
		return e.value
	}
	return n.map_raw().entries()[i].value
}

// map_key_entry_at is the KEY of position i as an entry (its value is not
// the map's for a shaped map — read map_value_at), either form, no copy of
// the values.
pub fn (n Node) map_key_entry_at(i int) MapEntry {
	if n.map_is_shaped() {
		return n.shaped_map().shape.keys[i]
	}
	if e := map_logged_entry_at(n, i) {
		return e
	}
	return n.map_raw().entries()[i]
}

// shaped_pos is a shaped map's key position: the shape's keys are plain
// (no declarations, no duplicates), so the first key with the image answers.
fn (m &ShapedMap) shaped_pos(key string) ?int {
	if !isnil(m.shape.idx) {
		return m.shape.idx.image_pos(key, m.shape.keys.len)
	}
	for i, k in m.shape.keys {
		if k.key_image_is(key) {
			return i
		}
	}
	return none
}
