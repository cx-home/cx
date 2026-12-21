@[has_globals]
module arrow

import cx
import sync

// zerocopy.v — Arrow in and out of the columnar layout without a copy (cx-core-data#78; design
// spec/02-working/columnar.md §4.5).
//
// Export (export_list) hands an ArrowArrayStream whose arrays are the list's chunks: each child
// array's buffers point into the chunk's column buffers, and the array's release callback is what
// holds the chunk (a registry root) until the consumer releases it. A column whose chunks narrow
// it to different widths is exported at its widest, and only a chunk narrower than that widens a
// copy of its buffer (ZcExport.copies counts them; a dictionary's indices likewise).
//
// Import (import_stream) reads a stream's arrays into a shaped record list whose columns read the
// arrays' own buffers (cx.column_over: foreign columns, every string read from them copied). The
// producer's array is kept — its release callback not called — until every column made over it
// has been collected: release_collected() probes the collector for each such column and releases
// the arrays none of whose columns is left. It runs at every export and import, and a host may
// call it (cx_arrow_release_collected).
//
// Absent and null both export as an Arrow null (design D1 (a)): a column's validity bitmap is
// clear for both.

struct ZcField {
	name   string
	format string // the Arrow format (a dictionary's: its index type)
	kind   cx.ColKind
	width  int // integer / dictionary index: bytes per value
	scale  i32
}

@[heap]
struct ZcExport {
mut:
	list   &cx.ShapedRecordList = unsafe { nil }
	fields []ZcField
	next   int
	err    string
	copies int
	cerr   &char = unsafe { nil }
}

// ZcHold is what an exported array holds until its release: the chunk its buffers point into
// and the C memory made for it.
@[heap]
struct ZcHold {
mut:
	chunk  &cx.Chunk = unsafe { nil }
	allocs []voidptr
}

// ZcImport is one imported array: its moved ArrowArray and the columns that read its buffers.
struct ZcImport {
mut:
	arr  &C.ArrowArray = unsafe { nil }
	seq  u64     // the import's number, in the order imports were made (a test names an import by it)
	cols []usize // each column's address, complemented: no scan of this array finds it a pointer
	// each column's stamp (cx.column_over_mark_at), complemented: a slot the collector gave to
	// another object since — another column over the same buffers too — is not the column
	// (cx-core-data#100)
	marks []usize
	keep  []voidptr // bitmaps copied for a start inside a byte, freed with the array
	// a mapped IPC file's region (map_ipc_file), unmapped instead of an array released
	map_at  voidptr
	map_len usize
}

__global (
	g_zc_mu      &sync.Mutex
	g_zc_ready   bool
	g_zc_next    u64
	g_zc_exports map[u64]&ZcExport
	g_zc_holds   map[u64]&ZcHold
	g_zc_imports []ZcImport
	g_zc_roots   map[voidptr]&cx.ShapedRecordList
)

fn zc_init() {
	if g_zc_ready {
		return
	}
	g_zc_mu = sync.new_mutex()
	g_zc_exports = map[u64]&ZcExport{}
	g_zc_holds = map[u64]&ZcHold{}
	g_zc_imports = []ZcImport{}
	g_zc_roots = map[voidptr]&cx.ShapedRecordList{}
	g_zc_next = 1
	g_zc_ready = true
}

fn zc_alloc(mut h ZcHold, n int) voidptr {
	p := unsafe { C.malloc(usize(if n < 1 { 1 } else { n })) }
	unsafe { vmemset(p, 0, if n < 1 { 1 } else { n }) }
	h.allocs << p
	return p
}

fn zc_cstr(mut h ZcHold, s string) &char {
	p := zc_alloc(mut h, s.len + 1)
	unsafe { vmemcpy(p, s.str, s.len) }
	return unsafe { &char(p) }
}

fn zc_int_format(w int) string {
	return match w {
		1 { 'c' }
		2 { 's' }
		4 { 'i' }
		else { 'l' }
	}
}

// zc_fields answers the stream's schema: one field per key, each at the widest of its chunks.
fn zc_fields(l &cx.ShapedRecordList) ![]ZcField {
	if l.chunks.len == 0 {
		return []ZcField{}
	}
	ch0 := l.chunks[0]
	if !ch0.is_records() {
		return error('arrow export: a list of items that are not records has no Arrow schema')
	}
	keys := ch0.keys()
	mut out := []ZcField{cap: keys.len}
	for j, e in keys {
		name := e.key_value.string_value()
		mut kind := cx.ColKind.null_col
		mut width := 0
		mut scale := i32(0)
		for ch in l.chunks {
			if !ch.is_records() || ch.col_count() != keys.len {
				return error('arrow export: chunks of different key vectors')
			}
			c := ch.col(j)
			k := c.kind()
			if k == .null_col {
				continue
			}
			if kind == .null_col {
				kind = k
				scale = c.decimal_scale()
			} else if kind != k {
				return error('arrow export: field `${name}` holds ${kind} in one chunk and ${k} in another')
			}
			match k {
				.integer {
					if c.scalar_type() != .int_type {
						return error('arrow export: field `${name}` is ${c.scalar_type()}, which this export does not map')
					}
					if c.width() > width {
						width = c.width()
					}
				}
				.dict {
					if c.width() > width {
						width = c.width()
					}
				}
				.float64 {
					if c.scalar_type() != .float_type {
						return error('arrow export: field `${name}` is ${c.scalar_type()}, which this export does not map')
					}
				}
				.utf8, .boolean {}
				.decimal128 {
					if c.decimal_scale() != scale {
						return error('arrow export: field `${name}` holds two decimal scales')
					}
				}
				else {
					return error('arrow export: field `${name}` is a ${k} column, which this export does not map')
				}
			}
		}
		format := match kind {
			.integer { zc_int_format(width) }
			.dict { zc_int_format(width).to_upper() }
			.float64 { 'g' }
			.utf8 { 'u' }
			.boolean { 'b' }
			.decimal128 { 'd:38,${scale}' }
			else { 'n' }
		}

		out << ZcField{
			name:   name
			format: format
			kind:   kind
			width:  width
			scale:  scale
		}
	}
	return out
}

// zc_widen answers `c`'s values (or indices) as `w`-byte integers: its own buffer when it is that
// wide, else a widened copy.
fn zc_widen(c &cx.Column, w int, signed bool, mut h ZcHold, mut st ZcExport) voidptr {
	n := c.len()
	if c.width() == w {
		return c.values_ptr()
	}
	st.copies++
	p := zc_alloc(mut h, n * w)
	for i in 0 .. n {
		v := if c.kind() == .dict { i64(c.dict_index(i)) } else { c.int_value(i) }
		unsafe {
			match w {
				2 { &i16(p)[i] = i16(v) }
				4 { &i32(p)[i] = i32(v) }
				else { &i64(p)[i] = v }
			}
		}
	}
	_ = signed
	return p
}

fn zc_child_release(arr &C.ArrowArray) {
	mut a := unsafe { arr }
	a.release = unsafe { nil }
}

fn zc_root_release(arr &C.ArrowArray) {
	mut a := unsafe { arr }
	tok := u64(a.private_data)
	g_zc_mu.@lock()
	h := g_zc_holds[tok] or { unsafe { nil } }
	g_zc_holds.delete(tok)
	g_zc_mu.unlock()
	if !isnil(h) {
		for p in h.allocs {
			unsafe { C.free(p) }
		}
	}
	a.release = unsafe { nil }
}

// zc_utf8_array fills `a` with the utf8 array of `c` (its offsets and bytes).
fn zc_utf8_array(mut a C.ArrowArray, c &cx.Column, valid voidptr, nulls i64, mut h ZcHold) {
	bufs := unsafe { &voidptr(zc_alloc(mut h, 3 * int(sizeof(voidptr)))) }
	unsafe {
		bufs[0] = valid
		bufs[1] = c.values_ptr()
		bufs[2] = c.bytes_ptr()
	}
	a.length = c.len()
	a.null_count = nulls
	a.n_buffers = 3
	a.buffers = bufs
	a.release = zc_child_release
}

// zc_chunk_array fills `out` with chunk `ch` as a struct array over its buffers.
fn zc_chunk_array(ch &cx.Chunk, mut st ZcExport, out &C.ArrowArray) ! {
	mut h := &ZcHold{
		chunk: ch
	}
	nf := st.fields.len
	children := unsafe { &voidptr(zc_alloc(mut h, nf * int(sizeof(voidptr)))) }
	for j, f in st.fields {
		c := ch.col(j)
		mut a := unsafe { &C.ArrowArray(zc_alloc(mut h, int(sizeof(C.ArrowArray)))) }
		rows := ch.rows
		nulls := i64(c.null_count() + c.absent_count())
		valid := c.valid_ptr()
		if c.kind() == .null_col {
			// an all-null chunk of a typed field: zero values, a clear bitmap
			w := match f.kind {
				.integer, .dict { f.width }
				.float64 { 8 }
				.decimal128 { 16 }
				else { 4 }
			}

			vb := zc_alloc(mut h, (rows + 7) / 8)
			mut bufs := unsafe { &voidptr(zc_alloc(mut h, 3 * int(sizeof(voidptr)))) }
			unsafe {
				bufs[0] = vb
				bufs[1] = zc_alloc(mut h, (rows + 1) * w)
				bufs[2] = zc_alloc(mut h, 1)
			}
			st.copies++
			a.length = rows
			a.null_count = rows
			a.n_buffers = if f.kind == .utf8 { 3 } else { 2 }
			a.buffers = bufs
			a.release = zc_child_release
			if f.kind == .dict {
				mut d := unsafe { &C.ArrowArray(zc_alloc(mut h, int(sizeof(C.ArrowArray)))) }
				db := unsafe { &voidptr(zc_alloc(mut h, 3 * int(sizeof(voidptr)))) }
				unsafe {
					db[1] = zc_alloc(mut h, 4)
					db[2] = zc_alloc(mut h, 1)
				}
				d.n_buffers = 3
				d.buffers = db
				d.release = zc_child_release
				a.dictionary = d
			}
			unsafe {
				children[j] = voidptr(a)
			}
			continue
		}
		match f.kind {
			.integer {
				bufs := unsafe { &voidptr(zc_alloc(mut h, 2 * int(sizeof(voidptr)))) }
				unsafe {
					bufs[0] = valid
					bufs[1] = zc_widen(c, f.width, true, mut h, mut st)
				}
				a.length = rows
				a.null_count = nulls
				a.n_buffers = 2
				a.buffers = bufs
				a.release = zc_child_release
			}
			.float64, .boolean, .decimal128 {
				bufs := unsafe { &voidptr(zc_alloc(mut h, 2 * int(sizeof(voidptr)))) }
				unsafe {
					bufs[0] = valid
					bufs[1] = c.values_ptr()
				}
				a.length = rows
				a.null_count = nulls
				a.n_buffers = 2
				a.buffers = bufs
				a.release = zc_child_release
			}
			.utf8 {
				zc_utf8_array(mut a, c, valid, nulls, mut h)
			}
			.dict {
				bufs := unsafe { &voidptr(zc_alloc(mut h, 2 * int(sizeof(voidptr)))) }
				unsafe {
					bufs[0] = valid
					bufs[1] = zc_widen(c, f.width, false, mut h, mut st)
				}
				a.length = rows
				a.null_count = nulls
				a.n_buffers = 2
				a.buffers = bufs
				a.release = zc_child_release
				d := c.dictionary() or {
					return error('arrow export: a dictionary column without its dictionary')
				}
				mut da := unsafe { &C.ArrowArray(zc_alloc(mut h, int(sizeof(C.ArrowArray)))) }
				zc_utf8_array(mut da, d, unsafe { nil }, 0, mut h)
				a.dictionary = da
			}
			else {
				return error('arrow export: field `${f.name}` is not mapped')
			}
		}

		unsafe {
			children[j] = voidptr(a)
		}
	}
	root_bufs := unsafe { &voidptr(zc_alloc(mut h, int(sizeof(voidptr)))) }
	g_zc_mu.@lock()
	tok := g_zc_next
	g_zc_next++
	g_zc_holds[tok] = h
	g_zc_mu.unlock()
	mut o := unsafe { out }
	o.length = ch.rows
	o.null_count = 0
	o.offset = 0
	o.n_buffers = 1
	o.buffers = root_bufs
	o.n_children = nf
	o.children = children
	o.dictionary = unsafe { nil }
	o.release = zc_root_release
	o.private_data = voidptr(tok)
}

fn zc_schema_child_release(s &C.ArrowSchema) {
	mut x := unsafe { s }
	x.release = unsafe { nil }
}

fn zc_schema_release(s &C.ArrowSchema) {
	mut x := unsafe { s }
	tok := u64(x.private_data)
	g_zc_mu.@lock()
	h := g_zc_holds[tok] or { unsafe { nil } }
	g_zc_holds.delete(tok)
	g_zc_mu.unlock()
	if !isnil(h) {
		for p in h.allocs {
			unsafe { C.free(p) }
		}
	}
	x.release = unsafe { nil }
}

fn zc_get_schema(stream &C.ArrowArrayStream, out &C.ArrowSchema) int {
	st := zc_stream_state(stream) or { return 22 }
	mut h := &ZcHold{}
	nf := st.fields.len
	children := unsafe { &voidptr(zc_alloc(mut h, nf * int(sizeof(voidptr)))) }
	for j, f in st.fields {
		mut s := unsafe { &C.ArrowSchema(zc_alloc(mut h, int(sizeof(C.ArrowSchema)))) }
		s.format = zc_cstr(mut h, f.format)
		s.name = zc_cstr(mut h, f.name)
		s.flags = 2 // nullable
		s.release = zc_schema_child_release
		if f.kind == .dict {
			mut d := unsafe { &C.ArrowSchema(zc_alloc(mut h, int(sizeof(C.ArrowSchema)))) }
			d.format = zc_cstr(mut h, 'u')
			d.flags = 2
			d.release = zc_schema_child_release
			s.dictionary = d
		}
		unsafe {
			children[j] = voidptr(s)
		}
	}
	g_zc_mu.@lock()
	tok := g_zc_next
	g_zc_next++
	g_zc_holds[tok] = h
	g_zc_mu.unlock()
	mut o := unsafe { out }
	o.format = zc_cstr(mut h, '+s')
	o.name = zc_cstr(mut h, '')
	o.metadata = unsafe { nil }
	o.flags = 0
	o.n_children = nf
	o.children = children
	o.dictionary = unsafe { nil }
	o.release = zc_schema_release
	o.private_data = voidptr(tok)
	return 0
}

fn zc_stream_state(stream &C.ArrowArrayStream) ?&ZcExport {
	tok := u64(stream.private_data)
	g_zc_mu.@lock()
	defer {
		g_zc_mu.unlock()
	}
	return g_zc_exports[tok] or { return none }
}

fn zc_get_next(stream &C.ArrowArrayStream, out &C.ArrowArray) int {
	mut st := zc_stream_state(stream) or { return 22 }
	mut o := unsafe { out }
	for st.next < st.list.chunks.len {
		ch := st.list.chunks[st.next]
		st.next++
		if ch.rows == 0 {
			continue
		}
		zc_chunk_array(ch, mut st, out) or {
			st.err = err.msg()
			return 22
		}
		return 0
	}
	o.release = unsafe { nil } // the end of the stream
	return 0
}

fn zc_get_last_error(stream &C.ArrowArrayStream) &char {
	mut st := zc_stream_state(stream) or { return unsafe { nil } }
	if st.err == '' {
		return unsafe { nil }
	}
	if !isnil(st.cerr) {
		unsafe { C.free(st.cerr) }
	}
	p := unsafe { &char(C.malloc(usize(st.err.len + 1))) }
	unsafe {
		vmemcpy(p, st.err.str, st.err.len)
		p[st.err.len] = 0
	}
	st.cerr = p
	return p
}

fn zc_stream_release(stream &C.ArrowArrayStream) {
	mut s := unsafe { stream }
	tok := u64(s.private_data)
	g_zc_mu.@lock()
	st := g_zc_exports[tok] or { unsafe { nil } }
	g_zc_exports.delete(tok)
	g_zc_mu.unlock()
	if !isnil(st) && !isnil(st.cerr) {
		unsafe { C.free(st.cerr) }
	}
	s.release = unsafe { nil }
}

// export_list fills `out` with the stream of `l`'s chunks (see the file comment). It answers the
// number of buffers the export will widen into copies (0 when every chunk is at its field's
// width).
pub fn export_list(l &cx.ShapedRecordList, out &C.ArrowArrayStream) !int {
	zc_init()
	release_collected()
	fields := zc_fields(l)!
	mut st := &ZcExport{
		list:   l
		fields: fields
	}
	// the copies a consumer will see: chunks narrower than their field
	mut copies := 0
	for ch in l.chunks {
		for j, f in fields {
			c := ch.col(j)
			if (c.kind() == .integer || c.kind() == .dict) && c.width() != f.width {
				copies++
			}
		}
	}
	g_zc_mu.@lock()
	tok := g_zc_next
	g_zc_next++
	g_zc_exports[tok] = st
	g_zc_mu.unlock()
	mut o := unsafe { out }
	o.get_schema = zc_get_schema
	o.get_next = zc_get_next
	o.get_last_error = zc_get_last_error
	o.release = zc_stream_release
	o.private_data = voidptr(tok)
	return copies
}

// ── import ──────────────────────────────────────────────────────────────

struct ZcImField {
	name   string
	format string
	dict   string // the dictionary's format, or ''
}

fn zc_read_schema(stream &C.ArrowArrayStream) ![]ZcImField {
	mut sch := C.ArrowSchema{}
	rc := stream.get_schema(stream, &sch)
	if rc != 0 {
		return error('arrow import: get_schema failed (${rc})')
	}
	defer {
		if sch.release != unsafe { nil } {
			sch.release(&sch)
		}
	}
	if unsafe { cstring_to_vstring(sch.format) } != '+s' {
		return error('arrow import: a stream of records is a struct schema (+s), not `${unsafe { cstring_to_vstring(sch.format) }}`')
	}
	mut out := []ZcImField{}
	for i in 0 .. int(sch.n_children) {
		c := unsafe { &C.ArrowSchema((&voidptr(sch.children))[i]) }
		mut dict := ''
		if c.dictionary != unsafe { nil } {
			dict = unsafe { cstring_to_vstring(c.dictionary.format) }
		}
		out << ZcImField{
			name:   if c.name == unsafe { nil } {
				'f${i}'
			} else {
				unsafe { cstring_to_vstring(c.name) }
			}
			format: unsafe { cstring_to_vstring(c.format) }
			dict:   dict
		}
	}
	return out
}

fn zc_int_width(fmt string) int {
	return match fmt {
		'c', 'C' { 1 }
		's', 'S' { 2 }
		'i', 'I' { 4 }
		'l', 'L' { 8 }
		else { 0 }
	}
}

// zc_bitmap_at answers a bitmap starting at bit `bit` of `p`: `p` itself moved by whole bytes, or
// a copy when the start is inside a byte (the copy is the import's to keep: `keep`).
fn zc_bitmap_at(p voidptr, bit i64, rows int, mut keep []voidptr) voidptr {
	if p == unsafe { nil } {
		return unsafe { nil }
	}
	if bit % 8 == 0 {
		return unsafe { &u8(p) + bit / 8 }
	}
	n := (rows + 7) / 8
	q := unsafe { &u8(C.malloc(usize(n + 1))) }
	unsafe { vmemset(q, 0, n + 1) }
	for i in 0 .. rows {
		b := bit + i64(i)
		if unsafe { (&u8(p))[b / 8] } & u8(1 << (b % 8)) != 0 {
			unsafe {
				q[i / 8] |= u8(1 << (i % 8))
			}
		}
	}
	keep << voidptr(q)
	return q
}

// zc_column_view is the column over rows [s, s + n) of child array `a` (format `f`).
fn zc_column_view(a &C.ArrowArray, f ZcImField, s i64, n int, dict &cx.Column, mut keep []voidptr) !&cx.Column {
	off := a.offset + s
	bufs := unsafe { &voidptr(a.buffers) }
	valid := zc_bitmap_at(unsafe { bufs[0] }, off, n, mut keep)
	mut nulls := 0
	if valid != unsafe { nil } {
		for i in 0 .. n {
			if unsafe { (&u8(valid))[i / 8] } & u8(1 << (i % 8)) == 0 {
				nulls++
			}
		}
	}
	if f.dict != '' {
		w := zc_int_width(f.format)
		if w == 0 || w == 8 {
			return error('arrow import: dictionary indices `${f.format}` are not mapped')
		}
		return cx.column_over(cx.ColumnOver{
			kind:   .dict
			stype:  .string_type
			width:  w
			rows:   n
			data:   unsafe { &u8(bufs[1]) + off * w }
			data_n: n * w
			valid:  valid
			nulls:  nulls
			dict:   dict
		})
	}
	match f.format {
		'c', 's', 'i', 'l' {
			w := zc_int_width(f.format)
			return cx.column_over(cx.ColumnOver{
				kind:   .integer
				stype:  .int_type
				width:  w
				rows:   n
				data:   unsafe { &u8(bufs[1]) + off * w }
				data_n: n * w
				valid:  valid
				nulls:  nulls
			})
		}
		'g' {
			return cx.column_over(cx.ColumnOver{
				kind:   .float64
				stype:  .float_type
				rows:   n
				data:   unsafe { &u8(bufs[1]) + off * 8 }
				data_n: n * 8
				valid:  valid
				nulls:  nulls
			})
		}
		'u' {
			offs := unsafe { &i32(&u8(bufs[1]) + off * 4) }
			nb := int(unsafe { offs[n] })
			return cx.column_over(cx.ColumnOver{
				kind:   .utf8
				stype:  .string_type
				rows:   n
				data:   voidptr(offs)
				data_n: (n + 1) * 4
				bytes:  unsafe { bufs[2] }
				nbytes: nb
				valid:  valid
				nulls:  nulls
			})
		}
		'b' {
			bits := zc_bitmap_at(unsafe { bufs[1] }, off, n, mut keep)
			return cx.column_over(cx.ColumnOver{
				kind:   .boolean
				stype:  .bool_type
				rows:   n
				data:   bits
				data_n: (n + 7) / 8
				valid:  valid
				nulls:  nulls
			})
		}
		else {
			return error('arrow import: format `${f.format}` is not mapped')
		}
	}
}

// import_stream reads `stream` into a shaped record list over its arrays' buffers (see the file
// comment) and releases the stream.
pub fn import_stream(stream &C.ArrowArrayStream) !&cx.ShapedRecordList {
	zc_init()
	release_collected()
	defer {
		if stream.release != unsafe { nil } {
			stream.release(stream)
		}
	}
	fields := zc_read_schema(stream)!
	names := fields.map(it.name)
	mut chunks := []&cx.Chunk{}
	for {
		arr := unsafe { &C.ArrowArray(C.malloc(usize(sizeof(C.ArrowArray)))) }
		unsafe { vmemset(arr, 0, int(sizeof(C.ArrowArray))) }
		rc := stream.get_next(stream, arr)
		if rc != 0 {
			unsafe { C.free(arr) }
			return error('arrow import: get_next failed (${rc})')
		}
		if arr.release == unsafe { nil } {
			unsafe { C.free(arr) }
			break
		}
		root_bufs := unsafe { &voidptr(arr.buffers) }
		if arr.n_children != fields.len || (arr.n_buffers > 0
			&& unsafe { root_bufs[0] } != unsafe { nil } && arr.null_count != 0) {
			arr.release(arr)
			unsafe { C.free(arr) }
			return error("arrow import: an array is not a struct of the schema's fields with no null record")
		}
		mut keep := []voidptr{}
		mut colsets := []usize{}
		mut colmarks := []usize{}
		// each field's dictionary, once per array
		mut dicts := []&cx.Column{len: fields.len, init: unsafe { nil }}
		for j, f in fields {
			if f.dict == '' {
				continue
			}
			if f.dict != 'u' {
				arr.release(arr)
				unsafe { C.free(arr) }
				return error('arrow import: a dictionary of `${f.dict}` is not mapped')
			}
			ca := unsafe { &C.ArrowArray((&voidptr(arr.children))[j]) }
			d := ca.dictionary
			dc := zc_column_view(d, ZcImField{
				format: 'u'
			}, 0, int(d.length), unsafe { nil }, mut keep) or {
				arr.release(arr)
				unsafe { C.free(arr) }
				return err
			}
			dicts[j] = dc
			colsets << ~usize(voidptr(dc))
			colmarks << ~cx.column_over_mark_at(usize(voidptr(dc)))
		}
		total := arr.length
		mut s := i64(0)
		for s < total {
			n := int(if total - s > cx.chunk_rows_max { i64(cx.chunk_rows_max) } else { total - s })
			mut cols := []&cx.Column{cap: fields.len}
			for j, f in fields {
				ca := unsafe { &C.ArrowArray((&voidptr(arr.children))[j]) }
				c := zc_column_view(ca, f, arr.offset + s, n, dicts[j], mut keep) or {
					arr.release(arr)
					unsafe { C.free(arr) }
					return err
				}
				cols << c
				colsets << ~usize(voidptr(c))
				colmarks << ~cx.column_over_mark_at(usize(voidptr(c)))
			}
			ch := cx.chunk_over(names, cols, n) or {
				arr.release(arr)
				unsafe { C.free(arr) }
				return error('arrow import: the field names make no record shape')
			}
			chunks << ch
			s += n
		}
		g_zc_mu.@lock()
		g_zc_imports << ZcImport{
			seq:   g_zc_next
			arr:   arr
			cols:  colsets
			marks: colmarks
			keep:  keep
		}
		g_zc_next++
		g_zc_mu.unlock()
	}
	return cx.list_of_chunks(chunks)
}

// zc_alive reports whether the collector still holds an object at `addr` that can be a column:
// its slot is allocated in a span in use, and the span is scanned. A column holds pointers, so it
// never lies in a noscan span — and a noscan slot keeps bytes its occupant did not write, the
// dropped column's stamp among them, when the column's span was carved again (cx-core-data#100).
fn zc_alive(addr usize) bool {
	$if vgc ? {
		return vgc_addr_status(voidptr(addr)) & 3 == 3 && !vgc_noscan_probe(voidptr(addr))
	} $else {
		return true
	}
}

// zc_import_alive answers whether any of an import's columns is left: its slot is allocated and
// still carries the column's stamp. The alloc bit alone is the slot's, not the column's — once
// the column is collected the slot goes to the next object of its size, and an import whose
// slots all went to live objects was never released (cx-core-data#100).
fn zc_import_alive(im ZcImport) bool {
	for k, c in im.cols {
		if !zc_alive(~c) {
			continue
		}
		$if vgc ? {
			if k < im.marks.len && cx.column_over_mark_at(~c) != ~im.marks[k] {
				continue
			}
		}
		return true
	}
	return false
}

// release_collected releases every imported array none of whose columns is left.
pub fn release_collected() int {
	zc_init()
	mut done := []ZcImport{}
	g_zc_mu.@lock()
	mut kept := []ZcImport{cap: g_zc_imports.len}
	for im in g_zc_imports {
		if zc_import_alive(im) {
			kept << im
		} else {
			done << im
		}
	}
	g_zc_imports = unsafe { kept }
	g_zc_mu.unlock()
	for im in done {
		if im.map_at != unsafe { nil } {
			C.munmap(im.map_at, im.map_len)
		}
		a := im.arr
		if !isnil(a) {
			if a.release != unsafe { nil } {
				a.release(a)
			}
			unsafe { C.free(a) }
		}
		for p in im.keep {
			unsafe { C.free(p) }
		}
	}
	return done.len
}

// held_arrays is the number of imported arrays still held (a test reads it).
pub fn held_arrays() int {
	zc_init()
	g_zc_mu.@lock()
	defer {
		g_zc_mu.unlock()
	}
	return g_zc_imports.len
}

// held_exports is the number of exported arrays and schemas not yet released (a test reads it).
pub fn held_exports() int {
	zc_init()
	g_zc_mu.@lock()
	defer {
		g_zc_mu.unlock()
	}
	return g_zc_holds.len
}

// zc_root keeps `l` for a host that holds it outside the collector's sight (cx_arrow_list_import).
fn zc_root(l &cx.ShapedRecordList) {
	zc_init()
	g_zc_mu.@lock()
	g_zc_roots[voidptr(l)] = l
	g_zc_mu.unlock()
}

fn zc_unroot(p voidptr) {
	zc_init()
	g_zc_mu.@lock()
	g_zc_roots.delete(p)
	g_zc_mu.unlock()
}
