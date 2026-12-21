@[has_globals]
module cx

import sync.stdatomic

// columns_over.v: columns over buffers another owner holds, and the buffers a column holds, for
// Arrow in and out without a copy (cx-core-data#78, design spec/02-working/columnar.md §4.5).
//
// A column made by column_over reads `n` rows from Arrow buffers it does not allocate: its ColBufs
// point at them and it is `foreign`, so every string read from it is a copy (str_at) and nothing
// but the column itself refers to the buffers. Whoever made it keeps the buffers until the column
// is collected (vcx/arrow's import registry).

// ColumnOver describes one column's Arrow buffers.
pub struct ColumnOver {
pub:
	kind   ColKind
	stype  ScalarType = .string_type
	width  int        = 8 // integer: bytes per value; dict: bytes per index
	scale  i32
	rows   int
	data   voidptr // values, bits, utf8 offsets or dict indices
	data_n int     // its bytes
	bytes  voidptr // utf8 bytes
	nbytes int
	valid  voidptr // validity bitmap, or nil when every row is valid
	nulls  int
	dict   &Column = unsafe { nil } // dict: the values
}

// column_over_mark_at reads the object at `addr` as a column and answers its stamp: for a column
// made by column_over, a nonzero number no other column carries (a counter times an odd constant,
// so it reads neither as a small count nor as an address). The arrow module keeps it beside the
// column's address, so a slot the collector has given to another object since — another column
// over the same buffers too — is not read as the column (cx-core-data#100). `addr` is an
// allocated slot of a column's size class.
pub fn column_over_mark_at(addr usize) usize {
	c := unsafe { &Column(voidptr(addr)) }
	return usize(c.over_id)
}

__global column_over_seq = u64(0)

// column_over is the sealed column over `o`'s buffers.
pub fn column_over(o ColumnOver) &Column {
	mut c := &Column{
		kind:    o.kind
		stype:   o.stype
		width:   o.width
		scale:   o.scale
		len:     o.rows
		nulls:   o.nulls
		sealed:  true
		foreign: true
		dict:    o.dict
		over_id: (stdatomic.add_u64(&column_over_seq, 1)) * u64(0x9E3779B97F4A7C15)
	}
	c.data = ColBuf{
		base: &u8(o.data)
		p:    &u8(o.data)
		cap:  o.data_n
	}
	if !isnil(o.bytes) {
		c.bytes = ColBuf{
			base: &u8(o.bytes)
			p:    &u8(o.bytes)
			cap:  o.nbytes
		}
		c.nbytes = o.nbytes
	}
	if !isnil(o.valid) {
		c.valid = ColBuf{
			base: &u8(o.valid)
			p:    &u8(o.valid)
			cap:  bitmap_bytes(o.rows)
		}
	}
	return c
}

// chunk_over is the chunk of `rows` records whose fields `names` (in key order) read `cols`.
pub fn chunk_over(names []string, cols []&Column, rows int) ?&Chunk {
	if names.len != cols.len || rows > chunk_rows_max {
		return none
	}
	sh := mk_struct_shape(names.map(mk_entry(it, mk_null()))) or { return none }
	mut root := &Column{
		kind:   .struct_col
		len:    rows
		sealed: true
		keys:   sh.keys.clone()
		fields: cols.clone()
		shape:  sh
	}
	return &Chunk{
		rows: rows
		root: root
	}
}

// list_of_chunks is the shaped record list of `chunks` in order.
pub fn list_of_chunks(chunks []&Chunk) &ShapedRecordList {
	mut starts := [0]
	mut at := 0
	for ch in chunks {
		at += ch.rows
		starts << at
	}
	return &ShapedRecordList{
		chunks: chunks
		starts: starts
	}
}

// bytes_ptr is a utf8 column's bytes buffer.
pub fn (c &Column) bytes_ptr() voidptr {
	return c.bytes.p
}

// bytes_len is the bytes a utf8 column's values take.
pub fn (c &Column) bytes_len() int {
	return c.nbytes
}

// valid_ptr is the validity bitmap, or nil when every row is valid.
pub fn (c &Column) valid_ptr() voidptr {
	if c.valid.cap == 0 {
		return unsafe { nil }
	}
	return c.valid.p
}

// present_ptr is the presence bitmap, or nil when every row is present.
pub fn (c &Column) present_ptr() voidptr {
	if c.present.cap == 0 {
		return unsafe { nil }
	}
	return c.present.p
}

// decimal_scale is a decimal128 column's scale.
pub fn (c &Column) decimal_scale() i32 {
	return c.scale
}

// is_foreign reports whether the column reads another owner's buffers.
pub fn (c &Column) is_foreign() bool {
	return c.foreign
}
