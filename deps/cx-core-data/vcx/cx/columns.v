module cx

import os

// columns.v: shaped record lists in Arrow's columnar memory layout (cx-core-data#76; the design is
// spec/02-working/columnar.md §4, cx-private#1957).
//
// A shaped record list is a sequence of CHUNKS of at most `chunk_rows_max` records. A chunk has ONE
// key vector (the cx-private#1925 MapShape when it has one) and one Column per key, buffer for
// buffer the Arrow layout (design §4.1):
//   - integer        values in one buffer, 1, 2, 4 or 8 bytes each: the narrowest width that
//                    holds the chunk's values (chosen at seal; read back as the i64 that was put);
//   - float64        values;
//   - boolean        one bit per row;
//   - utf8           i32 offsets (len + 1) and the bytes, one ascription per column (string, date,
//                    datetime, duration, time, bytes ... every string-carried kind keeps its own);
//   - dict           indices (1, 2 or 4 bytes) into a utf8 dictionary column: atoms always (L89),
//                    other strings when the dictionary is the smaller layout (chosen at seal);
//   - decimal128     16 bytes per row, two's complement, the scale one per column;
//   - list           i32 offsets (len + 1) into a child column of the items;
//   - struct_col     one child column per key (a nested map), absent keys through presence;
//   - dense_union    i8 type ids + i32 offsets into one child per kind (a column whose rows
//                    disagree in kind; data-bin's 0x81 mixed column);
//   - nodes          whole values: anything with no columnar form (an element, a bigint, an err,
//                    a map whose keys cannot be a struct's), a dense union's catch-all child.
// The VALIDITY bitmap is set where the cell is not null, and the PRESENCE bitmap is set where the
// record has the key (design D1 (a)): absent and null stay two notions. An empty bitmap means
// every bit is set.
//
// Buffers hold no pointers. They come from malloc_noscan, so the collector never scans them (design
// §4.6), and they are 64-byte aligned, as Arrow recommends, with the allocation's base kept
// alongside. A builder grows its buffers in place across chunks and SEALS a chunk by copying each
// column into exact-size buffers, so a sealed list holds no slack.
//
// Representation, not semantics (runtime_representation.md §2): a record read from a chunk is the
// map of its present keys' values, in key order, and every observable is that map's.
//
// The design's decisions, each in its own part, so another letter changes only that part:
//   D1 (a) presence bitmap + widening shape  -> Column.present, RecordListBuilder.push_record
//   D2 (a) chunks of 65,536 rows              -> chunk_rows_max

pub const chunk_rows_max = 65536

// dict_entries_max bounds a string dictionary that is not paying, while a chunk builds (dict_push).
const dict_entries_max = 4 * chunk_rows_max

// union_kids_max bounds a dense union's typed children (an i8 type id); a value that would need
// another child goes to the catch-all `nodes` child.
const union_kids_max = 120

pub enum ColKind as u8 {
	null_col // no non-null, present value yet: every row is null or absent
	integer
	float64
	boolean
	utf8
	dict
	decimal128
	list
	struct_col
	dense_union
	nodes
}

// ── buffers ──────────────────────────────────────────────────────────────────

// ColBuf is one 64-byte-aligned, pointer-free buffer.
struct ColBuf {
mut:
	base &u8 = unsafe { nil } // the allocation, kept so the block is reachable from its start
	p    &u8 = unsafe { nil } // base rounded up to 64 bytes
	cap  int // bytes usable from p
}

fn colbuf_alloc(n int) ColBuf {
	if n <= 0 {
		return ColBuf{}
	}
	// Padded to a multiple of 64 bytes (Arrow's recommendation): a kernel reads whole lines.
	m := (n + 63) & ~63
	base := unsafe { malloc_noscan(isize(m + 64)) }
	p := unsafe { &u8((u64(base) + 63) & ~u64(63)) }
	// columnar.md §4.1: a new buffer reads zero, each byte zeroed once. vgc's malloc_noscan answers
	// zeroed memory (vgc_alloc_large writes a large block's zeros itself), and a second fill here
	// wrote every byte of a gathered column twice: a quarter of a 9M-row join's samples were bzero
	// (cx-core-code#164). Other collectors' malloc_noscan does not zero.
	$if !vgc ? {
		unsafe { vmemset(p, 0, m) }
	}
	return ColBuf{
		base: base
		p:    p
		cap:  m
	}
}

// colbuf_copy is an exact-size sealed copy of the first `n` bytes of `src`.
fn colbuf_copy(src ColBuf, n int) ColBuf {
	if n <= 0 || src.cap == 0 {
		return ColBuf{}
	}
	b := colbuf_alloc(n)
	unsafe { vmemcpy(b.p, src.p, n) }
	return b
}

// grow makes room for `need` bytes, keeping the first `used` bytes; capacity doubles.
fn (mut b ColBuf) grow(used int, need int) {
	if need <= b.cap {
		return
	}
	mut c := if b.cap < 256 { 256 } else { b.cap }
	for c < need {
		c *= 2
	}
	nb := colbuf_alloc(c)
	if used > 0 {
		unsafe { vmemcpy(nb.p, b.p, used) }
	}
	b = nb
}

@[inline]
fn bit_get(p &u8, i int) bool {
	return unsafe { p[i >> 3] } & (u8(1) << u8(i & 7)) != 0
}

@[inline]
fn bit_set(p &u8, i int, v bool) {
	unsafe {
		if v {
			p[i >> 3] |= u8(1) << u8(i & 7)
		} else {
			p[i >> 3] &= ~(u8(1) << u8(i & 7))
		}
	}
}

fn bitmap_bytes(rows int) int {
	return (rows + 7) >> 3
}

// mark_bit sets row `i` of a lazily allocated bitmap whose unset rows default to `dflt`. The
// bitmap is created, all `dflt`, on the first row that differs, sized for `rows_cap` rows.
fn mark_bit(mut b ColBuf, i int, v bool, dflt bool) {
	if b.cap == 0 {
		if v == dflt {
			return
		}
		b = colbuf_alloc(bitmap_bytes(chunk_rows_max))
		if dflt {
			unsafe { vmemset(b.p, 0xff, b.cap) }
		}
	} else if bitmap_bytes(i + 1) > b.cap {
		// A list's child column can pass chunk_rows_max rows: grow, the new bytes `dflt`.
		old := b.cap
		b.grow(old, bitmap_bytes(i + 1))
		if dflt {
			unsafe { vmemset(&u8(b.p) + old, 0xff, b.cap - old) }
		}
	}
	bit_set(b.p, i, v)
}

// ── the kind a value takes ───────────────────────────────────────────────────

// key_raw is a map key's exact identity for a column lookup: its kind and its image as written.
// Two keys a map tells apart by image are two columns, so every record reads back byte for byte.
fn key_raw(e MapEntry) string {
	return '${int(e.key_type)}\x00${scalar_value_str(e.key_value)}'
}

fn key_same(a MapEntry, b MapEntry) bool {
	return a.key_type == b.key_type
		&& scalar_value_str(a.key_value) == scalar_value_str(b.key_value)
}

// struct_able reports whether a map can be a struct row: plain keys (no declaration-only entry,
// no compound key), pairwise distinct as written.
fn struct_able(v Node) bool {
	n := v.map_len()
	if n > 64 {
		mut seen := map[string]bool{}
		for i in 0 .. n {
			e := v.map_entry_at(i)
			if e.is_decl() || e.is_compound() {
				return false
			}
			k := key_raw(e)
			if k in seen {
				return false
			}
			seen[k] = true
		}
		return true
	}
	for i in 0 .. n {
		e := v.map_entry_at(i)
		if e.is_decl() || e.is_compound() {
			return false
		}
		for j in 0 .. i {
			if key_same(v.map_entry_at(j), e) {
				return false
			}
		}
	}
	return true
}

// ValKind is the column kind a value takes, its ascription and (decimal128) its scale.
struct ValKind {
	kind  ColKind
	stype ScalarType
	scale i32
}

fn vkind(k ColKind, t ScalarType, scale i32) ValKind {
	return ValKind{
		kind:  k
		stype: t
		scale: scale
	}
}

// val_kind answers the column a non-null value can live in. A scalar carrying a header flag
// (a bigint, a declaration placeholder) has no columnar form; a decimal held as its fixed point
// (cx-core-data#75) is a decimal128 cell.
fn val_kind(v Node) ValKind {
	match v.nkind {
		.scalar_node {
			if v.flags == node_flag_dec && v.skind == .decimal_type {
				return vkind(.decimal128, .decimal_type, unsafe { v.u.d.scale })
			}
			if v.flags != 0 {
				return vkind(.nodes, .invalid_type, 0)
			}
			match scalar_type_payload_kind(v.skind) {
				.int_kind { return vkind(.integer, v.skind, 0) }
				.float_kind { return vkind(.float64, v.skind, 0) }
				.bool_kind { return vkind(.boolean, v.skind, 0) }
				.null_kind { return vkind(.null_col, v.skind, 0) }
				.string_kind { return vkind(.utf8, v.skind, 0) }
			}
		}
		.array_node {
			return vkind(.list, .invalid_type, 0)
		}
		.map_node {
			if struct_able(v) {
				return vkind(.struct_col, .invalid_type, 0)
			}
			return vkind(.nodes, .invalid_type, 0)
		}
		else {
			return vkind(.nodes, .invalid_type, 0)
		}
	}
}

// is_plain_null: a null with no header flag (a declaration placeholder is not one).
@[inline]
fn is_plain_null(v Node) bool {
	return v.nkind == .scalar_node && v.flags == 0 && v.is_null()
}

// ── Column ───────────────────────────────────────────────────────────────────

// Column is one key's values across a chunk's rows.
@[heap]
pub struct Column {
mut:
	// over_id: a column_over column's stamp — nonzero and its own, so the arrow module's import
	// registry can tell the column from another object in its slot. It is the FIRST word: the
	// collector fills or zeroes every scan slot it hands out, so whatever now occupies a slot
	// over this address has written this word; a later field can lie past a smaller occupant, in
	// bytes nobody has written since (cx-core-data#100)
	over_id u64
	kind    ColKind
	stype   ScalarType = .string_type // integer/float/boolean/utf8/dict: the one ascription
	width   int        = 8            // integer: bytes per value; dict: bytes per index
	scale   i32 // decimal128
	len     int
	data    ColBuf // values, bits, utf8/list offsets, dict indices, union type ids
	offs    ColBuf // dense union: i32 offsets into the child
	bytes   ColBuf // utf8 bytes
	nbytes  int
	valid   ColBuf // validity bitmap; empty = every row valid
	present ColBuf // presence bitmap; empty = every row present
	nulls   int
	absent  int
	dict    &Column = unsafe { nil } // dict: the values (utf8, no nulls, the column's ascription)
	child   &Column = unsafe { nil } // list: the items
	keys    []MapEntry // struct: the field keys (values unused)
	fields  []&Column  // struct: one per key
	shape   &MapShape = unsafe { nil } // struct (sealed): the keys' MapShape, when they make one
	kids    []&Column // dense union: the children
	nodes   []Node    // nodes: the values
	// building only
	sealed     bool
	dmap       map[string]int // dict: value -> index
	kidx       map[string]int // struct: key_raw -> field (wide structs)
	last_shape &MapShape = unsafe { nil } // struct: a shape whose keys are exactly `keys`
	imin       i64
	imax       i64
	// dict: the list's dictionary carries from chunk to chunk (reset keeps `dict` and `dmap`), as
	// pandas' categoricals are one dictionary per column. lrows counts the rows sealed under it,
	// lplain the utf8 bytes those rows and the open chunk's would hold as plain strings (the seal's
	// cost rule); dict_off: the column left the dictionary for the rest of the list.
	lrows    i64
	lplain   i64
	dict_off bool
	// ibounds: imin / imax are a sealed int column's bounds (they hold 0 and every value), kept
	// from its seal (int_bounds)
	ibounds bool
	// foreign: the buffers are another owner's (an Arrow import, a mapped IPC file; columns_over.v)
	// — a string read from them is copied, so no value outlives the column that keeps them
	foreign bool
	// seq: a list column whose rows read as sequences, not arrays (column_of_tuples: a tuple
	// group key, cx-core-code#162)
	seq bool
}

pub fn (c &Column) kind() ColKind {
	return c.kind
}

pub fn (c &Column) len() int {
	return c.len
}

pub fn (c &Column) null_count() int {
	return c.nulls
}

pub fn (c &Column) absent_count() int {
	return c.absent
}

// width answers an integer column's bytes per value, or a dict column's bytes per index.
pub fn (c &Column) width() int {
	return c.width
}

pub fn (c &Column) scalar_type() ScalarType {
	return c.stype
}

// values_ptr is the start of the values (offsets, indices, type ids) buffer: 64-byte aligned, nil
// while empty.
pub fn (c &Column) values_ptr() voidptr {
	return c.data.p
}

// int_bounds answers a sealed int column's bounds: lo <= every value <= hi, and lo <= 0 <= hi (the
// range its width was picked from) — or none when the column does not keep them.
pub fn (c &Column) int_bounds() ?(i64, i64) {
	if c.kind != .integer || !c.ibounds {
		return none
	}
	return c.imin, c.imax
}

// dictionary answers a dict column's values column.
pub fn (c &Column) dictionary() ?&Column {
	if c.kind != .dict || isnil(c.dict) {
		return none
	}
	return c.dict
}

// children answers a struct column's fields, or a dense union's children.
pub fn (c &Column) children() []&Column {
	if c.kind == .dense_union {
		return c.kids
	}
	return c.fields
}

// buffer_bytes is the memory the column's buffers hold (sealed: exactly what the layout needs,
// padded to 64 bytes), its children's included. Whole values of a `nodes` column count 24 B each.
pub fn (c &Column) buffer_bytes() i64 {
	mut n := i64(c.data.cap + c.offs.cap + c.bytes.cap + c.valid.cap + c.present.cap)
	n += i64(c.nodes.len) * i64(sizeof(Node))
	if !isnil(c.dict) {
		n += c.dict.buffer_bytes()
	}
	if !isnil(c.child) {
		n += c.child.buffer_bytes()
	}
	for f in c.fields {
		n += f.buffer_bytes()
	}
	for k in c.kids {
		n += k.buffer_bytes()
	}
	return n
}

@[inline]
fn (c &Column) is_present(i int) bool {
	return c.present.cap == 0 || bit_get(c.present.p, i)
}

@[inline]
fn (c &Column) is_valid(i int) bool {
	return c.valid.cap == 0 || bit_get(c.valid.p, i)
}

// int_at reads row i of an integer column (or index i of a dict column) at its width.
@[inline]
fn (c &Column) int_at(i int) i64 {
	return match c.width {
		1 { i64(unsafe { &i8(c.data.p)[i] }) }
		2 { i64(unsafe { &i16(c.data.p)[i] }) }
		4 { i64(unsafe { &i32(c.data.p)[i] }) }
		else { unsafe { &i64(c.data.p)[i] } }
	}
}

// dict_index is row i's index into the dictionary of a dict column (a kernel reads it).
pub fn (c &Column) dict_index(i int) int {
	return c.idx_at(i)
}

// text_at is row i's string in a utf8 column, or entry i of a dictionary: a view of the column's
// bytes (no copy), valid while the column is.
pub fn (c &Column) text_at(i int) string {
	return c.str_at(i)
}

// int_value is row i of an integer column, widened (a kernel reads it).
pub fn (c &Column) int_value(i int) i64 {
	return c.int_at(i)
}

// float_value is row i of a float64 column.
pub fn (c &Column) float_value(i int) f64 {
	return unsafe { &f64(c.data.p)[i] }
}

// cell is row i as the record reads it (present rows; node form at the boundary).
pub fn (c &Column) cell(i int) Node {
	return c.cell_node(i)
}

// present_at reports whether row i's record has the column's key (design D1 (a)); valid_at
// whether a present cell is not null. A null-only column has no valid cell. A kernel reads the two
// notions from the bitmaps with no node per cell (cx-core-code#168's missing values).
pub fn (c &Column) present_at(i int) bool {
	return c.is_present(i)
}

pub fn (c &Column) valid_at(i int) bool {
	return c.kind != .null_col && c.is_valid(i)
}

// all_valid reports whether every row of the column is present and not null (no bitmap set).
pub fn (c &Column) all_valid() bool {
	return c.nulls == 0 && c.absent == 0
}

// idx_at reads index i of a dict column (unsigned).
@[inline]
fn (c &Column) idx_at(i int) int {
	return match c.width {
		1 { int(unsafe { c.data.p[i] }) }
		2 { int(unsafe { &u16(c.data.p)[i] }) }
		else { int(unsafe { &u32(c.data.p)[i] }) }
	}
}

fn (c &Column) str_at(i int) string {
	offs := unsafe { &i32(c.data.p) }
	a := unsafe { offs[i] }
	z := unsafe { offs[i + 1] }
	if c.foreign {
		return if z == a { '' } else { unsafe { tos(&u8(c.bytes.p) + a, int(z - a)) }.clone() }
	}
	// The cell's string points into the bytes buffer: no copy, and the block stays live through
	// the interior pointer.
	return if z == a { '' } else { unsafe { tos(&u8(c.bytes.p) + a, int(z - a)) } }
}

// cell_node reads row `i` as a Node. The caller has checked presence.
fn (c &Column) cell_node(i int) Node {
	match c.kind {
		.nodes {
			return c.nodes[i]
		}
		.dense_union {
			k := c.kids[int(unsafe { c.data.p[i] })]
			return k.cell_node(int(unsafe { &i32(c.offs.p)[i] }))
		}
		.null_col {
			return mk_null()
		}
		else {}
	}

	if !c.is_valid(i) {
		return mk_null()
	}
	match c.kind {
		.integer {
			return Node{
				nkind: .scalar_node
				skind: c.stype
				u:     NodePayload{
					i: c.int_at(i)
				}
			}
		}
		.float64 {
			return Node{
				nkind: .scalar_node
				skind: c.stype
				u:     NodePayload{
					f: unsafe { &f64(c.data.p)[i] }
				}
			}
		}
		.boolean {
			return Node{
				nkind: .scalar_node
				skind: c.stype
				u:     NodePayload{
					b: bit_get(c.data.p, i)
				}
			}
		}
		.utf8 {
			return Node{
				nkind: .scalar_node
				skind: c.stype
				u:     NodePayload{
					s: c.str_at(i)
				}
			}
		}
		.dict {
			return c.dict.cell_node(c.idx_at(i))
		}
		.decimal128 {
			lo := unsafe { &u64(c.data.p)[2 * i] }
			hi := unsafe { &u64(c.data.p)[2 * i + 1] }
			neg := hi >> 63 != 0
			return mk_decimal_fix(DecFix{
				neg:   neg
				scale: c.scale
				mant:  if neg { ~lo + 1 } else { lo }
			})
		}
		.list {
			offs := unsafe { &i32(c.data.p) }
			a := int(unsafe { offs[i] })
			z := int(unsafe { offs[i + 1] })
			mut items := []Node{cap: z - a}
			for k in a .. z {
				items << c.child.cell_node(k)
			}
			if c.seq {
				return mk_element(Element{
					name:  marker_seq_name
					items: items
				})
			}
			return mk_array_node(ArrayNode{
				items: items
			})
		}
		.struct_col {
			return c.struct_row(i)
		}
		else {
			return mk_null()
		}
	}
}

// struct_row answers row i of a struct column (or a chunk) as the map of its present fields, in
// key order: the shaped map of the keys' shape when every field is present.
fn (c &Column) struct_row(i int) Node {
	mut vals := []Node{cap: c.fields.len}
	mut all := true
	for f in c.fields {
		if f.is_present(i) {
			vals << f.cell_node(i)
		} else {
			all = false
			vals << mk_null()
		}
	}
	if all && !isnil(c.shape) {
		return mk_shaped_map_exact(c.shape, vals)
	}
	mut es := []MapEntry{cap: vals.len}
	for j, k in c.keys {
		if c.fields[j].is_present(i) {
			es << MapEntry{
				key_type:  k.key_type
				key_value: k.key_value
				value:     vals[j]
			}
		}
	}
	return mk_map(es)
}

// mk_shaped_map_exact is the shaped map of `vals` with every propagated bit of its values (the
// bits mk_map would compute over the same entries; a shape's keys are plain, so none is compound).
fn mk_shaped_map_exact(shape &MapShape, vals []Node) Node {
	m := &ShapedMap{
		shape: shape
		vals:  unsafe { &Node(vals.data) }
	}
	return Node{
		nkind: .map_node
		flags: nodes_flags(vals) | node_flag_shaped
		u:     NodePayload{
			p_shaped_map: m
		}
	}
}

// ── building ─────────────────────────────────────────────────────────────────

// first_typed turns a column that has held only nulls and absences into one of kind `vk` at its
// first value: the earlier rows read as null, through the validity bitmap.
fn (mut c Column) first_typed(vk ValKind) {
	c.kind = vk.kind
	c.stype = vk.stype
	c.scale = vk.scale
	n := c.len
	match vk.kind {
		.integer {
			c.width = 8
			c.imin = 0
			c.imax = 0
			c.data.grow(0, (n + 1) * 8)
			unsafe { vmemset(c.data.p, 0, (n + 1) * 8) }
		}
		.float64 {
			c.data.grow(0, (n + 1) * 8)
			unsafe { vmemset(c.data.p, 0, (n + 1) * 8) }
		}
		.boolean {
			c.data.grow(0, bitmap_bytes(chunk_rows_max))
			unsafe { vmemset(c.data.p, 0, c.data.cap) }
		}
		.utf8 {
			if vk.stype == .atom_type || (!c.dict_off && n < chunk_rows_max) {
				// Atoms are a dictionary by construction (L89); other strings start as one and
				// leave it when it stops paying (the seal's cost rule, sealed_copy). The list's
				// dictionary carries from the chunk before (reset).
				c.kind = .dict
				c.width = 4
				c.data.grow(0, (n + 1) * 4)
				unsafe { vmemset(c.data.p, 0, (n + 1) * 4) }
				if isnil(c.dict) || c.dict.stype != vk.stype {
					mut d := &Column{
						kind:  .utf8
						stype: vk.stype
					}
					d.data.grow(0, 64 * 4)
					unsafe { vmemset(d.data.p, 0, 4) }
					c.dict = d
					c.dmap = map[string]int{}
					c.lrows = 0
					c.lplain = 0
				}
			} else {
				c.data.grow(0, (n + 2) * 4)
				unsafe { vmemset(c.data.p, 0, (n + 2) * 4) }
				c.nbytes = 0
			}
		}
		.decimal128 {
			c.data.grow(0, (n + 1) * 16)
			unsafe { vmemset(c.data.p, 0, (n + 1) * 16) }
		}
		.list {
			c.data.grow(0, (n + 2) * 4)
			unsafe { vmemset(c.data.p, 0, (n + 2) * 4) }
			c.child = &Column{}
		}
		.struct_col {
			c.keys = []MapEntry{}
			c.fields = []&Column{}
			c.kidx = map[string]int{}
			c.last_shape = unsafe { nil }
		}
		.nodes {
			mut ns := []Node{cap: 64}
			for _ in 0 .. n {
				ns << mk_null()
			}
			c.nodes = ns
			return
		}
		else {}
	}

	for i in 0 .. n {
		mark_bit(mut c.valid, i, false, true)
	}
}

// accepts reports whether a non-null value of kind `vk` (the value `v`) fits this typed column.
fn (c &Column) accepts(vk ValKind, v Node) bool {
	return match c.kind {
		.integer, .float64, .boolean { vk.kind == c.kind && vk.stype == c.stype }
		.utf8, .dict { vk.kind == .utf8 && vk.stype == c.stype }
		.decimal128 { vk.kind == .decimal128 && vk.scale == c.scale }
		.list { vk.kind == .list }
		.struct_col { vk.kind == .struct_col && c.struct_fits(v) }
		.nodes { true }
		else { false }
	}
}

// push appends one row: `v` when `present`, else an absence.
fn (mut c Column) push(v Node, present bool) {
	i := c.len
	mark_bit(mut c.present, i, present, true)
	if !present {
		c.absent++
	}
	if c.kind == .dense_union {
		if present && is_plain_null(v) {
			c.nulls++
		}
		c.union_push(if present { v } else { mk_null() })
		c.len++
		return
	}
	if c.kind == .nodes {
		if present && is_plain_null(v) {
			c.nulls++
		}
		c.nodes << if present { v } else { mk_null() }
		c.len++
		return
	}
	if !present || is_plain_null(v) {
		if present {
			c.nulls++
		}
		if c.kind != .null_col {
			mark_bit(mut c.valid, i, false, true)
			c.put_zero(i)
		}
		c.len++
		return
	}
	vk := val_kind(v)
	if c.kind == .null_col {
		c.first_typed(vk)
		if c.kind == .nodes {
			c.nodes << v
			c.len++
			return
		}
	} else if !c.accepts(vk, v) {
		c.to_union()
		c.union_push(v)
		c.len++
		return
	}
	if c.valid.cap != 0 {
		mark_bit(mut c.valid, i, true, true)
	}
	c.put_value(i, v)
	c.len++
}

fn (mut c Column) put_value(i int, v Node) {
	match c.kind {
		.integer {
			x := unsafe { v.u.i }
			c.data.grow(i * 8, (i + 1) * 8)
			unsafe {
				&i64(c.data.p)[i] = x
			}
			if x < c.imin {
				c.imin = x
			}
			if x > c.imax {
				c.imax = x
			}
		}
		.float64 {
			c.data.grow(i * 8, (i + 1) * 8)
			unsafe {
				&f64(c.data.p)[i] = v.u.f
			}
		}
		.boolean {
			c.data.grow(bitmap_bytes(i), bitmap_bytes(i + 1))
			bit_set(c.data.p, i, unsafe { v.u.b })
		}
		.utf8 {
			c.utf8_push(i, unsafe { v.u.s })
		}
		.dict {
			c.dict_push(i, unsafe { v.u.s })
		}
		.decimal128 {
			d := unsafe { v.u.d }
			mut lo := d.mant
			mut hi := u64(0)
			if d.neg && d.mant != 0 {
				lo = ~d.mant + 1
				hi = ~u64(0)
			}
			c.data.grow(i * 16, (i + 1) * 16)
			unsafe {
				&u64(c.data.p)[2 * i] = lo
				&u64(c.data.p)[2 * i + 1] = hi
			}
		}
		.list {
			mut ch := c.child
			n := v.array_node().items.len
			for it in v.array_node().items {
				ch.push(it, true)
			}
			c.data.grow((i + 1) * 4, (i + 2) * 4)
			prev := unsafe { &i32(c.data.p)[i] }
			unsafe {
				&i32(c.data.p)[i + 1] = prev + i32(n)
			}
		}
		.struct_col {
			c.struct_push(v)
		}
		else {}
	}
}

fn (mut c Column) utf8_push(i int, s string) {
	c.data.grow((i + 1) * 4, (i + 2) * 4)
	c.bytes.grow(c.nbytes, c.nbytes + s.len)
	if s.len > 0 {
		unsafe { vmemcpy(&u8(c.bytes.p) + c.nbytes, s.str, s.len) }
	}
	c.nbytes += s.len
	unsafe {
		&i32(c.data.p)[i + 1] = i32(c.nbytes)
	}
}

// dict_push appends the index of `s`, adding it to the dictionary when new. Whether a string
// column (not atoms) stays a dictionary is the seal's cost rule over the whole list so far
// (sealed_copy); here a dictionary only stops when it passes dict_entries_max entries and half the
// list's rows, so a column of unique strings never holds more than that in its map.
fn (mut c Column) dict_push(i int, s string) {
	c.lplain += s.len
	mut ix := c.dmap[s] or { -1 }
	if ix < 0 {
		ix = c.dict.len
		if c.stype != .atom_type && ix >= dict_entries_max && i64(ix) * 2 > c.lrows + i64(i) {
			c.dict_to_utf8()
			c.dict_off = true
			c.utf8_push(i, s)
			return
		}
		c.dmap[s.clone()] = ix
		mut d := c.dict
		d.utf8_push(ix, s)
		d.len++
	}
	c.data.grow(i * 4, (i + 1) * 4)
	unsafe {
		&u32(c.data.p)[i] = u32(ix)
	}
}

// dict_to_utf8 rewrites a building dict column's rows as plain offsets + bytes.
fn (mut c Column) dict_to_utf8() {
	n := c.len
	mut nc := Column{
		kind:  .utf8
		stype: c.stype
	}
	nc.data.grow(0, (n + 2) * 4)
	unsafe { vmemset(nc.data.p, 0, 4) }
	for i in 0 .. n {
		s := if c.is_valid(i) && c.is_present(i) {
			c.dict.str_at(int(unsafe { &u32(c.data.p)[i] }))
		} else {
			''
		}
		nc.utf8_push(i, s)
	}
	c.kind = .utf8
	c.width = 8
	c.data = nc.data
	c.bytes = nc.bytes
	c.nbytes = nc.nbytes
	c.dict = unsafe { nil }
	c.dmap = map[string]int{}
}

// put_zero fills row `i`'s value slot of a typed column for a null or an absence (the Arrow
// convention: a masked slot holds zero, a string or list slot is empty, a struct's fields absent).
fn (mut c Column) put_zero(i int) {
	match c.kind {
		.integer, .float64 {
			c.data.grow(i * 8, (i + 1) * 8)
			unsafe {
				&i64(c.data.p)[i] = 0
			}
		}
		.boolean {
			c.data.grow(bitmap_bytes(i), bitmap_bytes(i + 1))
			bit_set(c.data.p, i, false)
		}
		.utf8, .list {
			c.data.grow((i + 1) * 4, (i + 2) * 4)
			prev := unsafe { &i32(c.data.p)[i] }
			unsafe {
				&i32(c.data.p)[i + 1] = if c.kind == .utf8 { i32(c.nbytes) } else { prev }
			}
		}
		.dict {
			c.data.grow(i * 4, (i + 1) * 4)
			unsafe {
				&u32(c.data.p)[i] = 0
			}
		}
		.decimal128 {
			c.data.grow(i * 16, (i + 1) * 16)
			unsafe {
				&u64(c.data.p)[2 * i] = 0
				&u64(c.data.p)[2 * i + 1] = 0
			}
		}
		.struct_col {
			for mut f in c.fields {
				f.push(mk_null(), false)
			}
		}
		else {}
	}
}

// ── struct rows ──────────────────────────────────────────────────────────────

fn (c &Column) field_of(e MapEntry) int {
	if c.keys.len > 8 {
		return c.kidx[key_raw(e)] or { -1 }
	}
	for j, k in c.keys {
		if key_same(k, e) {
			return j
		}
	}
	return -1
}

// struct_fits reports whether map `v` (struct_able) reads back from this struct's keys: its keys
// that the struct has come in the struct's order, and its new keys, if any, come after them all
// (they are appended).
fn (c &Column) struct_fits(v Node) bool {
	if !isnil(c.last_shape) && v.map_shape_or_nil() == c.last_shape {
		return true
	}
	mut last := -1
	mut fresh := false
	for i in 0 .. v.map_len() {
		j := c.field_of(v.map_entry_at(i))
		if j < 0 {
			fresh = true
			continue
		}
		if fresh || j <= last {
			return false
		}
		last = j
	}
	return true
}

fn (mut c Column) add_field(e MapEntry) int {
	j := c.keys.len
	c.keys << MapEntry{
		key_type:  e.key_type
		key_value: e.key_value
		value:     mk_null()
	}
	if c.keys.len > 8 {
		if c.kidx.len == 0 {
			for x, k in c.keys {
				c.kidx[key_raw(k)] = x
			}
		} else {
			c.kidx[key_raw(e)] = j
		}
	}
	mut f := &Column{}
	for _ in 0 .. c.len {
		f.push(mk_null(), false)
	}
	c.fields << f
	c.last_shape = unsafe { nil }
	return j
}

// struct_push appends map `v`, which struct_fits: each key's value to its field (new keys become
// fields that read absent for every earlier row; design D1 (a)), every other field absent.
fn (mut c Column) struct_push(v Node) {
	sh := v.map_shape_or_nil()
	if !isnil(sh) && sh == c.last_shape {
		for j, x in v.map_shaped_vals() {
			c.fields[j].push(x, true)
		}
		return
	}
	n := v.map_len()
	if n == c.keys.len {
		mut same := true
		for i in 0 .. n {
			if !key_same(c.keys[i], v.map_entry_at(i)) {
				same = false
				break
			}
		}
		if same {
			for i in 0 .. n {
				c.fields[i].push(v.map_value_at(i), true)
			}
			if !isnil(sh) {
				c.last_shape = sh
			}
			return
		}
	}
	mut got := []bool{len: c.keys.len}
	for i in 0 .. n {
		e := v.map_entry_at(i)
		mut j := c.field_of(e)
		if j < 0 {
			j = c.add_field(e)
			got << false
		}
		c.fields[j].push(e.value, true)
		got[j] = true
	}
	for j, g in got {
		if !g {
			c.fields[j].push(mk_null(), false)
		}
	}
}

// ── dense union ──────────────────────────────────────────────────────────────

// to_union rewrites a typed column as a dense union: its rows so far go to their kinds' children.
// The presence bitmap and the counts stay.
fn (mut c Column) to_union() {
	old := *c
	c.kind = .dense_union
	c.data = ColBuf{}
	c.offs = ColBuf{}
	c.bytes = ColBuf{}
	c.nbytes = 0
	c.valid = ColBuf{}
	c.dict = unsafe { nil }
	c.child = unsafe { nil }
	c.keys = []MapEntry{}
	c.fields = []&Column{}
	c.kids = []&Column{}
	c.nodes = []Node{}
	c.dmap = map[string]int{}
	c.kidx = map[string]int{}
	c.last_shape = unsafe { nil }
	c.len = 0
	for i in 0 .. old.len {
		c.union_push(if old.is_present(i) { old.cell_node(i) } else { mk_null() })
		c.len++
	}
}

// union_kid answers the child a value goes to: one per scalar kind and ascription (and decimal
// scale); lists, maps and everything with no columnar form share the catch-all `nodes` child.
fn (mut c Column) union_kid(v Node) int {
	mut want := ColKind.nodes
	mut vk := vkind(.nodes, .invalid_type, 0)
	if is_plain_null(v) {
		want = .null_col
	} else {
		vk = val_kind(v)
		if vk.kind in [.integer, .float64, .boolean, .utf8, .decimal128] {
			want = vk.kind
		}
	}
	for k, kid in c.kids {
		match want {
			.null_col {
				if kid.kind == .null_col {
					return k
				}
			}
			.nodes {
				if kid.kind == .nodes {
					return k
				}
			}
			else {
				if kid.kind != .null_col && kid.kind != .nodes && kid.accepts(vk, v) {
					return k
				}
			}
		}
	}
	if c.kids.len >= union_kids_max && want != .null_col {
		for k, kid in c.kids {
			if kid.kind == .nodes {
				return k
			}
		}
		want = .nodes
	}
	mut kid := &Column{}
	if want == .nodes {
		kid.kind = .nodes
	} else if want != .null_col {
		kid.first_typed(vk)
	}
	c.kids << kid
	return c.kids.len - 1
}

fn (mut c Column) union_push(v Node) {
	i := c.len
	k := c.union_kid(v)
	mut kid := c.kids[k]
	off := kid.len
	kid.push(v, true)
	c.data.grow(i, i + 1)
	c.offs.grow(i * 4, (i + 1) * 4)
	unsafe {
		c.data.p[i] = u8(k)
		&i32(c.offs.p)[i] = i32(off)
	}
}

// ── sealing ──────────────────────────────────────────────────────────────────

// dict_rule_short (CX_DICT_RULE_SHORT=1): the seal's cost rule is judged on any seal, a short
// first piece's included — the rule before cx-core-code#270's slice 1, kept for a measurement's off arm.
const dict_rule_short = os.getenv('CX_DICT_RULE_SHORT') == '1'

// sealed_copy answers the column with exact-size buffers: an integer column at the narrowest
// width that holds its values, a string column as a dictionary only when that is smaller. The
// building column is left as it was (reset() empties it for the next chunk).
fn (c &Column) sealed_copy() &Column {
	return c.sealed_copy_at(false)
}

// sealed_copy_at is sealed_copy; `end`: this seal is the last of its column (a load range's last
// piece), so a string column's dictionary cost rule is judged on it however few rows the column
// had — a short first piece of a long range keeps the dictionary (slice 1), a range that ends
// short is judged on all of its rows (cx-core-code#270 R1).
fn (c &Column) sealed_copy_at(end bool) &Column {
	n := c.len
	mut s := &Column{
		kind:    c.kind
		stype:   c.stype
		width:   c.width
		scale:   c.scale
		len:     n
		nulls:   c.nulls
		absent:  c.absent
		valid:   colbuf_copy(c.valid, bitmap_bytes(n))
		present: colbuf_copy(c.present, bitmap_bytes(n))
		sealed:  true
	}
	match c.kind {
		.integer {
			w := int_width(c.imin, c.imax)
			s.width = w
			// the bounds the width was picked from stay with the chunk (int_bounds): a reader
			// takes a key's code span from its chunks with no pass over the values
			s.imin = c.imin
			s.imax = c.imax
			s.ibounds = true
			s.data = colbuf_alloc(n * w)
			for i in 0 .. n {
				x := unsafe { &i64(c.data.p)[i] }
				unsafe {
					match w {
						1 { &i8(s.data.p)[i] = i8(x) }
						2 { &i16(s.data.p)[i] = i16(x) }
						4 { &i32(s.data.p)[i] = i32(x) }
						else { &i64(s.data.p)[i] = x }
					}
				}
			}
		}
		.float64 {
			s.data = colbuf_copy(c.data, n * 8)
		}
		.boolean {
			s.data = colbuf_copy(c.data, bitmap_bytes(n))
		}
		.utf8 {
			s.data = colbuf_copy(c.data, (n + 1) * 4)
			s.bytes = colbuf_copy(c.bytes, c.nbytes)
			s.nbytes = c.nbytes
		}
		.dict {
			d := c.dict
			w := if d.len <= 256 {
				1
			} else if d.len <= 65536 {
				2
			} else {
				4
			}
			// The cost rule, over every row sealed under this dictionary and this chunk's: the
			// indices and the dictionary against offsets and bytes. A column that stops paying
			// seals this chunk as utf8 and leaves the dictionary for the rest of the list. It is
			// judged only once the dictionary has had a full chunk of rows (chunk_rows_max): on a
			// load's short first piece (some 5,000 rows) nearly every value is new and the plain
			// form wins, where over a chunk and over the column the dictionary does
			// (cx-core-code#270: H2O id3, 100,000 values in 1e7 rows — 899 KB against 1,048 KB
			// a chunk, 42 MB against 160 MB the column). A shorter seal keeps the dictionary; a
			// column of unique values still leaves it at dict_entries_max (dict_push).
			rows := c.lrows + i64(n)
			dict_cost := rows * i64(w) + i64(d.len + 1) * 4 + i64(d.nbytes)
			plain := c.lplain + (rows + 1) * 4
			if c.stype != .atom_type && (rows >= chunk_rows_max || end || dict_rule_short) && plain < dict_cost {
				unsafe {
					mut mc := &Column(c)
					mc.dict_off = true
				}
				mut u := Column{
					kind:  .utf8
					stype: c.stype
				}
				u.data.grow(0, (n + 2) * 4)
				for i in 0 .. n {
					str := if c.is_valid(i) && c.is_present(i) {
						d.str_at(int(unsafe { &u32(c.data.p)[i] }))
					} else {
						''
					}
					u.utf8_push(i, str)
				}
				s.kind = .utf8
				s.width = 8
				s.data = colbuf_copy(u.data, (n + 1) * 4)
				s.bytes = colbuf_copy(u.bytes, u.nbytes)
				s.nbytes = u.nbytes
			} else {
				s.width = w
				s.data = colbuf_alloc(n * w)
				for i in 0 .. n {
					ix := unsafe { &u32(c.data.p)[i] }
					unsafe {
						match w {
							1 { s.data.p[i] = u8(ix) }
							2 { &u16(s.data.p)[i] = u16(ix) }
							else { &u32(s.data.p)[i] = ix }
						}
					}
				}
				// The chunk reads the list's dictionary as it stands: a view of its first d.len
				// entries. The builder only appends past them (a grow moves to a new buffer and
				// leaves this one to the views), so the view never changes.
				s.dict = &Column{
					kind:   .utf8
					stype:  d.stype
					len:    d.len
					data:   ColBuf{
						base: d.data.base
						p:    d.data.p
						cap:  int_min(d.data.cap, ((d.len + 1) * 4 + 63) & ~63)
					}
					bytes:  ColBuf{
						base: d.bytes.base
						p:    d.bytes.p
						cap:  int_min(d.bytes.cap, (d.nbytes + 63) & ~63)
					}
					nbytes: d.nbytes
					sealed: true
				}
			}
		}
		.decimal128 {
			s.data = colbuf_copy(c.data, n * 16)
		}
		.list {
			s.data = colbuf_copy(c.data, (n + 1) * 4)
			s.child = c.child.sealed_copy_at(end)
		}
		.struct_col {
			s.keys = c.keys.clone()
			mut fs := []&Column{cap: c.fields.len}
			for f in c.fields {
				fs << f.sealed_copy_at(end)
			}
			s.fields = fs
			if sh := mk_struct_shape(s.keys) {
				s.shape = sh
			}
		}
		.dense_union {
			s.data = colbuf_copy(c.data, n)
			s.offs = colbuf_copy(c.offs, n * 4)
			mut ks := []&Column{cap: c.kids.len}
			for k in c.kids {
				ks << k.sealed_copy_at(end)
			}
			s.kids = ks
		}
		.nodes {
			s.nodes = c.nodes.clone()
		}
		.null_col {}
	}

	return s
}

// as_utf8 answers a sealed dictionary chunk as the sealed utf8 chunk the seal gives a column that
// has left its dictionary (sealed_copy_at's plain arm): each row's text, '' for a null or absent
// cell; the bitmaps, counts and ascription kept. Any other column is answered as it is. A load
// range whose text column leaves its dictionary re-seals its chunks sealed before with it, so the
// range is utf8 in every chunk (cx-core-code#270 R1: a column that leaves its dictionary leaves
// it for its whole range).
pub fn (c &Column) as_utf8() &Column {
	if c.kind != .dict || isnil(c.dict) {
		return c
	}
	n := c.len
	mut u := Column{
		kind:  .utf8
		stype: c.stype
	}
	u.data.grow(0, (n + 2) * 4)
	unsafe { vmemset(u.data.p, 0, 4) }
	for i in 0 .. n {
		str := if c.is_valid(i) && c.is_present(i) { c.dict.str_at(c.idx_at(i)) } else { '' }
		u.utf8_push(i, str)
	}
	return &Column{
		kind:    .utf8
		stype:   c.stype
		width:   8
		len:     n
		nulls:   c.nulls
		absent:  c.absent
		valid:   c.valid
		present: c.present
		data:    colbuf_copy(u.data, (n + 1) * 4)
		bytes:   colbuf_copy(u.bytes, u.nbytes)
		nbytes:  u.nbytes
		sealed:  true
	}
}

// int_width is the narrowest of 1, 2, 4 and 8 bytes that holds every value in [lo, hi].
fn int_width(lo i64, hi i64) int {
	if lo >= -128 && hi <= 127 {
		return 1
	}
	if lo >= -32768 && hi <= 32767 {
		return 2
	}
	if lo >= -2147483648 && hi <= 2147483647 {
		return 4
	}
	return 8
}

// reset empties a building column for the next chunk, keeping its buffers' capacity. A struct
// keeps its keys (the list's shape carries into the next chunk, design D1 (a)) and resets its
// fields; every other column starts again with no kind.
fn (mut c Column) reset() {
	// A dictionary column keeps the list's dictionary for the next chunk (design §4.1).
	carry := c.kind == .dict && !c.dict_off && !isnil(c.dict)
	if carry {
		c.lrows += i64(c.len)
	}
	c.len = 0
	c.nulls = 0
	c.absent = 0
	c.nbytes = 0
	c.valid = ColBuf{}
	c.present = ColBuf{}
	if !carry {
		c.dict = unsafe { nil }
		c.dmap = map[string]int{}
		c.lrows = 0
		c.lplain = 0
	}
	c.child = unsafe { nil }
	c.kids = []&Column{}
	c.nodes = []Node{}
	c.imin = 0
	c.imax = 0
	if c.kind == .struct_col {
		for mut f in c.fields {
			f.reset()
		}
		return
	}
	c.kind = .null_col
	c.width = 8
	c.keys = []MapEntry{}
	c.fields = []&Column{}
	c.kidx = map[string]int{}
	c.last_shape = unsafe { nil }
}

// ── chunks ───────────────────────────────────────────────────────────────────

// Chunk is a sealed run of up to chunk_rows_max records of one key vector. Immutable once sealed:
// workers share it with no lock (design §4.3, §5.6). Its root is a struct column of the records.
@[heap]
pub struct Chunk {
pub:
	rows int
mut:
	root &Column = unsafe { nil }
}

pub fn (ch &Chunk) col(j int) &Column {
	return ch.root.fields[j]
}

pub fn (ch &Chunk) col_count() int {
	return ch.root.fields.len
}

// keys answers the chunk's key vector, in key order (each entry's value is unused).
pub fn (ch &Chunk) keys() []MapEntry {
	return ch.root.keys
}

// shape answers the chunk's MapShape, or nil when its keys make none (fewer than two keys).
pub fn (ch &Chunk) shape() &MapShape {
	return ch.root.shape
}

// buffer_bytes is the memory the chunk's columns hold.
pub fn (ch &Chunk) buffer_bytes() i64 {
	return ch.root.buffer_bytes()
}

// cell answers row `i`'s value for key `j`, or none where the record has no such key.
pub fn (ch &Chunk) cell(i int, j int) ?Node {
	c := ch.root.fields[j]
	if !c.is_present(i) {
		return none
	}
	return c.cell_node(i)
}

// record answers row `i` as the map it denotes: the shaped map of the chunk's shape when it has
// every key, else the plain map of its present keys, in key order. In an item chunk it is the
// item itself.
pub fn (ch &Chunk) record(i int) Node {
	if ch.root.kind == .nodes {
		return ch.root.nodes[i]
	}
	return ch.root.struct_row(i)
}

// is_records reports whether the chunk holds records in columns; false for an item chunk (one
// column of whole values: items that are not records, such as a reader's row errors, kept in
// their place in the list).
pub fn (ch &Chunk) is_records() bool {
	return ch.root.kind == .struct_col
}

// with_cell answers a new chunk whose row i, key j is `v` (present, or absent when `present` is
// false): column-level copy-on-write (L90). Column j is rebuilt; every other column is shared.
pub fn (ch &Chunk) with_cell(i int, j int, v Node, present bool) &Chunk {
	old := ch.root.fields[j]
	mut nc := &Column{}
	for r in 0 .. ch.rows {
		if r == i {
			nc.push(v, present)
		} else if old.is_present(r) {
			nc.push(old.cell_node(r), true)
		} else {
			nc.push(mk_null(), false)
		}
	}
	mut fs := ch.root.fields.clone()
	fs[j] = nc.sealed_copy_at(true)
	root := &Column{
		...*ch.root
		fields: fs
	}
	return &Chunk{
		rows: ch.rows
		root: root
	}
}

// ChunkBuilder appends records of one key vector by position and seals them into a Chunk.
pub struct ChunkBuilder {
mut:
	root &Column = unsafe { nil }
}

pub fn new_chunk_builder(shape &MapShape) ChunkBuilder {
	mut root := &Column{
		kind: .struct_col
	}
	for k in shape.keys {
		root.add_field(k)
	}
	root.last_shape = shape
	return ChunkBuilder{
		root: root
	}
}

pub fn (b &ChunkBuilder) rows() int {
	return b.root.len
}

pub fn (b &ChunkBuilder) is_full() bool {
	return b.root.len >= chunk_rows_max
}

// push appends a record of every key: vals[j] is key j's value. False (and nothing appended) when
// the chunk is full or the arity is wrong.
pub fn (mut b ChunkBuilder) push(vals []Node) bool {
	if b.root.len >= chunk_rows_max || vals.len != b.root.fields.len {
		return false
	}
	for j, v in vals {
		b.root.fields[j].push(v, true)
	}
	b.root.len++
	return true
}

// push_present appends a record that may lack keys: present[j] false means the record has no key j.
pub fn (mut b ChunkBuilder) push_present(vals []Node, present []bool) bool {
	if b.root.len >= chunk_rows_max || vals.len != b.root.fields.len
		|| present.len != b.root.fields.len {
		return false
	}
	for j, v in vals {
		b.root.fields[j].push(v, present[j])
	}
	b.root.len++
	return true
}

// seal ends the builder's chunk. The builder starts empty again, on the same keys.
pub fn (mut b ChunkBuilder) seal() &Chunk {
	ch := &Chunk{
		rows: b.root.len
		root: b.root.sealed_copy()
	}
	b.root.reset()
	return ch
}

// seal_end is seal for the builder's last chunk (a caller that builds one chunk, or knows this one
// ends its list): its string columns' dictionary cost rule is judged however few rows they had
// (sealed_copy_at; cx-core-code#270 R1).
pub fn (mut b ChunkBuilder) seal_end() &Chunk {
	ch := &Chunk{
		rows: b.root.len
		root: b.root.sealed_copy_at(true)
	}
	b.root.reset()
	return ch
}

// ── the shaped record list ───────────────────────────────────────────────────

// ShapedRecordList is a sequence of sealed chunks: the records, in order. An item that is not a
// record (a reader's row error, design §4.4) sits in an item chunk at its own place.
@[heap]
pub struct ShapedRecordList {
pub:
	chunks []&Chunk
	// starts[k] is chunk k's first record; starts[chunks.len] is the record count.
	starts []int
	// flags: the propagated bits (node_flag_propagated) of every record, OR'd.
	flags u16
}

pub fn (l &ShapedRecordList) len() int {
	return l.starts[l.starts.len - 1]
}

// chunk_of answers the chunk that holds record i and i's row in it.
pub fn (l &ShapedRecordList) chunk_of(i int) (&Chunk, int) {
	mut lo := 0
	mut hi := l.chunks.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if l.starts[mid] <= i {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return l.chunks[lo], i - l.starts[lo]
}

// record answers record i (0 <= i < len()).
pub fn (l &ShapedRecordList) record(i int) Node {
	ch, r := l.chunk_of(i)
	return ch.record(r)
}

// records answers every record, in order: the list's node form (design §4.2: built only at the
// boundary).
pub fn (l &ShapedRecordList) records() []Node {
	mut out := []Node{cap: l.len()}
	for ch in l.chunks {
		for r in 0 .. ch.rows {
			out << ch.record(r)
		}
	}
	return out
}

// buffer_bytes is the memory the list's columns hold.
pub fn (l &ShapedRecordList) buffer_bytes() i64 {
	mut n := i64(0)
	for ch in l.chunks {
		n += ch.buffer_bytes()
	}
	return n
}

// RecordListBuilder builds a shaped record list from records (a reader's rows, a [yield]'s
// records, a verb's output). It seals a chunk at chunk_rows_max records.
//
// Design D1 (a): a record with a key the list has not had widens the shape: the key becomes a
// column that reads absent for every earlier record of the chunk, and later chunks keep it. A
// record without a key reads it absent. A value of another kind makes its column a dense union.
// No sealed chunk is rewritten. A record whose keys come in an order the shape cannot give back
// ends the chunk, and the next chunk takes that record's order.
pub struct RecordListBuilder {
mut:
	root   &Column = unsafe { nil }
	items  []Node // the open item chunk
	chunks []&Chunk
	starts []int
	count  int
	flags  u16
}

pub fn new_record_list_builder() &RecordListBuilder {
	return &RecordListBuilder{
		root:   &Column{
			kind: .struct_col
		}
		starts: [0]
	}
}

pub fn (b &RecordListBuilder) len() int {
	return b.count
}

// accepts_record reports whether `rec` can be a record of a shaped record list: a map whose keys
// are plain and pairwise distinct.
pub fn accepts_record(rec Node) bool {
	return rec.nkind == .map_node && struct_able(rec)
}

// push_record appends `rec`. False, with nothing appended, when it is not a record
// (accepts_record): the caller keeps its list as items.
pub fn (mut b RecordListBuilder) push_record(rec Node) bool {
	if rec.nkind != .map_node {
		return false
	}
	sh := rec.map_shape_or_nil()
	fast := !isnil(sh) && sh == b.root.last_shape
	if !fast {
		if !struct_able(rec) {
			return false
		}
	}
	if b.items.len > 0 {
		b.seal_items()
	}
	if !fast {
		if !b.root.struct_fits(rec) {
			b.seal_open()
			b.root = &Column{
				kind: .struct_col
			}
		}
	}
	if b.root.len >= chunk_rows_max {
		b.seal_open()
	}
	b.root.struct_push(rec)
	b.root.len++
	b.count++
	b.flags |= rec.flags & node_flag_propagated
	return true
}

// push_item appends any item: a record into the record chunks, anything else into an item chunk
// at its own place.
pub fn (mut b RecordListBuilder) push_item(v Node) {
	if b.push_record(v) {
		return
	}
	b.seal_open()
	if b.items.len >= chunk_rows_max {
		b.seal_items()
	}
	b.items << v
	b.count++
	b.flags |= v.flags & node_flag_propagated
}

// push_text_row appends the record of shape `sh` whose values are the strings `n` bytes long at
// `p[i]` (a reader's cells, read in place and not held): csv:rows' row with no map built
// (cx-core-data#77). It is push_record of mk_shaped_map(sh, the cells as strings).
pub fn (mut b RecordListBuilder) push_text_row(sh &MapShape, p []&u8, n []int) {
	if isnil(sh) || b.root.last_shape != sh || b.root.kind != .struct_col {
		mut vals := []Node{cap: p.len}
		for i in 0 .. p.len {
			vals << mk_string(unsafe { tos(p[i], n[i]) }.clone())
		}
		b.push_item(mk_shaped_map(sh, vals))
		return
	}
	if b.items.len > 0 {
		b.seal_items()
	}
	if b.root.len >= chunk_rows_max {
		b.seal_open()
	}
	for j in 0 .. p.len {
		b.root.fields[j].push_text(p[j], n[j])
	}
	b.root.len++
	b.count++
}

// push_text is push(mk_string(the `n` bytes at `p`), true) with no string made: a string column
// (dictionary or utf8) appends the bytes; any other column takes the string node.
fn (mut c Column) push_text(p &u8, n int) {
	c.push_text_as(.string_type, p, n)
}

// push_text_as appends the `n` bytes at `p` as a value of the string-carried kind `st` (a :date
// column's ISO text, cx-core-data#83 row 4): through the column's own buffers once it is a text
// column of that ascription, else as the value, which makes it one.
fn (mut c Column) push_text_as(st ScalarType, p &u8, n int) {
	if c.stype == st && (c.kind == .dict || c.kind == .utf8) {
		i := c.len
		if c.present.cap != 0 {
			mark_bit(mut c.present, i, true, true)
		}
		if c.valid.cap != 0 {
			mark_bit(mut c.valid, i, true, true)
		}
		s := unsafe { tos(p, n) }
		if c.kind == .dict {
			c.dict_push(i, s)
		} else {
			c.utf8_push(i, s)
		}
		c.len++
		return
	}
	s := unsafe { tos(p, n) }.clone()
	c.push(if st == .string_type { mk_string(s) } else { mk_scalar(st, sv_string(s)) }, true)
}

// records_only reports whether every item so far is a record.
pub fn (b &RecordListBuilder) records_only() bool {
	if b.items.len > 0 {
		return false
	}
	for ch in b.chunks {
		if !ch.is_records() {
			return false
		}
	}
	return true
}

fn (mut b RecordListBuilder) seal_items() {
	if b.items.len == 0 {
		return
	}
	n := b.items.len
	b.chunks << &Chunk{
		rows: n
		root: &Column{
			kind:   .nodes
			len:    n
			nodes:  b.items
			sealed: true
		}
	}
	b.starts << b.count
	b.items = []Node{}
}

fn (mut b RecordListBuilder) seal_open() {
	b.seal_open_at(false)
}

// seal_open_at seals the open chunk; `end`: it is the list's last (finish), so its string columns'
// dictionary cost rule is judged however few rows they had (sealed_copy_at; cx-core-code#270 R1).
fn (mut b RecordListBuilder) seal_open_at(end bool) {
	if b.root.len == 0 {
		return
	}
	b.chunks << &Chunk{
		rows: b.root.len
		root: b.root.sealed_copy_at(end)
	}
	b.starts << b.count
	b.root.reset()
}

// pieces answers the builder's records as chunks without sealing the open one: its sealed chunks,
// then a view of the open chunk's columns, valid until the next push or drain. none when an item
// that is not a record is among them. A reader's pass reads a piece through it and drains the
// builder, so its buffers and its list-wide dictionaries serve the next piece (cx-core-data#77;
// design §4.6: the pass is bounded in all).
pub fn (b &RecordListBuilder) pieces() ?[]&Chunk {
	if b.items.len > 0 {
		return none
	}
	mut out := []&Chunk{cap: b.chunks.len + 1}
	for ch in b.chunks {
		if !ch.is_records() {
			return none
		}
		out << ch
	}
	if b.root.len > 0 {
		out << &Chunk{
			rows: b.root.len
			root: b.root
		}
	}
	return out
}

// seal_pieces seals the open chunk and answers the builder's chunks, every one sealed: they stay
// valid after drain, which a load that keeps a piece's columns calls next (cx-core-code#168's
// CSV load: the piece's chunks are kept, the builder's buffers serve the next piece). none when
// an item that is not a record is among them.
pub fn (mut b RecordListBuilder) seal_pieces() ?[]&Chunk {
	if b.items.len > 0 {
		return none
	}
	b.seal_open()
	for ch in b.chunks {
		if !ch.is_records() {
			return none
		}
	}
	return b.chunks.clone()
}

// column_sealed is column `c` of a piece (pieces()) as a sealed column that stays valid after
// drain: an open chunk's column is copied as the seal copies it (sealed_copy, the cost rule
// included), a sealed one is answered as it is. A load that keeps one field's text and casts the
// others copies only that field (cx-core-code#168, columnar.md §4.4).
pub fn column_sealed(c &Column) &Column {
	if c.sealed {
		return c
	}
	return c.sealed_copy()
}

// drain empties the builder for its next piece: its chunks and its open rows go, and the open
// chunk's columns keep their buffers and each dictionary of at most `dict_max` entries
// (Column.reset). A column whose dictionary is larger drops it and reads plain strings from the
// next piece on, in the buffers it keeps: a column of many distinct values neither holds a
// dictionary for the whole range nor builds one per piece (design §4.6, the pass bounded in all).
pub fn (mut b RecordListBuilder) drain(dict_max int) {
	b.chunks.clear()
	b.starts = [0]
	b.count = 0
	b.flags = 0
	b.items.clear()
	b.root.reset()
	for mut f in b.root.fields {
		f.drop_dict_over(dict_max)
	}
}

// drop_dict_over drops a drained column's dictionary of more than `dict_max` entries: the column
// reads plain strings from the next piece on (drain).
fn (mut c Column) drop_dict_over(dict_max int) {
	if !isnil(c.dict) && c.dict.len > dict_max {
		c.dict = unsafe { nil }
		c.dmap = map[string]int{}
		c.lrows = 0
		c.lplain = 0
		c.dict_off = true
	}
}

// TextColumns builds a reader's text fields as columns from cells read in place, one column per
// field, each as a RecordListBuilder builds a record's string field (push_text): a dictionary that
// a drain carries to the next piece, plain strings past the seal's cost rule. A load that parses
// its other fields from the text builds only these, and needs no record shape for them
// (cx-core-code#168, columnar.md §4.4).
pub struct TextColumns {
mut:
	cols []&Column
}

pub fn new_text_columns(n int) TextColumns {
	mut t := TextColumns{}
	for _ in 0 .. n {
		t.cols << &Column{}
	}
	return t
}

// push appends the `n` bytes at `p` to column j.
@[inline]
pub fn (mut t TextColumns) push(j int, p &u8, n int) {
	t.cols[j].push_text(p, n)
}

// push_as appends the `n` bytes at `p` to column j as a value of the string-carried kind `st`
// (`.date_type` for a :date column read as its ISO text; csv.md §3.1 rows-with-schema): the column
// keeps that ascription, its rows read back as values of that kind.
@[inline]
pub fn (mut t TextColumns) push_as(j int, st ScalarType, p &u8, n int) {
	t.cols[j].push_text_as(st, p, n)
}

// sealed answers column j's rows since the last drain as a sealed column that stays valid after
// the drain (sealed_copy, the cost rule included).
pub fn (t &TextColumns) sealed(j int) &Column {
	return t.cols[j].sealed_copy()
}

// sealed_end is sealed for a range's last piece: the column's dictionary cost rule is judged on
// it whatever its rows (Column.sealed_copy_at)
pub fn (t &TextColumns) sealed_end(j int) &Column {
	return t.cols[j].sealed_copy_at(true)
}

// dict_left reports whether column j has left its dictionary (dict_off): at a seal by the cost
// rule, or while it built past dict_entries_max entries (dict_push). It stays true for the rest of
// the column; a load range reads it after each seal to re-seal its earlier chunks (as_utf8).
pub fn (t &TextColumns) dict_left(j int) bool {
	return t.cols[j].dict_off
}

// drain empties every column for the next piece, keeping its buffers and its dictionary of at
// most `dict_max` entries, as RecordListBuilder.drain does its open columns.
pub fn (mut t TextColumns) drain(dict_max int) {
	for mut c in t.cols {
		c.reset()
		c.drop_dict_over(dict_max)
	}
}

// finish seals the open chunk and answers the list. The builder is empty again.
pub fn (mut b RecordListBuilder) finish() &ShapedRecordList {
	b.seal_open_at(true)
	b.seal_items()
	l := &ShapedRecordList{
		chunks: b.chunks
		starts: b.starts
		flags:  b.flags
	}
	b.chunks = []&Chunk{}
	b.starts = [0]
	b.count = 0
	b.flags = 0
	b.root = &Column{
		kind: .struct_col
	}
	return l
}

// shaped_record_list_of answers the shaped record list of `items`, or none when an item is not a
// record (accepts_record) or there are none.
pub fn shaped_record_list_of(items []Node) ?&ShapedRecordList {
	if items.len == 0 {
		return none
	}
	mut b := new_record_list_builder()
	for it in items {
		if !b.push_record(it) {
			return none
		}
	}
	return b.finish()
}
