module arrow

import cx
import os

// cx-core-data#89 — large utf8 ('U') and large binary ('Z') columns, the
// i64-offset twins of 'u' and 'z', import into the same cells as their twins.
// polars writes its string columns as large utf8, so without these arms a
// Parquet file polars wrote could not be read.
//
// Two paths:
// - the C-Data import (import_drain_to_bytes) over a stream built here by
//   hand from the C Data Interface spec: needs no Arrow C++;
// - an Arrow IPC file built here by hand from the IPC format spec (and
//   checked in as testdata/large_utf8.arrow), read by Arrow C++ through the
//   shim (read_ipc_to_data_bin): only under `-d cx_arrow_files`.
//
// Neither polars nor pyarrow is installed on the box this was written on, so
// the IPC bytes are built here; Arrow C++ is the other tool that reads them.

// HandCol is one column of a hand-built table: its cells as bytes, a null where
// `nulls[i]` is true (the cell's text is then ignored).
struct HandCol {
	name     string
	format   string
	nullable bool
	cells    []string
	nulls    []bool
}

const hand_rows = 4

// hand_cols answers the table whose string columns are `utf8` ('U' or 'u') and
// whose binary columns are `binary` ('Z' or 'z'): the same names and cells
// whichever offset width.
fn hand_cols(utf8 string, binary string) []HandCol {
	return [
		HandCol{
			name:   'name'
			format: utf8
			cells:  ['alice', 'bob', '', 'dörte']
		},
		HandCol{
			name:   'blob'
			format: binary
			cells:  ['\x00\xff', '', 'A', '\x01\x02\x03']
		},
		HandCol{
			name:     'note'
			format:   utf8
			nullable: true
			cells:    ['x', '', 'zz', '']
			nulls:    [false, true, false, false]
		},
		HandCol{
			name:     'raw'
			format:   binary
			nullable: true
			cells:    ['', '\x7f', '', '\xde\xad']
			nulls:    [true, false, false, false]
		},
	]
}

fn hand_is_null(c HandCol, i int) bool {
	return c.nulls.len > i && c.nulls[i]
}

// hand_buffers answers a column's Arrow buffers: validity (empty when the
// column has no null), offsets (i64 for 'U'/'Z', i32 for 'u'/'z'), values, and
// the null count.
fn hand_buffers(c HandCol) ([]u8, []u8, []u8, int) {
	w := if c.format in ['U', 'Z'] { 8 } else { 4 }
	mut validity := []u8{len: (c.cells.len + 7) / 8}
	mut offs := le(0, w)
	mut vals := []u8{}
	mut nnull := 0
	for i, cell in c.cells {
		if hand_is_null(c, i) {
			nnull++
		} else {
			validity[i / 8] |= u8(1) << (i % 8)
			vals << cell.bytes()
		}
		offs << le(u64(vals.len), w)
	}
	if nnull == 0 {
		validity = []u8{}
	}
	return validity, offs, vals, nnull
}

// ── a C-Data stream by hand ──────────────────────────────────────────────────

@[heap]
struct HandStream {
mut:
	cols []HandCol
	sent bool
	keep [][]u8 // every buffer handed out, alive while the stream is
}

// hand_data answers a buffer's data pointer, NULL for an empty buffer.
fn hand_data(b []u8) voidptr {
	if b.len == 0 {
		return unsafe { nil }
	}
	return voidptr(b.data)
}

fn hand_alloc(n int) voidptr {
	p := unsafe { malloc(n) }
	unsafe { vmemset(p, 0, n) }
	return p
}

fn hand_cstr(s string) &char {
	p := hand_alloc(s.len + 1)
	unsafe { vmemcpy(p, s.str, s.len) }
	return unsafe { &char(p) }
}

fn hand_array_release(a &C.ArrowArray) {
	mut m := unsafe { a }
	m.release = unsafe { nil }
}

fn hand_get_schema(s &C.ArrowArrayStream, out &C.ArrowSchema) int {
	hs := unsafe { &HandStream(s.private_data) }
	mut root := unsafe { out }
	root.format = hand_cstr('+s')
	root.n_children = hs.cols.len
	kids := unsafe { &voidptr(hand_alloc(hs.cols.len * int(sizeof(voidptr)))) }
	for i, c in hs.cols {
		mut k := alloc_zero_arrow_schema()
		k.format = hand_cstr(c.format)
		k.name = hand_cstr(c.name)
		k.flags = if c.nullable { arrow_flag_nullable } else { i64(0) }
		unsafe {
			kids[i] = voidptr(k)
		}
	}
	root.children = kids
	return 0
}

fn hand_get_next(s &C.ArrowArrayStream, out &C.ArrowArray) int {
	mut hs := unsafe { &HandStream(s.private_data) }
	mut a := unsafe { out }
	if hs.sent {
		a.release = unsafe { nil }
		return 0
	}
	hs.sent = true
	a.length = hand_rows
	a.n_buffers = 1
	a.n_children = hs.cols.len
	kids := unsafe { &voidptr(hand_alloc(hs.cols.len * int(sizeof(voidptr)))) }
	for i, c in hs.cols {
		validity, offs, vals, nnull := hand_buffers(c)
		hs.keep << validity
		hs.keep << offs
		hs.keep << vals
		bufs := unsafe { &voidptr(hand_alloc(3 * int(sizeof(voidptr)))) }
		vp := hand_data(validity)
		dp := hand_data(vals)
		unsafe {
			bufs[0] = vp
			bufs[1] = voidptr(offs.data)
			bufs[2] = dp
		}
		mut k := alloc_zero_arrow_array()
		k.length = hand_rows
		k.null_count = nnull
		k.n_buffers = 3
		k.buffers = bufs
		k.release = hand_array_release
		unsafe {
			kids[i] = voidptr(k)
		}
	}
	a.children = kids
	a.release = hand_array_release
	return 0
}

// hand_import answers the CXCol bytes the C-Data importer writes for `cols`.
fn hand_import(cols []HandCol) ![]u8 {
	mut hs := &HandStream{
		cols: cols
	}
	mut s := alloc_zero_arrow_stream()
	s.get_schema = hand_get_schema
	s.get_next = hand_get_next
	s.private_data = voidptr(hs)
	out := import_drain_to_bytes(voidptr(s))!
	unsafe { free(voidptr(s)) }
	assert hs.sent
	return out
}

fn assert_twin_cells(txt string) {
	// the cells, the nulls included, as the 'u'/'z' twin reads them
	for needle in ['alice', 'bob', 'dörte', 'zz'] {
		assert txt.contains(needle), 'missing ${needle}: ${txt}'
	}
	assert txt.contains('null'), 'no null cell: ${txt}'
}

fn test_c_data_large_utf8_and_large_binary_read_as_their_twins() {
	twin := hand_import(hand_cols('u', 'z')) or { panic("the 'u'/'z' twin: ${err}") }
	large := hand_import(hand_cols('U', 'Z')) or { panic("the 'U'/'Z' table: ${err}") }
	twin_txt := cx.emit_cx(cx.parse_data_bin(twin) or { panic('parse twin: ${err}') })
	large_txt := cx.emit_cx(cx.parse_data_bin(large) or { panic('parse large: ${err}') })
	assert_twin_cells(twin_txt)
	assert large_txt == twin_txt, "'U'/'Z' read:\n${large_txt}\n'u'/'z' twin read:\n${twin_txt}"
	assert large == twin, "the 'U'/'Z' CXCol bytes differ from the 'u'/'z' twin's"
}

fn test_large_formats_map_to_the_twins_type_names() {
	large := cxcol_type_name_from_arrow_format('U') or { panic("'U': ${err}") }
	twin := cxcol_type_name_from_arrow_format('u') or { panic("'u': ${err}") }
	assert large == twin
	binary := cxcol_type_name_from_arrow_format('Z') or { panic("'Z': ${err}") }
	assert binary == 'bytes'
}

// The formats the importer still refuses (Arrow C Data Interface format
// strings): the string/binary views newer writers use in IPC, null, the
// half/single floats, the unsigned ints, date64, time32, duration, and the
// nested types. Each refuses with the one error that names the supported set.
const still_refused_formats = ['vu', 'vz', 'n', 'e', 'f', 'C', 'S', 'I', 'L', 'tdm', 'tts', 'tDn',
	'+l', '+L', '+s', '+m', '+w:2']

fn test_formats_still_unsupported_refuse_naming_the_supported_set() {
	for f in still_refused_formats {
		if got := cxcol_type_name_from_arrow_format(f) {
			assert false, "format '${f}' mapped to '${got}'; it is listed as still refused"
		} else {
			m := err.msg()
			assert m.contains("Arrow format '${f}' not yet supported"), m
			assert m.contains("'U' (large utf8)"), m
			assert m.contains("'Z' (large binary)"), m
		}
	}
}

// ── an Arrow IPC file by hand ────────────────────────────────────────────────

fn hand_ipc_type(format string) u8 {
	return match format {
		'U' { u8(20) } // LargeUtf8
		'Z' { u8(19) } // LargeBinary
		'u' { u8(5) } // Utf8
		else { u8(4) } // Binary
	}
}

// hand_ipc_file answers an Arrow IPC file (format version V5) holding `cols`
// as one record batch: the magic, the schema message, the batch, the footer.
fn hand_ipc_file(cols []HandCol) []u8 {
	mut sfields := []FbwTable{}
	for c in cols {
		sfields << FbwTable{[fbw_ref(0, FbwStr{c.name}),
			fbw_sc(1, 1, u64(if c.nullable { 1 } else { 0 })),
			fbw_sc(2, 1, u64(hand_ipc_type(c.format))), fbw_ref(3, FbwTable{}),
			fbw_ref(5, FbwTables{})]}
	}
	schema_tbl := FbwTable{[fbw_ref(1, FbwTables{sfields})]}
	mut out := ipc_magic.bytes()
	out << [u8(0), 0]
	out << ipc_encapsulate(fbw_finish(FbwTable{[fbw_sc(0, 2, 4),
		fbw_sc(1, 1, u64(ipc_hdr_schema)), fbw_ref(2, schema_tbl), fbw_sc(3, 8, 0)]}))
	mut body := []u8{}
	mut bufs := [][]u8{}
	mut nodes := [][]u8{}
	for c in cols {
		validity, offs, vals, nnull := hand_buffers(c)
		mut node := le(u64(hand_rows), 8)
		node << le(u64(nnull), 8)
		nodes << node
		bufs << ipc_body(mut body, hand_data(validity), validity.len)
		bufs << ipc_body(mut body, voidptr(offs.data), offs.len)
		bufs << ipc_body(mut body, hand_data(vals), vals.len)
	}
	rb := FbwTable{[fbw_sc(0, 8, u64(hand_rows)), fbw_ref(1, FbwStructs{nodes}),
		fbw_ref(2, FbwStructs{bufs})]}
	meta := ipc_encapsulate(fbw_finish(FbwTable{[fbw_sc(0, 2, 4), fbw_sc(1, 1, u64(ipc_hdr_batch)),
		fbw_ref(2, rb), fbw_sc(3, 8, u64(body.len))]}))
	for out.len % 8 != 0 {
		out << 0
	}
	mut rblocks := [][]u8{}
	rblocks << ipc_block(out.len, meta.len, body.len)
	out << meta
	out << body
	footer := fbw_finish(FbwTable{[fbw_sc(0, 2, 4), fbw_ref(1, schema_tbl),
		fbw_ref(2, FbwStructs{[][]u8{}}), fbw_ref(3, FbwStructs{rblocks})]})
	for out.len % 8 != 0 {
		out << 0
	}
	out << footer
	out << le(u64(footer.len), 4)
	out << ipc_magic.bytes()
	return out
}

const large_utf8_fixture = os.join_path(os.dir(@FILE), 'testdata', 'large_utf8.arrow')

fn test_the_checked_in_fixture_is_the_hand_built_ipc_file() {
	want := hand_ipc_file(hand_cols('U', 'Z'))
	if os.getenv('CX_ARROW_REGEN_FIXTURES') == '1' {
		os.mkdir_all(os.dir(large_utf8_fixture)) or { panic(err) }
		os.write_file_array(large_utf8_fixture, want) or { panic(err) }
	}
	got := os.read_bytes(large_utf8_fixture) or { panic('${large_utf8_fixture}: ${err}') }
	assert got == want, '${large_utf8_fixture} is not the file hand_ipc_file builds'
}

fn test_ipc_file_large_utf8_reads_as_its_twin() {
	$if cx_arrow_files ? {
		twin_path := os.join_path(os.temp_dir(), 'cx_arrow_large_utf8_twin_${os.getpid()}.arrow')
		os.write_file_array(twin_path, hand_ipc_file(hand_cols('u', 'z'))) or { panic(err) }
		twin := read_ipc_to_data_bin(twin_path) or { panic("read the 'u'/'z' twin: ${err}") }
		os.rm(twin_path) or {}
		large := read_ipc_to_data_bin(large_utf8_fixture) or {
			panic('read ${large_utf8_fixture}: ${err}')
		}
		twin_txt := cx.emit_cx(cx.parse_data_bin(twin) or { panic('parse twin: ${err}') })
		large_txt := cx.emit_cx(cx.parse_data_bin(large) or { panic('parse large: ${err}') })
		assert_twin_cells(twin_txt)
		assert large_txt == twin_txt, "'U'/'Z' file read:\n${large_txt}\n'u'/'z' twin read:\n${twin_txt}"
		assert large == twin, "the 'U'/'Z' file's CXCol bytes differ from the 'u'/'z' twin's"
	}
}

// cx-core-data#89, the bar's last clause: a file written by ANOTHER tool. pyarrow
// 26.0.1 wrote testdata/large_utf8_pyarrow.parquet (name large_string, blob
// large_binary, n int64; a null, an empty value and a non-ASCII one) and its
// string/binary twin, compression NONE, with pyarrow's ARROW:schema stored, so
// Arrow C++ restores 'U'/'Z' on read (provenance and sha256 in
// testdata/large_utf8_pyarrow.txt). Both read into the same cells.
const pyarrow_large = os.join_path(os.dir(@FILE), 'testdata', 'large_utf8_pyarrow.parquet')
const pyarrow_twin = os.join_path(os.dir(@FILE), 'testdata', 'large_utf8_pyarrow_twin.parquet')

fn test_parquet_pyarrow_wrote_with_large_utf8_reads_as_its_twin() {
	$if cx_arrow_files ? {
		large := read_parquet_to_data_bin(pyarrow_large) or { panic('read ${pyarrow_large}: ${err}') }
		twin := read_parquet_to_data_bin(pyarrow_twin) or { panic('read ${pyarrow_twin}: ${err}') }
		large_txt := cx.emit_cx(cx.parse_data_bin(large) or { panic('parse large: ${err}') })
		twin_txt := cx.emit_cx(cx.parse_data_bin(twin) or { panic('parse twin: ${err}') })
		for needle in ['ann', 'bo', 'cé', 'null'] {
			assert twin_txt.contains(needle), 'twin read misses ${needle}: ${twin_txt}'
		}
		assert large_txt == twin_txt, "pyarrow's large_string/large_binary file read:\n${large_txt}\nits string/binary twin read:\n${twin_txt}"
		assert large == twin, "the pyarrow large file's CXCol bytes differ from its twin's"
	}
}
