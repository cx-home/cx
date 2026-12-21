module code

import cx
import os
import strings

// stdlib_xlsx_rows_notd_cx_no_pack_io.v — cx-stdlib/xlsx's handle verbs
// (xlsx.md §3.3, §3.4). The `-d cx_no_pack_io` twin answers a refusal: with io
// compiled out no handle exists.
//
// rows / rows-with-opts (§3.3) read one sheet of an .xlsx off an io handle a
// row at a time, as a host pull source (iter_pull.v, host_pull_xlsx_rows) the
// way csv:rows is: bounded by the file it reads, single-use, a `read` effect
// charged at the call and at each pull. The entry validates the handle (a
// regular file opened for reading, else CXER7505), the options (shape only)
// and the sheet (CXER7502), reading only the zip directory, the
// relationships and the workbook part. The first pull of a walk reads them
// again, then the shared strings and the stylesheet WHOLE (through the read
// path's own readers), and opens the worksheet entry as a byte range of the
// file: its deflate stream is inflated by the pull inflater
// (stdlib_xlsx_stream.v) into a 64 KiB window the XML scanner resumes over
// (stdlib_xlsx_xml.v's `.partial` / rebase), so the sheet is never held,
// inflated or not. Each pull finds the next `<row>` element whole in the
// window and reads its cells with the read path's cell reader (read_cell),
// the one xlsx_read_sheet reads with.
//
// The row stream equals parse's rows for the sheet (§2.1): rows between two
// rows with cells answer as empty rows, rows after the last row with a cell
// are not answered. The rectangle's width cannot be known before the sheet's
// end in a stream: a row is padded to the sheet's `dimension` element's last
// column when the part states one, else it runs to its own last cell.
//
// writer / write-sheet / write-row / finish (§3.4) write a workbook to a handle
// a row at a time: see the writer section below.

fn C.fstat(fd int, buf &C.stat) int

const xlsx_rows_window = 65536

fn xlsx_handle_builtin(name string, args []cx.Node) ?cx.Node {
	if name != 'xlsx-rows-iter' {
		return xlsx_writer_builtin(name, args)
	}
	if d := cap_guard('read', name) {
		return d
	}
	if args.len < 3 {
		return none
	}
	h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	size, herr := xlsx_rows_handle_size(h)
	if e := herr {
		return e
	}
	shape := xlsx_rows_opts(args[2]) or { return xlsx_err_node(err) }
	bk := xlsx_rows_open_book(h.file, size) or { return xlsx_err_node(err) }
	pos := xlsx_rows_pick(bk.book, args[1]) or { return xlsx_err_node(err) }
	xlsx_rows_parts(bk, pos) or { return xlsx_err_node(err) }
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: .iter_host_pull
		source_args: [cx.mk_string(host_pull_xlsx_rows), args[0], cx.mk_int(pos),
			cx.mk_int(shape)]
		trim:        true
		single_use:  true
	})
}

// xlsx_rows_handle_size answers the size of the regular file behind a handle
// opened for reading, or the CXER7505 refusal: a standard stream, a child's
// pipe, any fd that is not a regular file (a FIFO opened by path), or a
// handle opened for writing only.
fn xlsx_rows_handle_size(h &IoHandle) (i64, ?cx.Node) {
	if h.is_std || h.child_fd >= 0 {
		return 0, mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: rows reads a seekable file; ${h.path} is a standard stream or a pipe')
	}
	if !h.readable {
		return 0, mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: rows reads a handle opened for reading; ${h.path} is opened "${h.mode}"')
	}
	st := C.stat{}
	if C.fstat(h.file.fd, &st) != 0 || (u32(st.st_mode) & u32(C.S_IFMT)) != u32(C.S_IFREG) {
		return 0, mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: rows reads a seekable file; ${h.path} is not a regular file')
	}
	return i64(st.st_size), none
}

// xlsx_rows_opts reads rows-with-opts' options: `shape` alone (§3.3; `sheets`
// is parse's — rows takes its sheet as an argument).
fn xlsx_rows_opts(opts cx.Node) !int {
	if !opts.is_map_node() {
		return xlsx_invalid('rows-with-opts: opts must be a map')
	}
	for e in opts.map_entries() {
		k := e.key_str()
		if k != 'shape' {
			return xlsx_invalid('rows-with-opts: unknown option "${k}" (the key is shape; rows takes its sheet as an argument)')
		}
	}
	o := xlsx_read_opts(opts) or {
		return error(err.msg().replace('parse-with-opts:', 'rows-with-opts:'))
	}
	return o.shape
}

// ── the package off the file ─────────────────────────────────────────

// xlsx_file_bytes reads n bytes of the file at pos.
fn xlsx_file_bytes(f os.File, pos i64, n int) ![]u8 {
	mut b := []u8{len: n}
	mut got := 0
	for got < n {
		mut dst := unsafe { b[got..] }
		k := f.read_from(u64(pos + got), mut dst) or {
			return xlsx_malformed('the file cannot be read: ${err.msg()}')
		}
		if k <= 0 {
			return xlsx_malformed('the file ends inside the package')
		}
		got += k
	}
	return b
}

fn xlsx_put_u32_at(mut b []u8, at int, v u32) {
	b[at] = u8(v)
	b[at + 1] = u8(v >> 8)
	b[at + 2] = u8(v >> 16)
	b[at + 3] = u8(v >> 24)
}

fn xlsx_put_u64_at(mut b []u8, at int, v u64) {
	xlsx_put_u32_at(mut b, at, u32(v))
	xlsx_put_u32_at(mut b, at + 4, u32(v >> 32))
}

// xlsx_file_directory reads the zip central directory off the file's tail:
// the end record found in the last 64 KiB, then the bytes from the directory
// (or the zip64 end record) to the end of the file, its offsets rebased to
// that region so zip_read_directory parses it as it parses a whole archive.
// The entries' local-header offsets stay the file's.
fn xlsx_file_directory(f os.File, size i64) ![]ZipDirEntry {
	if size < 22 {
		return error('${zip_err_malformed}|zip: input shorter than an end-of-central-directory record')
	}
	tl := if size > zip_eocd_scan_window { i64(zip_eocd_scan_window) } else { size }
	tail_at := size - tl
	tail := xlsx_file_bytes(f, tail_at, int(tl))!
	eocd := zip_locate_eocd(tail)!
	mut cd := i64(zip_u32_at(tail, eocd + 16))
	mut start := cd
	is64 := eocd >= 20 && zip_u32_at(tail, eocd - 20) == zip_sig_z64_locator
	mut z64 := i64(0)
	if is64 {
		z64 = i64(zip_u64_at(tail, eocd - 20 + 8))
		if z64 < 0 || z64 + 56 > size {
			return error('${zip_err_malformed}|zip: zip64 locator points outside the archive')
		}
		rec := xlsx_file_bytes(f, z64, 56)!
		if zip_u32_at(rec, 0) != zip_sig_z64_eocd {
			return error('${zip_err_malformed}|zip: zip64 locator does not point at an EOCD64 record')
		}
		cd = i64(zip_u64_at(rec, 48))
		start = if cd >= 0 && cd < z64 { cd } else { z64 }
	}
	eocd_at := tail_at + eocd
	if start < 0 || start > eocd_at || eocd_at - start > i64(max_i32) - 65557 {
		return error('${zip_err_malformed}|zip: central directory overruns its record')
	}
	mut region := xlsx_file_bytes(f, start, int(size - start))!
	eo := int(eocd_at - start)
	if is64 {
		zo := int(z64 - start)
		xlsx_put_u64_at(mut region, eo - 20 + 8, u64(zo))
		xlsx_put_u64_at(mut region, zo + 48, u64(cd - start))
	} else {
		xlsx_put_u32_at(mut region, eo + 16, u32(cd - start))
	}
	return zip_read_directory(region)!
}

// xlsx_file_entry_raw reads one entry's local header and payload, as they lie
// in the file, so the read path's xlsx_entry_bytes checks and inflates them.
fn xlsx_file_entry_raw(f os.File, size i64, e ZipDirEntry) ![]u8 {
	off := e.lfh_offset
	if off < 0 || off + 30 > size {
		return xlsx_malformed('entry "${e.name}": bad local header')
	}
	h := xlsx_file_bytes(f, off, 30)!
	if zip_u32_at(h, 0) != zip_sig_lfh {
		return xlsx_malformed('entry "${e.name}": bad local header')
	}
	total := 30 + i64(zip_u16_at(h, 26)) + i64(zip_u16_at(h, 28)) + e.csz
	if e.csz < 0 || off + total > size {
		return xlsx_malformed('entry "${e.name}": payload overruns the archive')
	}
	if total > i64(max_i32) {
		return xlsx_malformed('entry "${e.name}": size out of range')
	}
	return xlsx_file_bytes(f, off, int(total))!
}

// XlsxRowsBook — the package as the read path's XlsxPackage sees it, built off
// the file: every part listed, the relationships parts (and an ods mimetype)
// loaded so workbook_part and rels answer as they do over whole bytes; any
// other part is read off the file by name (xlsx_file_part).
struct XlsxRowsBook {
	size    i64
	dir     []ZipDirEntry // the file's offsets
	pkg     XlsxPackage
	wb_part string
	book    XlsxBook
}

fn xlsx_rows_open_book(f os.File, size i64) !XlsxRowsBook {
	if size >= 8 && xlsx_file_bytes(f, 0, 8)! == xlsx_ole_magic {
		return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: an OLE compound file (an encrypted workbook or a legacy .xls) is not read by this codec')
	}
	dir := xlsx_file_directory(f, size) or {
		msg := err.msg()
		if msg.starts_with(zip_err_unsupported) || msg.starts_with('cx-err:CXER75') {
			return err
		}
		return xlsx_malformed('not an .xlsx package: ${msg.all_after('|')}')
	}
	mut b := []u8{}
	mut listed := []ZipDirEntry{cap: dir.len}
	mut index := map[string]int{}
	for i, e in dir {
		key := e.name.to_lower()
		if key !in index {
			index[key] = i
		}
		if key.ends_with('.rels') || (i == 0 && e.name == 'mimetype') {
			raw := xlsx_file_entry_raw(f, size, e)!
			listed << ZipDirEntry{
				...e
				lfh_offset: i64(b.len)
			}
			b << raw
		} else {
			listed << ZipDirEntry{
				...e
				lfh_offset: -1
			}
		}
	}
	pkg := XlsxPackage{
		b:     b
		dir:   listed
		index: index
	}
	if pkg.is_ods() {
		return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: rows reads an .xlsx; an ods is read whole by parse')
	}
	wb_part := pkg.workbook_part()!
	book := xlsx_read_workbook(xlsx_file_part(f, size, dir, pkg, wb_part)!)!
	return XlsxRowsBook{
		size:    size
		dir:     dir
		pkg:     pkg
		wb_part: wb_part
		book:    book
	}
}

// xlsx_file_part answers a part's inflated bytes read off the file.
fn xlsx_file_part(f os.File, size i64, dir []ZipDirEntry, pkg XlsxPackage, name string) ![]u8 {
	i := pkg.index[name.to_lower()] or {
		return xlsx_malformed('the package has no part "${name}"')
	}
	e := dir[i]
	raw := xlsx_file_entry_raw(f, size, e)!
	return xlsx_entry_bytes(raw, ZipDirEntry{
		...e
		lfh_offset: 0
	})!
}

// xlsx_rows_pick resolves rows' $sheet: a name, or a 1-based position (§3.3);
// answers the position.
fn xlsx_rows_pick(book XlsxBook, sheet cx.Node) !int {
	if sheet.is_scalar_node()
		&& (sheet.scalar_kind() == .int_type || sheet.scalar_kind() == .string_type) {
		return xlsx_sheet_index(sheet, book.sheet_names())! + 1
	}
	return xlsx_invalid('rows: the sheet must be a name (string) or a 1-based position (int)')
}

// xlsx_rows_parts answers the sheet's part, the shared-strings part and the
// stylesheet part ('' when the package has none): xlsx_book_parts, and the
// sheet's relationship (the first of its id).
fn xlsx_rows_parts(bk XlsxRowsBook, pos int) !(string, string, string) {
	ref := bk.book.sheets[pos - 1]
	parts := xlsx_book_parts(bk.pkg, bk.wb_part)!
	mut sheet_part := ''
	for rel in parts.rels {
		if rel.id == ref.rid {
			sheet_part = rel.target
			break
		}
	}
	if sheet_part == '' {
		return xlsx_malformed('sheet "${ref.name}": the workbook names a relationship "${ref.rid}" the package lacks')
	}
	if !bk.pkg.has(sheet_part) {
		return xlsx_malformed('sheet "${ref.name}": the package lacks its part "${sheet_part}"')
	}
	return sheet_part, parts.sst, parts.styles
}

// ── the worksheet stream ─────────────────────────────────────────────

// XlsxFileRange is a byte source over [pos, end) of an open file.
struct XlsxFileRange {
	file os.File
mut:
	pos i64
	end i64
}

fn (mut s XlsxFileRange) read(mut buf []u8) !int {
	if s.pos >= s.end || buf.len == 0 {
		return 0
	}
	mut want := buf.len
	if i64(want) > s.end - s.pos {
		want = int(s.end - s.pos)
	}
	mut dst := unsafe { buf[..want] }
	n := s.file.read_from(u64(s.pos), mut dst) or {
		return xlsx_malformed('the file cannot be read: ${err.msg()}')
	}
	if n <= 0 {
		return xlsx_malformed('the file ends inside the worksheet part')
	}
	s.pos += n
	return n
}

// XlsxRowsCache — one rows walk's state, kept on the handle it reads
// (IoHandle.xlsx_rows) as csv:rows keeps its own: the read context (shared
// strings, cell formats), the worksheet entry's byte range and inflater, the
// window the scanner resumes over, and the row cursor. `walk` is the walk's
// iterator; a walk's first pull always opens afresh.
@[heap]
struct XlsxRowsCache {
mut:
	walk     voidptr
	name     string // the sheet's, for messages
	ctx      XlsxReadCtx
	src      &XlsxFileRange = unsafe { nil }
	inf      &XlsxInflater  = unsafe { nil }
	stored   bool
	usz      i64
	want_crc u32
	crc      u32
	got      i64
	src_end  bool
	buf      []u8 // the window's backing; sc.buf is its filled prefix
	sc       XmlScanner
	in_data  bool
	skip     int // depth inside a non-row child of sheetData
	finished bool
	width    int // the dimension's last column, 0 when the part states none
	last_no  int // the last row number read
	next_no  int = 1 // the row number the next answered row has
	// the row read and not yet answered (empty rows before it answer first)
	has_pend    bool
	pend_no     int
	pend_cells  []cx.Node
	pend_err    cx.Node
	pend_is_err bool
	// :records
	header_done bool
	names       []string
	rec_shape   &cx.MapShape = unsafe { nil }
	// the cell reader's scratch (read_cell's)
	bufs XlsxCellBufs
}

// xlsx_rows_start opens a walk: the package, the sheet's shared strings and
// stylesheet read whole, the worksheet entry's payload as a file range.
fn xlsx_rows_start(f os.File, size i64, pos int, shape int, walk voidptr) !&XlsxRowsCache {
	bk := xlsx_rows_open_book(f, size)!
	xlsx_sheet_index(cx.mk_int(pos), bk.book.sheet_names())!
	sheet_part, sst_part, styles_part := xlsx_rows_parts(bk, pos)!
	sst := if sst_part != '' {
		xlsx_read_shared_strings(xlsx_file_part(f, size, bk.dir, bk.pkg, sst_part)!)!
	} else {
		[]cx.Node{}
	}
	xfs := if styles_part != '' {
		xlsx_read_styles(xlsx_file_part(f, size, bk.dir, bk.pkg, styles_part)!)!
	} else {
		[]XlsxXf{}
	}
	e := bk.dir[bk.pkg.index[sheet_part.to_lower()] or {
		return xlsx_malformed('the package has no part "${sheet_part}"')
	}]
	// the read path's entry checks (xlsx_entry_bytes), over the file
	xlsx_entry_supported(e)!
	if e.usz < 0 || e.csz < 0 || (e.method == 0 && e.csz != e.usz) {
		return xlsx_malformed('entry "${e.name}": size out of range')
	}
	off := e.lfh_offset
	lh := if off >= 0 && off + 30 <= size { xlsx_file_bytes(f, off, 30)! } else { []u8{} }
	data := xlsx_entry_payload(e, lh, size)!
	src := &XlsxFileRange{
		file: f
		pos:  data
		end:  data + e.csz
	}
	mut c := &XlsxRowsCache{
		walk:     walk
		name:     bk.book.sheets[pos - 1].name
		ctx:      xlsx_new_ctx(sst, xfs, bk.book.date1904, shape)
		src:      src
		stored:   e.method == 0
		usz:      e.usz
		want_crc: e.crc
		buf:      []u8{len: xlsx_rows_window}
		bufs:     XlsxCellBufs{}
		pend_err: cx.mk_null()
	}
	if e.method == 8 {
		c.inf = xlsx_inflater_new(src)
	}
	c.sc = XmlScanner{
		buf:   c.buf[..0]
		final: false
	}
	return c
}

// pull_bytes fills dst with the worksheet part's next bytes (fully unless the
// part ends), keeping its running size and CRC-32; at the part's end both are
// checked against the directory, as xlsx_entry_bytes checks them.
fn (mut c XlsxRowsCache) pull_bytes(mut dst []u8) !int {
	if c.src_end {
		return 0
	}
	mut n := 0
	if c.stored {
		for n < dst.len {
			mut d := unsafe { dst[n..] }
			k := c.src.read(mut d)!
			if k <= 0 {
				break
			}
			n += k
		}
	} else {
		n = c.inf.read(mut dst) or {
			return xlsx_malformed("the worksheet part's deflate stream is malformed")
		}
	}
	if n > 0 {
		c.crc = xlsx_crc_update(c.crc, dst[..n])
		c.got += n
		if c.got > c.usz {
			return xlsx_malformed("the worksheet part's inflated size disagrees with the directory")
		}
	}
	if n < dst.len {
		c.src_end = true
		if c.got != c.usz {
			return xlsx_malformed("the worksheet part's inflated size disagrees with the directory")
		}
		if c.crc != c.want_crc {
			return xlsx_malformed("the worksheet part's CRC-32 does not match")
		}
	}
	return n
}

// refill slides the window: the unread bytes from `keep` move to the front,
// the next bytes of the part follow them, and the scanner resumes at the
// front. The window grows only when one token or one row outgrows it.
fn (mut c XlsxRowsCache) refill(keep int) ! {
	tail := c.sc.buf.len - keep
	if keep > 0 && tail > 0 {
		unsafe { vmemmove(&c.buf[0], &c.buf[keep], tail) }
	}
	if tail + xlsx_rows_window / 2 > c.buf.len {
		mut nb := []u8{len: c.buf.len * 2}
		if tail > 0 {
			unsafe { vmemcpy(&nb[0], &c.buf[0], tail) }
		}
		c.buf = nb
	}
	mut dst := unsafe { c.buf[tail..] }
	n := c.pull_bytes(mut dst)!
	c.sc.rebase(c.buf[..tail + n], n < dst.len)
}

// drain reads the rest of the part after the sheet data, so its size and
// CRC-32 are checked as parse checks them.
fn (mut c XlsxRowsCache) drain() ! {
	for !c.src_end {
		mut dst := unsafe { c.buf[..] }
		c.pull_bytes(mut dst)!
	}
}

// xlsx_rows_row_end answers the offset just past the end tag of the row whose
// start tag ends at `from`: -1 when the end is not in buf yet, -2 when a
// comment, CDATA section or processing instruction inside the row makes a
// byte search unsafe (the token scan decides then).
@[direct_array_access]
fn xlsx_rows_row_end(buf []u8, from int) int {
	mut p := from
	for {
		q := xml_find(buf, `<`, p, buf.len)
		if q < 0 || q + 1 >= buf.len {
			return -1
		}
		c1 := buf[q + 1]
		if c1 == `!` || c1 == `?` {
			return -2
		}
		if c1 == `/` {
			mut k := q + 2
			mut s := k
			for k < buf.len && buf[k] != `>` && !xml_is_space(buf[k]) {
				if buf[k] == `:` {
					s = k + 1
				}
				k++
			}
			if k >= buf.len {
				return -1
			}
			if k - s == 3 && buf[s] == `r` && buf[s + 1] == `o` && buf[s + 2] == `w` {
				e := xml_find(buf, `>`, k, buf.len)
				if e < 0 {
					return -1
				}
				return e + 1
			}
		}
		p = q + 1
	}
	return -1
}

// xlsx_rows_row_end_tokens is xlsx_rows_row_end by the token scan: -1 when
// the end is not in buf yet, -3 when the row is not well-formed.
fn xlsx_rows_row_end_tokens(buf []u8, from int, final bool) int {
	mut s := XmlScanner{
		buf:   buf
		pos:   from
		final: final
	}
	mut depth := 1
	for {
		match s.next() {
			.start {
				depth++
			}
			.end {
				depth--
				if depth == 0 {
					return s.pos
				}
			}
			.empty, .text {}
			.partial {
				return -1
			}
			.eof {
				return if final { -3 } else { -1 }
			}
			.malformed {
				return -3
			}
		}
	}
	return -3
}

// next answers the walk's next item: (item, true), or (_, false) at the end
// of the sheet data. A row that cannot be read is that row's item, a
// CXER7500 err; an error is fatal (the part itself cannot be read on).
fn (mut c XlsxRowsCache) next() !(cx.Node, bool) {
	for {
		if c.has_pend {
			if c.next_no < c.pend_no {
				// a row the file skips, or one with no cell: an empty row
				c.next_no++
				mut empty := []cx.Node{}
				if item := c.shaped(mut empty) {
					return item, true
				}
				continue
			}
			c.has_pend = false
			c.next_no = c.pend_no + 1
			if c.pend_is_err {
				c.pend_is_err = false
				c.header_done = true
				e := c.pend_err
				c.pend_err = cx.mk_null()
				return e, true
			}
			mut cells := unsafe { c.pend_cells }
			c.pend_cells = []cx.Node{}
			if item := c.shaped(mut cells) {
				return item, true
			}
			continue
		}
		if c.finished {
			return cx.mk_null(), false
		}
		more := c.read_row()!
		if !more {
			c.finished = true
			return cx.mk_null(), false
		}
	}
	return cx.mk_null(), false
}

// shaped answers a row in the walk's shape (§2.2, §2.3, §2.6): padded to the
// dimension's width; under :records the first row is the header and answers
// none, and every later row is a map keyed by it (a column past the header
// keyed by its letter, as a null header cell is).
fn (mut c XlsxRowsCache) shaped(mut cells []cx.Node) ?cx.Node {
	for cells.len < c.width {
		cells << cx.mk_null()
	}
	if c.ctx.shape != xlsx_shape_records {
		return xlsx_arr(cells)
	}
	if !c.header_done {
		c.header_done = true
		for i, h in cells {
			c.names << xlsx_header_key(h, i + 1)
		}
		c.rec_shape = cx.mk_map_shape_strings(c.names) or { unsafe { nil } }
		return none
	}
	if cells.len > c.names.len {
		for c.names.len < cells.len {
			c.names << xlsx_col_letters(c.names.len + 1)
		}
		c.rec_shape = cx.mk_map_shape_strings(c.names) or { unsafe { nil } }
	}
	for cells.len < c.names.len {
		cells << cx.mk_null()
	}
	if isnil(c.rec_shape) {
		return xlsx_map(c.names, cells)
	}
	return cx.mk_shaped_map(c.rec_shape, cells)
}

// read_row scans the part forward to the next row with a cell and leaves it
// (or its err) pending; false at the end of the sheet data.
fn (mut c XlsxRowsCache) read_row() !bool {
	for {
		t := c.sc.next()
		match t {
			.partial {
				c.refill(c.sc.pos)!
			}
			.eof {
				if !c.sc.final {
					c.refill(c.sc.pos)!
					continue
				}
				if c.in_data {
					return xlsx_malformed('the sheet data is not closed')
				}
				return false
			}
			.malformed {
				return xlsx_malformed('the sheet is not well-formed XML')
			}
			.start, .empty {
				if c.skip > 0 {
					if t == .start {
						c.skip++
					}
					continue
				}
				if c.in_data {
					if c.sc.is('row') {
						if c.take_row(t)! {
							return true
						}
					} else if t == .start {
						c.skip = 1
					}
					continue
				}
				if c.sc.is('sheetData') {
					if t == .start {
						c.in_data = true
					} else {
						c.drain()!
						return false
					}
				} else if c.sc.is('dimension') {
					if dc := xlsx_dimension_cols(c.sc) {
						c.width = dc
					}
				}
			}
			.end {
				if c.skip > 0 {
					c.skip--
					continue
				}
				if c.in_data && c.sc.is('sheetData') {
					c.in_data = false
					c.drain()!
					return false
				}
			}
			.text {}
		}
	}
	return false
}

// take_row reads the row element whose start tag the scanner just read, once
// it lies whole in the window: its number, then its cells. true when it is
// pending (a row with a cell, or the err of one that cannot be read); false
// for a row with no cell, which only an empty row stands for.
fn (mut c XlsxRowsCache) take_row(t XmlTok) !bool {
	mut start := c.sc.tok_start
	mut end := c.sc.pos
	if t == .start {
		for {
			mut q := xlsx_rows_row_end(c.sc.buf, c.sc.pos)
			if q == -2 {
				q = xlsx_rows_row_end_tokens(c.sc.buf, c.sc.pos, c.sc.final)
			}
			if q >= 0 {
				end = q
				break
			}
			if q == -3 || c.sc.final {
				return xlsx_malformed('the sheet data is not closed')
			}
			// the row runs past the window: keep it from its start, read on
			c.refill(start)!
			start = 0
			if c.sc.next() != .start {
				return xlsx_malformed('the sheet data is not closed')
			}
		}
	}
	xml := c.sc.buf[start..end]
	c.sc.pos = end
	mut rs := XmlScanner{
		buf: xml
	}
	rs.next()
	r := rs.attr_int('r') or { c.last_no + 1 }
	mut slot := r
	mut perr := ''
	if r < 1 || r > xlsx_max_rows {
		perr = 'a row number out of range'
		slot = c.last_no + 1
	} else if r < c.next_no {
		perr = 'row ${r}: the row comes after row ${c.next_no - 1} (a streaming read answers rows in file order)'
		slot = c.next_no
	}
	if slot < c.next_no {
		slot = c.next_no
	}
	if perr == '' {
		mut cells := []cx.Node{}
		if t == .start {
			cells = xlsx_rows_cells(mut rs, mut c, r) or {
				perr = err.msg().all_after('E_XLSX_MALFORMED: ')
				[]cx.Node{}
			}
		}
		c.last_no = r
		if perr == '' {
			if cells.len == 0 {
				return false
			}
			c.has_pend = true
			c.pend_no = r
			c.pend_cells = cells
			return true
		}
	} else {
		c.last_no = slot
	}
	c.has_pend = true
	c.pend_no = slot
	c.pend_is_err = true
	c.pend_err = mk_err(xlsx_err_malformed, 'E_XLSX_MALFORMED: sheet "${c.name}": ${perr}')
	return true
}

// xlsx_rows_cells reads the cells of the row element the scanner just opened,
// up to its end tag, each through the read path's read_cell as
// xlsx_read_sheet reads it; any other child of the row is skipped.
fn xlsx_rows_cells(mut sc XmlScanner, mut c XlsxRowsCache, row_no int) ![]cx.Node {
	mut cur := []cx.Node{cap: c.width}
	mut col := 0
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if !sc.is('c') {
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('row ${row_no}: the row is not well-formed XML')
					}
					continue
				}
				ccol, node := c.ctx.read_cell(mut sc, t, row_no, col, mut c.bufs)!
				col = ccol
				xlsx_place(mut cur, col, node)
			}
			.end {
				return cur
			}
			.text {}
			else {
				return xlsx_malformed('row ${row_no}: the row is not well-formed XML')
			}
		}
	}
	return cur
}

// xlsx_rows_pull is xlsx:rows' pull hook: the walk's next row in its shape,
// a row that cannot be read as its CXER7500 err item, none at the end of the
// sheet data. source_args is [name, handle, 1-based sheet position, shape].
// A handle closed under the walk, a refused read, or a part that cannot be
// read on answers its err as the walk's last item.
fn xlsx_rows_pull(mut src cx.IteratorNode) ?cx.Node {
	if src.source_args.len > 4 {
		return none
	}
	if refusal := cap_guard('read', 'xlsx-rows-iter') {
		src.source_args << cx.mk_null()
		return refusal
	}
	mut h, errn, ok := io_get_open(src.source_args[1])
	if !ok {
		src.source_args << cx.mk_null()
		return errn
	}
	walk := voidptr(&src)
	mut c := h.xlsx_rows
	if src.consumed == 0 || c == unsafe { nil } || c.walk != walk {
		size, herr := xlsx_rows_handle_size(h)
		if e := herr {
			src.source_args << cx.mk_null()
			return e
		}
		pos := int(scalar_int(src.source_args[2]) or { i64(0) })
		shape := int(scalar_int(src.source_args[3]) or { i64(0) })
		c = xlsx_rows_start(h.file, size, pos, shape, walk) or {
			src.source_args << cx.mk_null()
			return xlsx_err_node(err)
		}
		h.xlsx_rows = c
	}
	item, got := c.next() or {
		h.xlsx_rows = unsafe { nil }
		src.source_args << cx.mk_null()
		msg := err.msg().replace_once('E_XLSX_MALFORMED: ', 'E_XLSX_MALFORMED: sheet "${c.name}": ')
		return xlsx_err_node(error(msg))
	}
	if !got {
		// the walk's state goes with its end: the shared strings and the
		// window are not held by a spent handle
		h.xlsx_rows = unsafe { nil }
		src.source_args << cx.mk_null()
		return none
	}
	src.consumed++
	return item
}

// ── the streaming writer (§3.4) ──────────────────────────────────────
//
// A writer is an XlsxZipWriter (stdlib_xlsx_stream.v) over the handle, the
// write path's XlsxWCtx (stdlib_xlsx_write.v) with inline text (§4: no
// shared-strings table grows with the rows), and the sheet in progress. Each
// worksheet entry is opened by write-sheet and its rows are written by the
// write path's write_row into a builder handed to the entry's deflater every
// 64 KB; the next write-sheet or finish closes it. finish writes the parts
// that depend on every sheet and style — content types, relationships,
// properties, the workbook, the stylesheet — then the central directory,
// listing the parts in emit's order (the worksheets after the fixed parts,
// though they come first in the file). The handle stays open.
//
// The worksheet carries no `dimension` element: its rectangle is known only
// when the sheet ends, after the element's place in the part (it is advisory,
// §4).

// the writers, by id: allocated with the module's consts, before any thread
const xlsx_writer_reg = new_handle_registry()

@[heap]
struct XlsxWriterState {
mut:
	handle     cx.Node // the io handle element
	zip        &XlsxZipWriter = unsafe { nil }
	ctx        XlsxWCtx
	opts       cx.Node // writer-with-opts' map (defined-names read at finish)
	names      []string
	seen       map[string]bool
	sheet_open bool
	sheet      string
	row        int // rows written to the sheet in progress
	merged_xml string
	protect    bool // the sheet in progress's `protect` (§2.1)
	sb         strings.Builder
	finished   bool
}

// XlsxHandleSink writes the archive's bytes to the handle.
struct XlsxHandleSink {
mut:
	h &IoHandle
}

fn (mut s XlsxHandleSink) write(data []u8) ! {
	if !s.h.is_open {
		return error('cx-err:CXER3409|${io_handle_closed}')
	}
	io_h_write(mut s.h, data) or { return error('io|${err.msg()}') }
}

// xlsx_writer_err turns an error of the writer's path into its err value:
// `code|message` (the zip writer's form), io's write failures, or the write
// path's E_XLSX_* messages.
fn xlsx_writer_err(e IError, path string) cx.Node {
	msg := e.msg()
	if msg.starts_with('io|') {
		return io_os_err('write', path, msg[3..])
	}
	if msg.starts_with('cx-err:') {
		if idx := msg.index('|') {
			ecode := msg[..idx]
			text := msg[idx + 1..]
			if ecode == 'cx-err:CXER3409' {
				return mk_err(ecode, text)
			}
			mnemonic := match ecode {
				xlsx_err_writer_state { 'E_XLSX_WRITER_STATE' }
				xlsx_err_unsupported { 'E_XLSX_UNSUPPORTED' }
				xlsx_err_malformed { 'E_XLSX_MALFORMED' }
				else { 'E_XLSX_INVALID' }
			}

			body := if text.starts_with('E_XLSX_') { text } else { '${mnemonic}: ${text}' }
			return mk_err(ecode, body)
		}
	}
	if msg.starts_with('E_XLSX_UNSUPPORTED') {
		return mk_err(xlsx_err_unsupported, msg)
	}
	if msg.starts_with('E_XLSX_') {
		return mk_err(xlsx_err_invalid, msg)
	}
	return mk_err(xlsx_err_invalid, 'E_XLSX_INVALID: ${msg}')
}

fn xlsx_writer_state_err(msg string) cx.Node {
	return mk_err(xlsx_err_writer_state, 'E_XLSX_WRITER_STATE: ${msg}')
}

// xlsx_writer_handle_check — writer's handle: a regular file opened for
// writing and still empty (the archive's offsets count from its first byte),
// else CXER7505.
fn xlsx_writer_handle_check(h &IoHandle) ?cx.Node {
	if h.is_std || h.child_fd >= 0 {
		return mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: writer writes a seekable file; ${h.path} is a standard stream or a pipe')
	}
	if !h.writable {
		return mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: writer writes a handle opened for writing; ${h.path} is opened "${h.mode}"')
	}
	st := C.stat{}
	if C.fstat(h.file.fd, &st) != 0 || (u32(st.st_mode) & u32(C.S_IFMT)) != u32(C.S_IFREG) {
		return mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: writer writes a seekable file; ${h.path} is not a regular file')
	}
	if i64(st.st_size) != 0 {
		return mk_err(xlsx_err_handle,
			'E_XLSX_HANDLE: writer writes a new workbook; ${h.path} is not empty (open it "w")')
	}
	return none
}

// xlsx_writer_of answers the writer an `[xlsx-writer id=N …]` element names,
// with its handle checked open (io's CXER3409 otherwise).
fn xlsx_writer_of(n cx.Node) (&XlsxWriterState, &IoHandle, ?cx.Node) {
	nil_w := unsafe { &XlsxWriterState(nil) }
	nil_h := unsafe { &IoHandle(nil) }
	el := meta_unwrap(n)
	mut id := -1
	if el.is_element() && el.element_head().name == 'xlsx-writer' {
		for a in el.element().attrs {
			if a.name == 'id' {
				id = int(cx.scalar_value_str_public(a.value).int())
			}
		}
	}
	mut reg := xlsx_writer_reg
	mut p := unsafe { nil }
	if id > 0 {
		p = reg.get(id)
	}
	if p == unsafe { nil } {
		return nil_w, nil_h, mk_err('cx-err:CXER0100',
			'E_OPERAND_KIND: expected a writer element [xlsx-writer …] answered by xlsx:writer')
	}
	w := unsafe { &XlsxWriterState(p) }
	if w.finished {
		return w, nil_h, xlsx_writer_state_err('the writer is finished')
	}
	h, errn, ok := io_get_open(w.handle)
	if !ok {
		return w, nil_h, errn
	}
	return w, h, none
}

fn xlsx_writer_builtin(name string, args []cx.Node) ?cx.Node {
	if name !in ['xlsx-writer', 'xlsx-write-sheet', 'xlsx-write-row', 'xlsx-finish'] {
		return none
	}
	if d := cap_guard('write', name) {
		return d
	}
	if name == 'xlsx-writer' {
		if args.len < 2 {
			return none
		}
		return xlsx_writer_new(args[0], args[1])
	}
	if args.len < 1 {
		return none
	}
	mut w, h, werr := xlsx_writer_of(args[0])
	if e := werr {
		return e
	}
	match name {
		'xlsx-write-sheet' {
			if args.len < 3 {
				return none
			}
			w.start_sheet(args[1], args[2]) or { return xlsx_writer_err(err, h.path) }
		}
		'xlsx-write-row' {
			if args.len < 2 {
				return none
			}
			if !w.sheet_open {
				return xlsx_writer_state_err('write-row with no sheet started (write-sheet first)')
			}
			w.put_row(args[1]) or { return xlsx_writer_err(err, h.path) }
		}
		else {
			w.finish() or { return xlsx_writer_err(err, h.path) }
			mut hh := unsafe { h }
			hh.file.flush()
		}
	}

	return cx.mk_null()
}

// xlsx_writer_new — writer / writer-with-opts: the handle checked, the options
// (defined-names, date-system: §2.1's keys and rules) read, nothing written.
fn xlsx_writer_new(handle cx.Node, opts_in cx.Node) cx.Node {
	mut h, errn, ok := io_get_open(handle)
	if !ok {
		return errn
	}
	if e := xlsx_writer_handle_check(h) {
		return e
	}
	opts := meta_unwrap(opts_in)
	if !opts.is_map_node() {
		return mk_err(xlsx_err_invalid,
			'E_XLSX_INVALID: writer-with-opts: opts is a map, got ${xlsx_w_desc(opts)}')
	}
	xlsx_w_closed_keys(opts, ['defined-names', 'date-system'], 'writer-with-opts') or {
		return xlsx_writer_err(err, h.path)
	}
	epoch1904 := xlsx_w_date_system(opts) or { return xlsx_writer_err(err, h.path) }
	xlsx_w_opt_seq(opts, 'defined-names', 'writer-with-opts') or {
		return xlsx_writer_err(err, h.path)
	}
	mut w := &XlsxWriterState{
		handle: handle
		zip:    xlsx_zip_writer_new(&XlsxHandleSink{
			h: h
		})
		ctx:    XlsxWCtx{
			inline_str: true
			epoch1904:  epoch1904
		}
		opts:   opts
		sb:     strings.new_builder(xlsx_w_flush_at + 8192)
	}
	w.ctx.styles.init()
	mut reg := xlsx_writer_reg
	id := reg.add(voidptr(w))
	hid := io_handle_of(handle) or { 0 }
	return cx.mk_element(cx.Element{
		name:  'xlsx-writer'
		attrs: [
			cx.Attribute{
				name:  'id'
				value: cx.sv_of(i64(id))
			},
			cx.Attribute{
				name:  'handle'
				value: cx.sv_of(i64(hid))
			},
		]
	})
}

// flush hands the builder's XML to the open entry once it holds a block.
fn (mut w XlsxWriterState) flush(force bool) ! {
	if w.sb.len == 0 || (!force && w.sb.len < xlsx_w_flush_at) {
		return
	}
	data := unsafe { (&u8(w.sb.data)).vbytes(w.sb.len) }
	w.zip.write(data)!
	w.sb.go_back_to(0)
}

// start_sheet — write-sheet: the name (§2.1's rules) and the sheet options
// (columns, merged: emit's checks) read first, then the sheet in progress
// ended and the new worksheet entry begun up to its rows.
fn (mut w XlsxWriterState) start_sheet(name_in cx.Node, opts_in cx.Node) ! {
	name := xlsx_w_str(name_in) or {
		return xlsx_w_fail('write-sheet: the sheet name is a string, got ${xlsx_w_desc(meta_unwrap(name_in))}')
	}
	opts := meta_unwrap(opts_in)
	if !opts.is_map_node() {
		return xlsx_w_fail('write-sheet-with-opts: opts is a map, got ${xlsx_w_desc(opts)}')
	}
	xlsx_w_closed_keys(opts, ['columns', 'merged', 'protect'], 'write-sheet-with-opts')!
	merged_xml := xlsx_w_merged_xml(name, xlsx_w_opt_seq(opts, 'merged', 'sheet "${name}"')!)!
	protect := xlsx_w_protect(opts, 'write-sheet-with-opts')!
	mut seen := w.seen.clone()
	xlsx_w_sheet_name_ok(name, mut seen)!
	// the columns last: an unlocked column interns its format in the
	// stylesheet, which a refused sheet must not leave behind
	columns := xlsx_w_opt_seq(opts, 'columns', 'sheet "${name}"')!
	cols_xml, unlocked := xlsx_w_cols_xml(name, columns, mut w.ctx.styles)!
	w.end_sheet()!
	w.ctx.unlocked = unlocked
	w.protect = protect
	w.seen = seen.move()
	w.names << name
	w.zip.begin_entry('xl/worksheets/sheet${w.names.len}.xml', true)!
	w.sheet_open = true
	w.sheet = name
	w.row = 0
	w.merged_xml = merged_xml
	// emit's worksheet head (stdlib_xlsx_write.v), less the dimension
	xlsx_w_sheet_head(mut w.sb, '', w.names.len == 1, cols_xml)
	w.sb.write_string('<sheetData>')
}

// end_sheet closes the sheet in progress: emit's worksheet tail (the merged
// ranges, the page margins), then the entry.
fn (mut w XlsxWriterState) end_sheet() ! {
	if !w.sheet_open {
		return
	}
	w.sb.write_string('</sheetData>')
	xlsx_w_sheet_tail(mut w.sb, w.merged_xml, w.protect)
	w.flush(true)!
	w.zip.end_entry()!
	w.sheet_open = false
	w.merged_xml = ''
	w.protect = false
	w.ctx.unlocked = []bool{}
}

// put_row — write-row: the next row of the sheet in progress, through the
// write path's write_row. A refused row writes nothing and takes no row
// number.
fn (mut w XlsxWriterState) put_row(row_in cx.Node) ! {
	items := xlsx_w_arr(row_in) or {
		return xlsx_w_fail('sheet "${w.sheet}", row ${w.row + 1} is an array, got ${xlsx_w_desc(meta_unwrap(row_in))}')
	}
	r := w.row + 1
	if r > xlsx_w_max_rows {
		return xlsx_w_fail('sheet "${w.sheet}": row ${r} is above the ${xlsx_w_max_rows}-row limit')
	}
	mark := w.sb.len
	w.ctx.write_row(mut w.sb, w.sheet, r, items) or {
		w.sb.go_back_to(mark)
		return err
	}
	w.row = r
	w.flush(false)!
}

// finish — the last sheet ended, then the workbook-wide parts, the central
// directory in emit's part order, and the writer closed to every later verb.
fn (mut w XlsxWriterState) finish() ! {
	if w.names.len == 0 && !w.sheet_open {
		return xlsx_w_fail('finish: no sheet was written (a workbook carries at least one sheet)')
	}
	defined := xlsx_w_defined_names(w.opts, w.names)!
	w.end_sheet()!
	n := w.names.len
	w.zip.add_entry('[Content_Types].xml', xlsx_w_content_types(n, false).bytes(), true)!
	w.zip.add_entry('_rels/.rels', xlsx_w_root_rels().bytes(), true)!
	w.zip.add_entry('docProps/app.xml', xlsx_w_app().bytes(), true)!
	w.zip.add_entry('docProps/core.xml', xlsx_w_core().bytes(), true)!
	w.zip.add_entry('xl/workbook.xml', xlsx_w_workbook(w.names, defined, w.ctx.epoch1904).bytes(),
		true)!
	w.zip.add_entry('xl/_rels/workbook.xml.rels', xlsx_w_workbook_rels(n, false).bytes(), true)!
	w.zip.add_entry('xl/styles.xml', w.ctx.styles.xml().bytes(), true)!
	// the directory lists the fixed parts first, as emit's does
	sheets := w.zip.records[..n].clone()
	mut recs := w.zip.records[n..].clone()
	recs << sheets
	w.zip.records = recs
	w.zip.finish()!
	w.finished = true
	w.sb = strings.new_builder(0)
}
