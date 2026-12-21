module arrow

import cx

// A table's columns built in place and handed to an Arrow consumer as one stream
// (cx-platform-store#29). A writer that has its rows' values in hand (the store's
// columnar part: the key, the document text, the promoted fields) appends each
// row's cells column by column into C-heap buffers laid out as Arrow arrays, and
// the stream's arrays point at those buffers: no CXCol table of cells, no
// data-bin row groups encoded and decoded again on the way to the file.
//
// The stream is the one export_populate_stream_bytes gives for the CXCol
// chunked table of the same cells (cx.emit_data_bin_chunked, its default
// options): a struct root named for the table, one child per column in order,
// int64 'l' / float64 'g' / bool 'b' / utf8 'u', a column NULLABLE exactly when
// one of its cells is null (the chunked writer's whole-table §3.10.5 decision),
// and one record batch per `batch_rows` rows (the chunked writer's row group,
// 2^20). So a file written from it is the file the data-bin path writes.
//
// Every buffer, array and schema the stream hands out is C.malloc'd (the
// consumer's heap is not scanned by the collector: cx-platform-store#23) and
// stays the table's until free(): a consumer's release marks a struct
// released, and the writer frees the table after the consumer returns.

pub enum TableColumnKind {
	int64
	float64
	boolean
	utf8
}

// table_columns_batch_rows — a batch's rows: the chunked writer's row group
pub const table_columns_batch_rows = cx.chunked_canonical_chunk_size

const tc_max_utf8_bytes = i64(2147483647)

struct TcBuf {
mut:
	p   &u8 = unsafe { nil }
	len int
	cap int
}

fn (mut b TcBuf) grow(n int) {
	if b.len + n <= b.cap {
		return
	}
	mut c := if b.cap == 0 { 64 } else { b.cap * 2 }
	for c < b.len + n {
		c *= 2
	}
	b.p = unsafe { &u8(C.realloc(voidptr(b.p), usize(c))) }
	b.cap = c
}

fn (mut b TcBuf) release() {
	if b.p != unsafe { nil } {
		unsafe { C.free(voidptr(b.p)) }
	}
	b.p = unsafe { nil }
	b.len = 0
	b.cap = 0
}

// TcCol is one column of one batch.
struct TcCol {
mut:
	valid  TcBuf // the validity bitmap (bit set = valid), empty until the batch's first null
	values TcBuf // int64 / float64 values, the bool bits, or the utf8 i32 offsets
	bytes  TcBuf // utf8 bytes
	n      int   // cells appended
	nulls  int
}

@[heap]
pub struct TableColumns {
pub:
	name       string
	names      []string
	kinds      []TableColumnKind
	batch_rows int
mut:
	batches  [][]TcCol // the sealed batches, then the open one
	rows     []int     // each batch's rows
	nullable []bool
	next     int
	err      string
	cerr     &char = unsafe { nil }
	allocs   []voidptr
}

// new_table_columns answers an empty table named `name` (the stream's root
// name, '' for an anonymous table) with columns `names` of kinds `kinds`.
// `batch_rows` <= 0 takes table_columns_batch_rows.
pub fn new_table_columns(name string, names []string, kinds []TableColumnKind, batch_rows int) !&TableColumns {
	if names.len == 0 || names.len != kinds.len {
		return error('table columns: ${names.len} names for ${kinds.len} kinds')
	}
	mut t := &TableColumns{
		name:       name
		names:      names.clone()
		kinds:      kinds.clone()
		batch_rows: if batch_rows > 0 { batch_rows } else { table_columns_batch_rows }
		nullable:   []bool{len: names.len}
	}
	t.open_batch()
	return t
}

fn (mut t TableColumns) open_batch() {
	mut cols := []TcCol{len: t.names.len}
	for j, k in t.kinds {
		match k {
			.int64, .float64 {
				cols[j].values.grow(8)
			}
			.boolean {
				cols[j].values.grow(1)
			}
			.utf8 {
				cols[j].values.grow(4)
				unsafe {
					*(&i32(cols[j].values.p)) = 0
				}
				cols[j].values.len = 4
				cols[j].bytes.grow(1)
			}
		}
	}
	t.batches << cols
	t.rows << 0
}

// len answers the table's rows.
pub fn (t &TableColumns) len() int {
	mut n := 0
	for r in t.rows {
		n += r
	}
	return n
}

// the open batch's column j, at the row being appended
fn (mut t TableColumns) col(j int) &TcCol {
	return unsafe { &t.batches[t.batches.len - 1][j] }
}

fn tc_set_valid(mut c TcCol, r int, ok bool) {
	if c.valid.len == 0 {
		if ok {
			return
		}
		// the batch's first null: every earlier row was valid
		need := (r + 8) / 8
		c.valid.grow(need)
		unsafe { vmemset(c.valid.p, 0xff, need) }
		c.valid.len = need
	}
	for c.valid.len <= r / 8 {
		c.valid.grow(1)
		unsafe {
			c.valid.p[c.valid.len] = 0
		}
		c.valid.len++
	}
	unsafe {
		if ok {
			c.valid.p[r / 8] |= u8(1) << (r % 8)
		} else {
			c.valid.p[r / 8] &= ~(u8(1) << (r % 8))
		}
	}
}

// put_int appends an int64 cell to column j (an int64 column).
pub fn (mut t TableColumns) put_int(j int, v i64) {
	r := t.rows[t.rows.len - 1]
	mut c := t.col(j)
	c.values.grow(8)
	unsafe {
		*(&i64(&u8(c.values.p) + c.values.len)) = v
	}
	c.values.len += 8
	tc_set_valid(mut c, r, true)
	c.n++
}

// put_float appends a float64 cell to column j (a float64 column).
pub fn (mut t TableColumns) put_float(j int, v f64) {
	r := t.rows[t.rows.len - 1]
	mut c := t.col(j)
	c.values.grow(8)
	unsafe {
		*(&f64(&u8(c.values.p) + c.values.len)) = v
	}
	c.values.len += 8
	tc_set_valid(mut c, r, true)
	c.n++
}

fn tc_put_bit(mut c TcCol, v bool) {
	if c.n % 8 == 0 {
		c.values.grow(1)
		unsafe {
			c.values.p[c.values.len] = 0
		}
		c.values.len++
	}
	if v {
		unsafe {
			c.values.p[c.n / 8] |= u8(1) << (c.n % 8)
		}
	}
}

// put_bool appends a bool cell to column j (a boolean column).
pub fn (mut t TableColumns) put_bool(j int, v bool) {
	r := t.rows[t.rows.len - 1]
	mut c := t.col(j)
	tc_put_bit(mut c, v)
	tc_set_valid(mut c, r, true)
	c.n++
}

// put_str appends a utf8 cell to column j (a utf8 column). A batch's text past
// 2 GiB (the i32 offsets) is refused.
pub fn (mut t TableColumns) put_str(j int, s string) ! {
	r := t.rows[t.rows.len - 1]
	mut c := t.col(j)
	if i64(c.bytes.len) + i64(s.len) > tc_max_utf8_bytes {
		return error('table columns: column `${t.names[j]}` passes 2 GiB of text in one batch')
	}
	if s.len > 0 {
		c.bytes.grow(s.len)
		unsafe { vmemcpy(&u8(c.bytes.p) + c.bytes.len, s.str, s.len) }
		c.bytes.len += s.len
	}
	c.values.grow(4)
	unsafe {
		*(&i32(&u8(c.values.p) + c.values.len)) = i32(c.bytes.len)
	}
	c.values.len += 4
	tc_set_valid(mut c, r, true)
	c.n++
}

// put_null appends a null cell to column j, which makes the column nullable.
pub fn (mut t TableColumns) put_null(j int) {
	r := t.rows[t.rows.len - 1]
	mut c := t.col(j)
	match t.kinds[j] {
		.int64, .float64 {
			c.values.grow(8)
			unsafe { vmemset(&u8(c.values.p) + c.values.len, 0, 8) }
			c.values.len += 8
		}
		.boolean {
			tc_put_bit(mut c, false)
		}
		.utf8 {
			c.values.grow(4)
			unsafe {
				*(&i32(&u8(c.values.p) + c.values.len)) = i32(c.bytes.len)
			}
			c.values.len += 4
		}
	}
	tc_set_valid(mut c, r, false)
	c.n++
	c.nulls++
	t.nullable[j] = true
}

// end_row ends the row being appended: every column must hold exactly one cell
// of it. A batch is sealed at batch_rows rows.
pub fn (mut t TableColumns) end_row() ! {
	b := t.batches.len - 1
	r := t.rows[b] + 1
	for j in 0 .. t.names.len {
		if t.batches[b][j].n != r {
			return error('table columns: column `${t.names[j]}` holds ${t.batches[b][j].n} cells of a batch at row ${r}')
		}
	}
	t.rows[b] = r
	if r == t.batch_rows {
		t.open_batch()
	}
}

// free releases every buffer the table and its stream hold. The table is
// empty after it; a stream over it must be released first.
pub fn (mut t TableColumns) free() {
	for mut cols in t.batches {
		for mut c in cols {
			c.valid.release()
			c.values.release()
			c.bytes.release()
		}
	}
	t.batches = [][]TcCol{}
	t.rows = []int{}
	for p in t.allocs {
		unsafe { C.free(p) }
	}
	t.allocs = []voidptr{}
	if t.cerr != unsafe { nil } {
		unsafe { C.free(voidptr(t.cerr)) }
		t.cerr = unsafe { nil }
	}
}

fn (mut t TableColumns) calloc(n int) voidptr {
	p := unsafe { C.calloc(1, usize(if n < 1 { 1 } else { n })) }
	t.allocs << p
	return p
}

fn (mut t TableColumns) cstr(s string) &char {
	p := t.calloc(s.len + 1)
	unsafe { vmemcpy(p, s.str, s.len) }
	return unsafe { &char(p) }
}

fn tc_format(k TableColumnKind) string {
	return match k {
		.int64 { 'l' }
		.float64 { 'g' }
		.boolean { 'b' }
		.utf8 { 'u' }
	}
}

fn tc_schema_release(s &C.ArrowSchema) {
	mut x := unsafe { s }
	if x.children != unsafe { nil } {
		for i in 0 .. int(x.n_children) {
			mut c := unsafe { &C.ArrowSchema((&voidptr(x.children))[i]) }
			c.release = unsafe { nil }
		}
	}
	x.release = unsafe { nil }
}

fn tc_array_release(a &C.ArrowArray) {
	mut x := unsafe { a }
	if x.children != unsafe { nil } {
		for i in 0 .. int(x.n_children) {
			mut c := unsafe { &C.ArrowArray((&voidptr(x.children))[i]) }
			c.release = unsafe { nil }
		}
	}
	x.release = unsafe { nil }
}

fn tc_get_schema(stream &C.ArrowArrayStream, out &C.ArrowSchema) int {
	mut t := unsafe { &TableColumns(stream.private_data) }
	nf := t.names.len
	children := unsafe { &voidptr(t.calloc(nf * int(sizeof(voidptr)))) }
	for j, name in t.names {
		mut s := unsafe { &C.ArrowSchema(t.calloc(int(sizeof(C.ArrowSchema)))) }
		s.format = t.cstr(tc_format(t.kinds[j]))
		s.name = t.cstr(name)
		s.metadata = unsafe { nil }
		s.flags = if t.nullable[j] { arrow_flag_nullable } else { i64(0) }
		s.release = tc_schema_release
		unsafe {
			children[j] = voidptr(s)
		}
	}
	mut o := unsafe { out }
	o.format = t.cstr('+s')
	o.name = t.cstr(t.name)
	o.metadata = unsafe { nil }
	o.flags = 0
	o.n_children = nf
	o.children = children
	o.dictionary = unsafe { nil }
	o.release = tc_schema_release
	o.private_data = unsafe { nil }
	return 0
}

fn tc_get_next(stream &C.ArrowArrayStream, out &C.ArrowArray) int {
	mut t := unsafe { &TableColumns(stream.private_data) }
	mut o := unsafe { out }
	for t.next < t.batches.len {
		b := t.next
		t.next++
		rows := t.rows[b]
		if rows == 0 {
			continue
		}
		nf := t.names.len
		children := unsafe { &voidptr(t.calloc(nf * int(sizeof(voidptr)))) }
		for j in 0 .. nf {
			c := t.batches[b][j]
			mut a := unsafe { &C.ArrowArray(t.calloc(int(sizeof(C.ArrowArray)))) }
			mut valid := voidptr(0) // no bitmap for a batch without a null
			if c.nulls > 0 {
				valid = voidptr(c.valid.p)
			}
			if t.kinds[j] == .utf8 {
				bufs := unsafe { &voidptr(t.calloc(3 * int(sizeof(voidptr)))) }
				unsafe {
					bufs[0] = valid
					bufs[1] = voidptr(c.values.p)
					bufs[2] = voidptr(c.bytes.p)
				}
				a.n_buffers = 3
				a.buffers = bufs
			} else {
				bufs := unsafe { &voidptr(t.calloc(2 * int(sizeof(voidptr)))) }
				unsafe {
					bufs[0] = valid
					bufs[1] = voidptr(c.values.p)
				}
				a.n_buffers = 2
				a.buffers = bufs
			}
			a.length = rows
			a.null_count = c.nulls
			a.offset = 0
			a.n_children = 0
			a.children = unsafe { nil }
			a.dictionary = unsafe { nil }
			a.release = tc_array_release
			unsafe {
				children[j] = voidptr(a)
			}
		}
		o.length = rows
		o.null_count = 0
		o.offset = 0
		o.n_buffers = 1
		o.buffers = unsafe { &voidptr(t.calloc(int(sizeof(voidptr)))) }
		o.n_children = nf
		o.children = children
		o.dictionary = unsafe { nil }
		o.release = tc_array_release
		o.private_data = unsafe { nil }
		return 0
	}
	o.release = unsafe { nil } // the end of the stream
	return 0
}

fn tc_get_last_error(stream &C.ArrowArrayStream) &char {
	mut t := unsafe { &TableColumns(stream.private_data) }
	if t.err == '' {
		return unsafe { nil }
	}
	if t.cerr == unsafe { nil } {
		t.cerr = c_string_c(t.err)
	}
	return t.cerr
}

fn tc_stream_release(stream &C.ArrowArrayStream) {
	mut s := unsafe { stream }
	s.private_data = unsafe { nil }
	s.release = unsafe { nil }
}

// export_stream fills `out` with the table's stream, from its first batch. The
// table must outlive the stream's consumer (the writer frees it after).
pub fn (mut t TableColumns) export_stream(out &C.ArrowArrayStream) {
	t.next = 0
	mut o := unsafe { out }
	o.get_schema = tc_get_schema
	o.get_next = tc_get_next
	o.get_last_error = tc_get_last_error
	o.release = tc_stream_release
	o.private_data = voidptr(t)
}
