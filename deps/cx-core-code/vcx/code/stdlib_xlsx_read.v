module code

import cx

// stdlib_xlsx_read.v — xlsx-parse and xlsx-sheet-names (xlsx.md §2, §3.1, §4, §7):
// the package (the zip directory, the relationships that locate the workbook,
// its sheets, the shared strings and the stylesheet), the workbook part, the
// shared-strings part, the stylesheet (every cell format's number-format code,
// its date kind and its §2.5 style map, each computed once per format and
// shared by every cell that names it), and the worksheet parts read in one
// pass of the byte-level scanner (stdlib_xlsx_xml.v) into the §2.2 values,
// the §2.3 cell maps or the §2.6 records.
//
// The streaming read (stdlib_xlsx_rows_*.v, §3.3) reads through the same
// functions: the entry checks (xlsx_entry_supported, xlsx_entry_payload), the
// part location (xlsx_book_parts, xlsx_sheet_index), the shared-strings and
// stylesheet readers, and the cell reader (XlsxReadCtx.read_cell).
//
// Errors travel inside the read path as `'${code}|message'` (the zip read
// side's convention) and become err values at the two entry points.

const xlsx_ole_magic = [u8(0xD0), 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1]
const xlsx_ods_mimetype = 'application/vnd.oasis.opendocument.spreadsheet'
const xlsx_max_rows = 1048576
const xlsx_max_cols = 16384

const xlsx_shape_values = 0
const xlsx_shape_cells = 1
const xlsx_shape_records = 2

fn xlsx_malformed(msg string) IError {
	return error('${xlsx_err_malformed}|E_XLSX_MALFORMED: ${msg}')
}

// xlsx_err_node turns a read-path error into the err value: the zip
// container's own codes fold into the band (an unsupported method or an
// encrypted entry is CXER7501, every other container failure CXER7500).
fn xlsx_err_node(e IError) cx.Node {
	msg := e.msg()
	if idx := msg.index('|') {
		ecode := msg[..idx]
		text := msg[idx + 1..]
		if ecode.starts_with('cx-err:CXER75') {
			return mk_err(ecode, text)
		}
		if ecode == zip_err_unsupported {
			return mk_err(xlsx_err_unsupported, 'E_XLSX_UNSUPPORTED: ${text}')
		}
		return mk_err(xlsx_err_malformed, 'E_XLSX_MALFORMED: ${text}')
	}
	return mk_err(xlsx_err_malformed, 'E_XLSX_MALFORMED: ${msg}')
}

// ── entry points ──────────────────────────────────────────────────────

fn xlsx_parse(b []u8, opts cx.Node) cx.Node {
	o := xlsx_read_opts(opts) or { return xlsx_err_node(err) }
	pkg := xlsx_open_package(b) or { return xlsx_err_node(err) }
	if pkg.is_ods() {
		// §4: an ods through parse honors shape and sheets as an xlsx does
		return ods_parse_with_opts(b, opts)
	}
	return xlsx_parse_package(pkg, o) or { return xlsx_err_node(err) }
}

fn xlsx_sheet_names(b []u8) cx.Node {
	pkg := xlsx_open_package(b) or { return xlsx_err_node(err) }
	names := if pkg.is_ods() {
		xlsx_ods_table_names(pkg) or { return xlsx_err_node(err) }
	} else {
		wb_part := pkg.workbook_part() or { return xlsx_err_node(err) }
		xml := pkg.read(wb_part) or { return xlsx_err_node(err) }
		book := xlsx_read_workbook(xml) or { return xlsx_err_node(err) }
		book.sheet_names()
	}
	mut items := []cx.Node{cap: names.len}
	for nm in names {
		items << cx.mk_string(nm)
	}
	return xlsx_seq(items)
}

// ── options (§3.1) ────────────────────────────────────────────────────

struct XlsxOpts {
	shape      int
	sheets     []cx.Node
	has_sheets bool
}

fn xlsx_invalid(msg string) IError {
	return error('${xlsx_err_invalid}|E_XLSX_INVALID: ${msg}')
}

// xlsx_seq_items answers the items of a sequence or array value.
fn xlsx_seq_items(n cx.Node) ?[]cx.Node {
	if n.is_array_node() {
		return n.array_items() // cx-examples#249: the compact array value
	}
	if n.is_element() {
		el := n.element()
		if el.name == '__cx_seq__' || el.name == '__cx_arr__' || el.name == ''
			|| el.name == 'sequence' || el.name == 'array' {
			return el.items
		}
	}
	return none
}

fn xlsx_atom_name(n cx.Node) ?string {
	if n.is_scalar_node() && n.scalar_kind() == .atom_type {
		v := n.scalar_value()
		if v.is_string() {
			return v.string_value().trim_left(':')
		}
	}
	return none
}

fn xlsx_read_opts(opts cx.Node) !XlsxOpts {
	if !opts.is_map_node() {
		return xlsx_invalid('parse-with-opts: opts must be a map')
	}
	mut shape := xlsx_shape_values
	mut sheets := []cx.Node{}
	mut has_sheets := false
	for e in opts.map_entries() {
		k := e.key_str()
		if e.is_decl() {
			return xlsx_invalid('parse-with-opts: option "${k}" carries no value')
		}
		match k {
			'shape' {
				name := xlsx_atom_name(e.value) or { '' }
				if name == 'values' {
					shape = xlsx_shape_values
				} else if name == 'cells' {
					shape = xlsx_shape_cells
				} else if name == 'records' {
					shape = xlsx_shape_records
				} else {
					return xlsx_invalid('parse-with-opts: option "shape" must be :values, :cells or :records')
				}
			}
			'sheets' {
				items := xlsx_seq_items(e.value) or {
					return xlsx_invalid('parse-with-opts: option "sheets" must be a sequence of sheet names or 1-based positions')
				}
				for it in items {
					if !it.is_scalar_node()
						|| (it.scalar_kind() != .string_type && it.scalar_kind() != .int_type) {
						return xlsx_invalid('parse-with-opts: option "sheets" must be a sequence of sheet names or 1-based positions')
					}
				}
				sheets = items.clone()
				has_sheets = true
			}
			else {
				return xlsx_invalid('parse-with-opts: unknown option "${k}" (the keys are shape and sheets)')
			}
		}
	}
	return XlsxOpts{
		shape:      shape
		sheets:     sheets
		has_sheets: has_sheets
	}
}

// ── the package ───────────────────────────────────────────────────────

struct XlsxPackage {
	b   []u8
	dir []ZipDirEntry
mut:
	index map[string]int // lower-cased part name → directory index
}

fn xlsx_open_package(b []u8) !XlsxPackage {
	if b.len >= 8 && b[..8] == xlsx_ole_magic {
		return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: an OLE compound file (an encrypted workbook or a legacy .xls) is not read by this codec')
	}
	dir := zip_read_directory(b) or {
		msg := err.msg()
		if msg.starts_with(zip_err_unsupported) {
			return err
		}
		return xlsx_malformed('not an .xlsx package: ${msg.all_after('|')}')
	}
	mut index := map[string]int{}
	for i, e in dir {
		key := e.name.to_lower()
		if key !in index {
			index[key] = i
		}
	}
	return XlsxPackage{
		b:     b
		dir:   dir
		index: index
	}
}

fn (p &XlsxPackage) has(name string) bool {
	return name.to_lower() in p.index
}

// read answers a part's inflated bytes.
fn (p &XlsxPackage) read(name string) ![]u8 {
	i := p.index[name.to_lower()] or { return xlsx_malformed('the package has no part "${name}"') }
	return xlsx_entry_bytes(p.b, p.dir[i])!
}

// size answers a part's stated inflated size; none when the package lacks the
// part or states a size out of range.
fn (p &XlsxPackage) size(name string) ?i64 {
	i := p.index[name.to_lower()] or { return none }
	usz := p.dir[i].usz
	if usz < 0 || usz > i64(max_i32) {
		return none
	}
	return usz
}

// read_into answers a part's inflated bytes in `buf`; a `buf` shorter than the
// part is replaced by one of the part's size or `want`, the larger
// (cx-examples#403): a workbook's sheets are read one after another into one
// buffer of the largest sheet's size, where each used to inflate into its own
// (40 MB for a 200,000-row sheet of five cells), garbage once its rows were
// read, that moved the next collection's goal and the parse's peak. The
// answer is a view of `buf`, good until the next read into it.
fn (p &XlsxPackage) read_into(name string, mut buf []u8, want i64) ![]u8 {
	i := p.index[name.to_lower()] or { return xlsx_malformed('the package has no part "${name}"') }
	e := p.dir[i]
	if e.usz >= 0 && e.usz <= i64(max_i32) && i64(buf.len) < e.usz {
		unsafe { buf.free() }
		buf = []u8{len: int(if want > e.usz { want } else { e.usz })}
	}
	return xlsx_entry_bytes_into(p.b, e, mut buf)!
}

// xlsx_entry_bytes inflates one zip entry with the module's pull inflater
// (stdlib_xlsx_stream.v) into a buffer of the entry's stated size, applying
// zip_decode_entry's refusals: an encrypted entry or a method other than store
// or deflate is unsupported, a local header or payload out of bounds, a stream
// that ends short of or runs past the stated size, or a CRC-32 mismatch is
// malformed. The directory and local-header checks are xlsx_entry_supported
// and xlsx_entry_payload, which the streaming read applies to the worksheet
// entry it reads off the file.
fn xlsx_entry_bytes(b []u8, e ZipDirEntry) ![]u8 {
	mut buf := if e.usz >= 0 && e.usz <= i64(max_i32) { []u8{len: int(e.usz)} } else { []u8{} }
	return xlsx_entry_bytes_into(b, e, mut buf)!
}

// xlsx_entry_bytes_into is xlsx_entry_bytes into `buf`, at least the entry's
// stated size long: the answer is the view of its first `usz` bytes.
fn xlsx_entry_bytes_into(b []u8, e ZipDirEntry, mut buf []u8) ![]u8 {
	xlsx_entry_supported(e)!
	if e.usz > i64(max_i32) || e.csz < 0 || e.usz < 0 {
		return xlsx_malformed('entry "${e.name}": size out of range')
	}
	off := e.lfh_offset
	lh := if off >= 0 && off + 30 <= i64(b.len) { b[int(off)..int(off) + 30] } else { []u8{} }
	start := xlsx_entry_payload(e, lh, i64(b.len))!
	payload := b[int(start)..int(start + e.csz)]
	mut out := unsafe { buf[..int(e.usz)] }
	if e.method == 0 {
		if e.csz != e.usz {
			return xlsx_malformed('entry "${e.name}": stored sizes disagree')
		}
		copy(mut out, payload)
	} else {
		mut inf := xlsx_inflater_new(xlsx_slice_source(payload))
		mut got := 0
		for got < out.len {
			mut win := unsafe { out[got..] }
			n := inf.read(mut win) or {
				return xlsx_malformed('entry "${e.name}": deflate stream is malformed')
			}
			if n <= 0 {
				return xlsx_malformed('entry "${e.name}": inflated size disagrees with the directory')
			}
			got += n
		}
		mut probe := []u8{len: 1}
		extra := inf.read(mut probe) or {
			return xlsx_malformed('entry "${e.name}": deflate stream is malformed')
		}
		if extra != 0 {
			return xlsx_malformed('entry "${e.name}": inflated size disagrees with the directory')
		}
	}
	if xlsx_crc_update(0, out) != e.crc {
		return xlsx_malformed('entry "${e.name}": CRC-32 mismatch')
	}
	return out
}

// xlsx_entry_supported refuses an entry the directory marks encrypted or
// compressed by a method other than store or deflate (unsupported).
fn xlsx_entry_supported(e ZipDirEntry) ! {
	if e.flags & 1 != 0 {
		return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: entry "${e.name}" is encrypted')
	}
	if e.method != 0 && e.method != 8 {
		return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: entry "${e.name}" uses compression method ${e.method}')
	}
}

// xlsx_entry_payload checks an entry's local header and answers the offset of
// its payload in an archive of `size` bytes: `lh` is the header's 30 bytes,
// empty when the archive cannot hold them there. A header that is not one is
// malformed, one that marks the entry encrypted unsupported, and a payload
// past the archive's end malformed. The read path passes a slice of the
// bytes, the streaming read the 30 bytes read off the file.
fn xlsx_entry_payload(e ZipDirEntry, lh []u8, size i64) !i64 {
	if lh.len < 30 || zip_u32_at(lh, 0) != zip_sig_lfh {
		return xlsx_malformed('entry "${e.name}": bad local header')
	}
	if zip_u16_at(lh, 6) & 1 != 0 {
		return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: entry "${e.name}" is encrypted')
	}
	start := e.lfh_offset + 30 + i64(zip_u16_at(lh, 26)) + i64(zip_u16_at(lh, 28))
	if start + e.csz > size {
		return xlsx_malformed('entry "${e.name}": payload overruns the archive')
	}
	return start
}

// is_ods: a zip whose first entry is the OpenDocument spreadsheet mimetype (§3.1).
fn (p &XlsxPackage) is_ods() bool {
	if p.dir.len == 0 || p.dir[0].name != 'mimetype' {
		return false
	}
	data := xlsx_entry_bytes(p.b, p.dir[0]) or { return false }
	return data.bytestr().trim_space().starts_with(xlsx_ods_mimetype)
}

// workbook_part locates the workbook through the package relationship of
// type officeDocument, falling back to xl/workbook.xml.
fn (p &XlsxPackage) workbook_part() !string {
	for rel in p.rels('')! {
		if rel.typ.ends_with('/officeDocument') && p.has(rel.target) {
			return rel.target
		}
	}
	if p.has('xl/workbook.xml') {
		return 'xl/workbook.xml'
	}
	return xlsx_malformed('the package has no workbook part')
}

struct XlsxRel {
	id     string
	typ    string
	target string // resolved to a part name
}

// rels reads the relationships of `part` ('' for the package's own), each
// target resolved against the part's folder; an absent rels part is none.
fn (p &XlsxPackage) rels(part string) ![]XlsxRel {
	slash := part.last_index('/') or { -1 }
	folder := if slash >= 0 { part[..slash + 1] } else { '' }
	base := if slash >= 0 { part[slash + 1..] } else { part }
	rels_name := '${folder}_rels/${base}.rels'
	if !p.has(rels_name) {
		return []
	}
	xml := p.read(rels_name)!
	mut out := []XlsxRel{}
	mut sc := XmlScanner{
		buf: xml
	}
	for {
		t := sc.next()
		if t == .eof || t == .malformed || t == .partial {
			break
		}
		if (t == .start || t == .empty) && sc.is('Relationship') {
			if sc.attr_eq('TargetMode', 'External') {
				continue
			}
			target := sc.attr_str('Target') or { continue }
			out << XlsxRel{
				id:     sc.attr_str('Id') or { '' }
				typ:    sc.attr_str('Type') or { '' }
				target: xlsx_resolve_target(folder, target)
			}
		}
	}
	return out
}

// xlsx_resolve_target resolves a relationship target against the source
// part's folder: an absolute target is package-rooted; `.` and `..` fold.
fn xlsx_resolve_target(folder string, target string) string {
	joined := if target.starts_with('/') { target[1..] } else { folder + target }
	if !joined.contains('./') {
		return joined
	}
	mut parts := []string{}
	for seg in joined.split('/') {
		if seg == '.' || seg == '' {
			continue
		}
		if seg == '..' {
			if parts.len > 0 {
				parts.delete_last()
			}
			continue
		}
		parts << seg
	}
	return parts.join('/')
}

// ── the workbook part ─────────────────────────────────────────────────

struct XlsxSheetRef {
	name string
	rid  string
}

struct XlsxDefinedName {
	name  string
	text  string
	local int = -1
}

struct XlsxBook {
mut:
	sheets   []XlsxSheetRef
	date1904 bool
	names    []XlsxDefinedName
}

fn (b &XlsxBook) sheet_names() []string {
	return b.sheets.map(it.name)
}

fn xlsx_read_workbook(xml []u8) !XlsxBook {
	mut book := XlsxBook{}
	mut sc := XmlScanner{
		buf: xml
	}
	mut text := []u8{}
	for {
		t := sc.next()
		match t {
			.eof {
				break
			}
			.start, .empty {
				if sc.is('sheet') {
					name := sc.attr_str('name') or {
						return xlsx_malformed('workbook: a sheet has no name')
					}
					book.sheets << XlsxSheetRef{
						name: name
						rid:  sc.attr_str('id') or { '' }
					}
				} else if sc.is('workbookPr') {
					book.date1904 = sc.attr_bool('date1904') or { false }
				} else if sc.is('definedName') {
					name := sc.attr_str('name') or { '' }
					local := sc.attr_int('localSheetId') or { -1 }
					text.clear()
					xlsx_collect_text(mut sc, mut text)!
					book.names << XlsxDefinedName{
						name:  name
						text:  text.bytestr()
						local: local
					}
				}
			}
			.end, .text {}
			else {
				return xlsx_malformed('workbook: the part is not well-formed XML')
			}
		}
	}
	return book
}

// xlsx_collect_text appends the decoded character data of the element just
// opened (its descendants' text too) up to its end tag.
fn xlsx_collect_text(mut sc XmlScanner, mut out []u8) ! {
	if sc.tok == .empty {
		return
	}
	mut depth := 1
	for {
		match sc.next() {
			.text {
				sc.append_text(mut out)
			}
			.start {
				depth++
			}
			.end {
				depth--
				if depth == 0 {
					return
				}
			}
			.empty {}
			else {
				return xlsx_malformed('an element is not closed')
			}
		}
	}
}

// xlsx_collect_rich appends the text of a shared or inline string (`si`,
// `is`): its `t` and its rich runs' `r/t`, concatenated; phonetic runs
// (`rPh`) are left out (§4).
fn xlsx_collect_rich(mut sc XmlScanner, mut out []u8) ! {
	if sc.tok == .empty {
		return
	}
	mut depth := 1
	mut t_depth := 0
	for {
		match sc.next() {
			.text {
				if t_depth > 0 {
					sc.append_text(mut out)
				}
			}
			.start {
				if sc.is('rPh') {
					if !sc.skip_element() {
						return xlsx_malformed('a string item is not closed')
					}
					continue
				}
				depth++
				if t_depth == 0 && sc.is('t') {
					t_depth = depth
				}
			}
			.end {
				if t_depth == depth {
					t_depth = 0
				}
				depth--
				if depth == 0 {
					return
				}
			}
			.empty {}
			else {
				return xlsx_malformed('a string item is not closed')
			}
		}
	}
}

// ── text escapes ──────────────────────────────────────────────────────

// xlsx_text_string answers a text's bytes as a string with its ECMA-376
// `_xHHHH_` escapes decoded (the characters XML cannot hold; `_x005F_` is an
// escaped underscore), read left to right once as openpyxl reads them: exactly
// `_x`, four hex digits of either case, `_`; any other `_x…` stays as written.
// A high and a low surrogate escaped back to back are one character; a lone
// surrogate escape stays as written.
@[direct_array_access]
fn xlsx_text_string(b []u8) string {
	first := xlsx_find_escape(b, 0)
	if first < 0 {
		return b.bytestr()
	}
	mut out := []u8{cap: b.len}
	mut i := 0
	mut at := first
	for at >= 0 {
		unsafe { out.push_many(&u8(b.data) + i, at - i) }
		cp := xlsx_escape_cp(b, at)
		if cp >= 0xD800 && cp <= 0xDBFF {
			lo := if at + 7 < b.len && xlsx_is_escape(b, at + 7) { xlsx_escape_cp(b, at + 7) } else { u32(0) }
			if lo >= 0xDC00 && lo <= 0xDFFF {
				xml_put_utf8(mut out, 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00))
				i = at + 14
			} else {
				unsafe { out.push_many(&u8(b.data) + at, 7) }
				i = at + 7
			}
		} else if cp >= 0xDC00 && cp <= 0xDFFF {
			unsafe { out.push_many(&u8(b.data) + at, 7) }
			i = at + 7
		} else {
			xml_put_utf8(mut out, cp)
			i = at + 7
		}
		at = xlsx_find_escape(b, i)
	}
	unsafe { out.push_many(&u8(b.data) + i, b.len - i) }
	return out.bytestr()
}

// xlsx_text_view — xlsx_text_string over a view (a copy either way).
fn xlsx_text_view(v string) string {
	if !v.contains('_x') {
		return v.clone()
	}
	return xlsx_text_string(v.bytes())
}

@[direct_array_access]
fn xlsx_is_hex(c u8) bool {
	return (c >= `0` && c <= `9`) || (c >= `a` && c <= `f`) || (c >= `A` && c <= `F`)
}

// xlsx_is_escape — `_xHHHH_` starts at b[at].
@[direct_array_access]
fn xlsx_is_escape(b []u8, at int) bool {
	return at + 7 <= b.len && b[at] == `_` && b[at + 1] == `x` && xlsx_is_hex(b[at + 2])
		&& xlsx_is_hex(b[at + 3]) && xlsx_is_hex(b[at + 4]) && xlsx_is_hex(b[at + 5])
		&& b[at + 6] == `_`
}

// xlsx_find_escape answers the offset of the next `_xHHHH_` at or after `from`, or -1.
fn xlsx_find_escape(b []u8, from int) int {
	mut p := from
	for {
		q := xml_find(b, `_`, p, b.len)
		if q < 0 {
			return -1
		}
		if xlsx_is_escape(b, q) {
			return q
		}
		p = q + 1
	}
	return -1
}

@[direct_array_access]
fn xlsx_escape_cp(b []u8, at int) u32 {
	mut cp := u32(0)
	for k in at + 2 .. at + 6 {
		c := b[k]
		d := if c >= `0` && c <= `9` {
			u32(c - `0`)
		} else if c >= `a` && c <= `f` {
			u32(c - `a` + 10)
		} else {
			u32(c - `A` + 10)
		}
		cp = cp * 16 + d
	}
	return cp
}

// ── the shared strings ────────────────────────────────────────────────

fn xlsx_read_shared_strings(xml []u8) ![]cx.Node {
	mut sc := XmlScanner{
		buf: xml
	}
	mut out := []cx.Node{}
	mut text := []u8{cap: 256}
	for {
		t := sc.next()
		match t {
			.eof {
				break
			}
			.start, .empty {
				if sc.is('si') {
					text.clear()
					xlsx_collect_rich(mut sc, mut text)!
					out << cx.mk_string(xlsx_text_string(text))
				} else if sc.is('sst') {
					if n := sc.attr_int('uniqueCount') {
						if n > out.cap && n < 64 * 1024 * 1024 {
							out = []cx.Node{cap: n}
						}
					}
				}
			}
			.end, .text {}
			else {
				return xlsx_malformed('sharedStrings: the part is not well-formed XML')
			}
		}
	}
	return out
}

// ── the stylesheet (§2.4, §2.5) ───────────────────────────────────────

struct XlsxFont {
mut:
	name      string
	size      string
	bold      bool
	italic    bool
	strike    bool
	underline string // '' none, 'single', 'double', …
	color     string // RRGGBB, '' when the font carries no rgb
}

struct XlsxBorder {
mut:
	top    string
	bottom string
	left   string
	right  string
}

struct XlsxXfRaw {
mut:
	num_fmt  int
	font     int
	fill     int
	border   int
	halign   string
	valign   string
	wrap     bool
}

// XlsxXf is one cell format, resolved once: its number-format code, the date
// kind that code gives a number, and the §2.5 style map its cells share.
struct XlsxXf {
	kind      XlsxSerialKind = .number
	has_fmt   bool
	fmt_node  cx.Node
	has_style bool
	style     cx.Node
}

// xlsx_rgb reads an ARGB or RGB color as RRGGBB (the alpha byte dropped).
fn xlsx_rgb(raw string) string {
	if raw.len == 8 {
		return raw[2..]
	}
	if raw.len == 6 {
		return raw
	}
	return ''
}

fn xlsx_read_styles(xml []u8) ![]XlsxXf {
	mut sc := XmlScanner{
		buf: xml
	}
	mut num_fmts := map[int]string{}
	mut fonts := []XlsxFont{}
	mut fills := []string{}
	mut borders := []XlsxBorder{}
	mut xfs := []XlsxXfRaw{}
	for {
		t := sc.next()
		match t {
			.eof {
				break
			}
			.start, .empty {
				if sc.is('numFmt') {
					id := sc.attr_int('numFmtId') or { continue }
					num_fmts[id] = sc.attr_str('formatCode') or { 'General' }
				} else if sc.is('fonts') && t == .start {
					xlsx_read_fonts(mut sc, mut fonts)!
				} else if sc.is('fills') && t == .start {
					xlsx_read_fills(mut sc, mut fills)!
				} else if sc.is('borders') && t == .start {
					xlsx_read_borders(mut sc, mut borders)!
				} else if sc.is('cellXfs') && t == .start {
					xlsx_read_xfs(mut sc, mut xfs)!
				} else if sc.is('cellStyleXfs') || sc.is('dxfs') || sc.is('colors')
					|| sc.is('extLst') || sc.is('cellStyles') || sc.is('tableStyles') {
					if !sc.skip_element() {
						return xlsx_malformed('styles: the part is not well-formed XML')
					}
				}
			}
			.end, .text {}
			else {
				return xlsx_malformed('styles: the part is not well-formed XML')
			}
		}
	}
	return xlsx_resolve_xfs(xfs, num_fmts, fonts, fills, borders)
}

// xlsx_flag reads a font flag element (`<b/>`, `<b val="0"/>`): true unless
// its val says false.
fn xlsx_flag(sc &XmlScanner) bool {
	return sc.attr_bool('val') or { true }
}

fn xlsx_read_fonts(mut sc XmlScanner, mut fonts []XlsxFont) ! {
	mut cur := XlsxFont{}
	mut in_font := false
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if sc.is('font') {
					cur = XlsxFont{}
					in_font = t == .start
					if t == .empty {
						fonts << cur
					}
					continue
				}
				if in_font {
					if sc.is('name') {
						cur.name = sc.attr_str('val') or { '' }
					} else if sc.is('sz') {
						cur.size = sc.attr_str('val') or { '' }
					} else if sc.is('b') {
						cur.bold = xlsx_flag(sc)
					} else if sc.is('i') {
						cur.italic = xlsx_flag(sc)
					} else if sc.is('strike') {
						cur.strike = xlsx_flag(sc)
					} else if sc.is('u') {
						cur.underline = sc.attr_str('val') or { 'single' }
					} else if sc.is('color') {
						cur.color = xlsx_rgb(sc.attr_str('rgb') or { '' })
					}
				}
				if t == .start && !sc.is('font') {
					if !sc.skip_element() {
						return xlsx_malformed('styles: a font is not closed')
					}
				}
			}
			.end {
				if sc.is('font') {
					fonts << cur
					in_font = false
				} else if sc.is('fonts') {
					return
				}
			}
			.text {}
			else {
				return xlsx_malformed('styles: the fonts are not well-formed XML')
			}
		}
	}
}

fn xlsx_read_fills(mut sc XmlScanner, mut fills []string) ! {
	mut solid := false
	mut color := ''
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if sc.is('fill') {
					solid = false
					color = ''
					if t == .empty {
						fills << ''
					}
				} else if sc.is('patternFill') {
					solid = sc.attr_eq('patternType', 'solid')
				} else if sc.is('fgColor') {
					color = xlsx_rgb(sc.attr_str('rgb') or { '' })
				} else if sc.is('gradientFill') {
					if !sc.skip_element() {
						return xlsx_malformed('styles: a fill is not closed')
					}
				}
			}
			.end {
				if sc.is('fill') {
					fills << if solid { color } else { '' }
				} else if sc.is('fills') {
					return
				}
			}
			.text {}
			else {
				return xlsx_malformed('styles: the fills are not well-formed XML')
			}
		}
	}
}

fn xlsx_read_borders(mut sc XmlScanner, mut borders []XlsxBorder) ! {
	mut cur := XlsxBorder{}
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if sc.is('border') {
					cur = XlsxBorder{}
					if t == .empty {
						borders << cur
					}
					continue
				}
				style := sc.attr_str('style') or { '' }
				if sc.is('top') {
					cur.top = style
				} else if sc.is('bottom') {
					cur.bottom = style
				} else if sc.is('left') || sc.is('start') {
					cur.left = style
				} else if sc.is('right') || sc.is('end') {
					cur.right = style
				}
				if t == .start {
					if !sc.skip_element() {
						return xlsx_malformed('styles: a border is not closed')
					}
				}
			}
			.end {
				if sc.is('border') {
					borders << cur
				} else if sc.is('borders') {
					return
				}
			}
			.text {}
			else {
				return xlsx_malformed('styles: the borders are not well-formed XML')
			}
		}
	}
}

fn xlsx_read_xfs(mut sc XmlScanner, mut xfs []XlsxXfRaw) ! {
	mut cur := XlsxXfRaw{}
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if sc.is('xf') {
					cur = XlsxXfRaw{
						num_fmt: sc.attr_int('numFmtId') or { 0 }
						font:    sc.attr_int('fontId') or { 0 }
						fill:    sc.attr_int('fillId') or { 0 }
						border:  sc.attr_int('borderId') or { 0 }
					}
					if t == .empty {
						xfs << cur
					}
				} else if sc.is('alignment') {
					cur.halign = sc.attr_str('horizontal') or { '' }
					cur.valign = sc.attr_str('vertical') or { '' }
					cur.wrap = sc.attr_bool('wrapText') or { false }
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('styles: a cell format is not closed')
					}
				} else if t == .start {
					if !sc.skip_element() {
						return xlsx_malformed('styles: a cell format is not closed')
					}
				}
			}
			.end {
				if sc.is('xf') {
					xfs << cur
				} else if sc.is('cellXfs') {
					return
				}
			}
			.text {}
			else {
				return xlsx_malformed('styles: the cell formats are not well-formed XML')
			}
		}
	}
}

fn xlsx_atom(name string) cx.Node {
	return cx.mk_atom(name) or { cx.mk_null() }
}

// the §2.5 border line styles, read and written
const xlsx_border_styles = ['thin', 'medium', 'thick', 'dashed', 'dotted', 'double', 'hair', 'none']

// the §2.3 cell types, the `type` atoms of a cell map
const xlsx_type_atoms = ['number', 'text', 'bool', 'date', 'datetime', 'time', 'duration', 'error',
	'empty']

// xlsx_border_ok — the §2.5 line styles.
fn xlsx_border_ok(s string) bool {
	return s in xlsx_border_styles
}

// xlsx_resolve_xfs resolves every cell format once: its number-format code
// (a custom code by id, else the built-in id's code), the code's date kind,
// and the style map of §2.5 — a key only where the format sets a value that
// differs from the stylesheet's default (font 0, no fill, no border, general
// alignment), in the table's order.
fn xlsx_resolve_xfs(raw []XlsxXfRaw, num_fmts map[int]string, fonts []XlsxFont, fills []string, borders []XlsxBorder) []XlsxXf {
	dflt := if fonts.len > 0 { fonts[0] } else { XlsxFont{} }
	mut out := []XlsxXf{cap: raw.len}
	for x in raw {
		fmt_code := num_fmts[x.num_fmt] or { xlsx_builtin_format_code(x.num_fmt) }
		is_general := fmt_code.len == 0 || fmt_code.to_lower() == 'general'
		kind := if is_general { XlsxSerialKind.number } else { xlsx_format_kind(fmt_code) }
		mut keys := []string{}
		mut vals := []cx.Node{}
		if x.font > 0 && x.font < fonts.len {
			f := fonts[x.font]
			if f.name != '' && f.name != dflt.name {
				keys << 'font-name'
				vals << cx.mk_string(f.name)
			}
			if f.size != '' && f.size != dflt.size {
				if sz := xlsx_number_node(f.size) {
					keys << 'font-size'
					vals << sz
				}
			}
			if f.bold != dflt.bold {
				keys << 'bold'
				vals << cx.mk_bool(f.bold)
			}
			if f.italic != dflt.italic {
				keys << 'italic'
				vals << cx.mk_bool(f.italic)
			}
			if f.strike != dflt.strike {
				keys << 'strike'
				vals << cx.mk_bool(f.strike)
			}
			if f.underline != dflt.underline {
				u := match f.underline {
					'single', 'singleAccounting' { 'single' }
					'double', 'doubleAccounting' { 'double' }
					'', 'none' { 'none' }
					else { '' }
				}
				if u != '' {
					keys << 'underline'
					vals << xlsx_atom(u)
				}
			}
			if f.color != '' && f.color != dflt.color {
				keys << 'font-color'
				vals << cx.mk_string(f.color)
			}
		}
		if x.fill > 0 && x.fill < fills.len && fills[x.fill] != '' {
			keys << 'fill'
			vals << cx.mk_string(fills[x.fill])
		}
		if x.halign in ['left', 'center', 'right', 'justify'] {
			keys << 'align'
			vals << xlsx_atom(x.halign)
		}
		if x.valign in ['top', 'center'] {
			keys << 'valign'
			vals << xlsx_atom(x.valign)
		}
		if x.wrap {
			keys << 'wrap'
			vals << cx.mk_bool(true)
		}
		if x.border > 0 && x.border < borders.len {
			if bnode := xlsx_border_node(borders[x.border]) {
				keys << 'border'
				vals << bnode
			}
		}
		out << XlsxXf{
			kind:      kind
			has_fmt:   !is_general
			fmt_node:  if is_general { cx.mk_null() } else { cx.mk_string(fmt_code) }
			has_style: keys.len > 0
			style:     if keys.len > 0 { xlsx_map(keys, vals) } else { cx.mk_null() }
		}
	}
	return out
}

// xlsx_border_node — one atom when the four sides share one line style, else
// the map naming only the sides that are set (§2.5: an unset side, or one
// the file marks `none`, is absent); none when the border sets no line.
fn xlsx_border_node(b XlsxBorder) ?cx.Node {
	sides := [b.top, b.bottom, b.left, b.right]
	names := ['top', 'bottom', 'left', 'right']
	mut any_line := false
	for s in sides {
		if s != '' && s != 'none' && xlsx_border_ok(s) {
			any_line = true
		}
	}
	if !any_line {
		return none
	}
	if b.top == b.bottom && b.top == b.left && b.top == b.right {
		return xlsx_atom(b.top)
	}
	mut keys := []string{}
	mut vals := []cx.Node{}
	for i, s in sides {
		if s != '' && s != 'none' && xlsx_border_ok(s) {
			keys << names[i]
			vals << xlsx_atom(s)
		}
	}
	return xlsx_map(keys, vals)
}

// ── the worksheet parts ───────────────────────────────────────────────

// XlsxReadCtx carries what every cell of a parse reads: the shared strings,
// the resolved cell formats, the date system, the shape, the type atoms and
// the :cells map shapes (one per key set: formula, number-format, style).
struct XlsxReadCtx {
	sst       []cx.Node
	xfs       []XlsxXf
	epoch1904 bool
	shape     int
mut:
	atoms       map[string]cx.Node
	cell_shapes map[int]&cx.MapShape
	// a direct-mapped cache of the nodes of integral date serials (a sheet's
	// dates repeat: one node per distinct day, not one per cell)
	serial_keys  []i64
	serial_nodes []cx.Node
}

fn xlsx_new_ctx(sst []cx.Node, xfs []XlsxXf, epoch1904 bool, shape int) XlsxReadCtx {
	mut atoms := map[string]cx.Node{}
	for nm in xlsx_type_atoms {
		atoms[nm] = xlsx_atom(nm)
	}
	return XlsxReadCtx{
		sst:         sst
		xfs:         xfs
		epoch1904:   epoch1904
		shape:       shape
		atoms:       atoms
		serial_keys:  []i64{len: xlsx_serial_cache, init: -1}
		serial_nodes: []cx.Node{len: xlsx_serial_cache}
	}
}

const xlsx_serial_cache = 4096

// serial_node answers the date-kind node of a number cell, through the cache
// when the serial is an integral non-negative int.
@[direct_array_access]
fn (mut ctx XlsxReadCtx) serial_node(num cx.Node, kind XlsxSerialKind) cx.Node {
	if num.scalar_kind() == .int_type {
		iv := num.int_value()
		if iv >= 0 && iv < (i64(1) << 40) {
			key := (iv << 3) | i64(int(kind))
			slot := int(iv & (xlsx_serial_cache - 1))
			if ctx.serial_keys[slot] == key {
				return ctx.serial_nodes[slot]
			}
			node := xlsx_serial_node(f64(iv), kind, ctx.epoch1904)
			ctx.serial_keys[slot] = key
			ctx.serial_nodes[slot] = node
			return node
		}
		return xlsx_serial_node(f64(iv), kind, ctx.epoch1904)
	}
	return xlsx_serial_node(num.float_value(), kind, ctx.epoch1904)
}

fn (mut ctx XlsxReadCtx) cell_shape(mask int) &cx.MapShape {
	if sh := ctx.cell_shapes[mask] {
		return sh
	}
	{
		mut names := ['value', 'type']
		if mask & 1 != 0 {
			names << 'formula'
		}
		if mask & 2 != 0 {
			names << 'number-format'
		}
		if mask & 4 != 0 {
			names << 'style'
		}
		sh := cx.mk_map_shape_strings(names) or { return unsafe { nil } }
		ctx.cell_shapes[mask] = sh
		return sh
	}
}

struct XlsxSheetOut {
mut:
	rows    []cx.Node
	columns []cx.Node
	merged  []cx.Node
}

// xlsx_ref_col reads a cell reference `A1` (letters then digits) and answers
// its 1-based column and row; none when it is not one or is out of range.
@[direct_array_access]
fn xlsx_ref(b []u8, s int, e int) ?(int, int) {
	mut i := s
	mut col := 0
	for i < e {
		c := b[i]
		if c >= `A` && c <= `Z` {
			col = col * 26 + int(c - `A`) + 1
		} else if c >= `a` && c <= `z` {
			col = col * 26 + int(c - `a`) + 1
		} else {
			break
		}
		if col > xlsx_max_cols {
			return none
		}
		i++
	}
	if col == 0 || i >= e {
		return none
	}
	mut row := 0
	for i < e {
		c := b[i]
		if c < `0` || c > `9` {
			return none
		}
		row = row * 10 + int(c - `0`)
		if row > xlsx_max_rows {
			return none
		}
		i++
	}
	if row == 0 {
		return none
	}
	return col, row
}

// xlsx_range_ok — a range `A1:C3` (or one cell), `$` anchors allowed.
fn xlsx_range_ok(r string) bool {
	clean := r.replace('$', '').bytes()
	colon := clean.index(`:`)
	if colon < 0 {
		xlsx_ref(clean, 0, clean.len) or { return false }
		return true
	}
	xlsx_ref(clean, 0, colon) or { return false }
	xlsx_ref(clean, colon + 1, clean.len) or { return false }
	return true
}

// xlsx_translate_formula moves a shared formula's master text to a follower
// (cx-core-code#181, RULED: IDIOM-1; ECMA-376 Part 1 §18.3.1.40): every cell
// reference's relative row and column shift by the follower's offset from the
// master, a `$`-anchored part stays, as Excel and openpyxl's Translator read
// it — `A3*2` at B3 is `A4*2` at B4. String literals, quoted sheet names,
// function names and other names are copied; a reference moved off the sheet
// is `#REF!`. Whole-column (`A:A`) and whole-row (`1:1`) ranges shift too.
fn xlsx_translate_formula(f string, dr int, dc int) string {
	if dr == 0 && dc == 0 {
		return f
	}
	b := f.bytes()
	mut out := []u8{cap: b.len + 8}
	mut i := 0
	for i < b.len {
		c := b[i]
		if c == `"` {
			// a string literal, "" its quote
			out << c
			i++
			for i < b.len {
				out << b[i]
				if b[i] == `"` {
					if i + 1 < b.len && b[i + 1] == `"` {
						out << b[i + 1]
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		if c == `'` {
			// a quoted sheet name, '' its quote
			out << c
			i++
			for i < b.len {
				out << b[i]
				if b[i] == `'` {
					if i + 1 < b.len && b[i + 1] == `'` {
						out << b[i + 1]
						i += 2
						continue
					}
					i++
					break
				}
				i++
			}
			continue
		}
		if (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || c == `$` || c == `_`
			|| (c >= `0` && c <= `9`) {
			// a token: letters, digits, $, _ and .
			prev_ok := i == 0 || !xlsx_f_word(b[i - 1])
			mut j := i
			for j < b.len && (xlsx_f_word(b[j]) || b[j] == `$`) {
				j++
			}
			tok := b[i..j].bytestr()
			next := if j < b.len { b[j] } else { u8(0) }
			if prev_ok && next != `(` && next != `!` {
				if r := xlsx_shift_ref(tok, dr, dc) {
					out << r.bytes()
					i = j
					continue
				}
				// a whole-column or whole-row range: both sides of the colon
				if next == `:` {
					mut k := j + 1
					for k < b.len && (xlsx_f_word(b[k]) || b[k] == `$`) {
						k++
					}
					tok2 := b[j + 1..k].bytestr()
					after := if k < b.len { b[k] } else { u8(0) }
					if after != `(` && after != `!` {
						if line := xlsx_shift_line(tok, tok2, dr, dc) {
							out << line.bytes()
							i = k
							continue
						}
					}
				}
			}
			out << b[i..j]
			i = j
			continue
		}
		out << c
		i++
	}
	return out.bytestr()
}

fn xlsx_f_word(c u8) bool {
	return (c >= `A` && c <= `Z`) || (c >= `a` && c <= `z`) || (c >= `0` && c <= `9`)
		|| c == `_` || c == `.`
}

// xlsx_shift_ref shifts one A1 reference ($ anchors kept); none when tok is
// not a reference
fn xlsx_shift_ref(tok string, dr int, dc int) ?string {
	mut i := 0
	cabs := i < tok.len && tok[i] == `$`
	if cabs {
		i++
	}
	ls := i
	for i < tok.len && ((tok[i] >= `A` && tok[i] <= `Z`) || (tok[i] >= `a` && tok[i] <= `z`)) {
		i++
	}
	letters := tok[ls..i]
	if letters.len == 0 || letters.len > 3 {
		return none
	}
	rabs := i < tok.len && tok[i] == `$`
	if rabs {
		i++
	}
	ds := i
	for i < tok.len && tok[i] >= `0` && tok[i] <= `9` {
		i++
	}
	if i != tok.len || i == ds {
		return none
	}
	mut col := 0
	for ch in letters.to_upper() {
		col = col * 26 + int(ch - `A`) + 1
	}
	row := tok[ds..].int()
	if col > xlsx_max_cols || row < 1 || row > xlsx_max_rows {
		return none
	}
	nc := if cabs { col } else { col + dc }
	nr := if rabs { row } else { row + dr }
	if nc < 1 || nc > xlsx_max_cols || nr < 1 || nr > xlsx_max_rows {
		return '#REF!'
	}
	cpre := if cabs { '\$' } else { '' }
	rpre := if rabs { '\$' } else { '' }
	return cpre + xlsx_col_letters(nc) + rpre + nr.str()
}

// xlsx_shift_line shifts a whole-column (A:C) or whole-row (1:3) range
fn xlsx_shift_line(a string, b string, dr int, dc int) ?string {
	if x := xlsx_shift_part(a, dr, dc) {
		if y := xlsx_shift_part(b, dr, dc) {
			if x[0] == `#` || y[0] == `#` {
				return '#REF!'
			}
			// both sides one kind
			ac := a.trim_left('$')
			bc := b.trim_left('$')
			a_row := ac.len > 0 && ac[0] >= `0` && ac[0] <= `9`
			b_row := bc.len > 0 && bc[0] >= `0` && bc[0] <= `9`
			if ac.len > 0 && bc.len > 0 && a_row == b_row {
				return x + ':' + y
			}
		}
	}
	return none
}

fn xlsx_shift_part(p string, dr int, dc int) ?string {
	abs := p.len > 0 && p[0] == `$`
	body := if abs { p[1..] } else { p }
	if body.len == 0 {
		return none
	}
	if body.bytes().all(it >= `0` && it <= `9`) {
		r := body.int()
		nr := if abs { r } else { r + dr }
		if r < 1 || nr < 1 || nr > xlsx_max_rows {
			return '#REF!'
		}
		pre := if abs { '\$' } else { '' }
		return pre + nr.str()
	}
	if body.len <= 3 && body.bytes().all((it >= `A` && it <= `Z`) || (it >= `a` && it <= `z`)) {
		mut col := 0
		for ch in body.to_upper() {
			col = col * 26 + int(ch - `A`) + 1
		}
		nc := if abs { col } else { col + dc }
		if nc < 1 || nc > xlsx_max_cols {
			return '#REF!'
		}
		pre := if abs { '\$' } else { '' }
		return pre + xlsx_col_letters(nc)
	}
	return none
}

// xlsx_col_letters — the column letters of a 1-based column.
fn xlsx_col_letters(col int) string {
	mut n := col
	mut out := []u8{}
	for n > 0 {
		n--
		out.insert(0, u8(`A` + n % 26))
		n /= 26
	}
	return out.bytestr()
}

// xlsx_num_view reads a number cell's text: the int fast path of
// xlsx_number_node's rule (an optional sign and at most 18 digits) without a
// string copy, else xlsx_number_node itself.
@[direct_array_access]
fn xlsx_num_view(v string) ?cx.Node {
	n := v.len
	if n > 0 && n <= 19 {
		mut i := 0
		if v[0] == `-` || v[0] == `+` {
			i = 1
		}
		if i < n && n - i <= 18 {
			mut acc := i64(0)
			mut ok := true
			for k in i .. n {
				c := v[k]
				if c < `0` || c > `9` {
					ok = false
					break
				}
				acc = acc * 10 + i64(c - `0`)
			}
			if ok {
				return cx.mk_int(if v[0] == `-` { -acc } else { acc })
			}
		}
	}
	// a plain decimal or exponent number (xlsx_parse_f64's grammar, no
	// surrounding space): read in place; anything else through the shared rule
	if xlsx_plain_float(v) {
		return cx.mk_float(v.f64())
	}
	return xlsx_number_node(v)
}

// xlsx_plain_float — [sign] digits [. digits] [e|E [sign] digits], a digit
// somewhere before the exponent; the texts xlsx_number_node reads as a float.
@[direct_array_access]
fn xlsx_plain_float(v string) bool {
	n := v.len
	mut i := 0
	if n > 0 && (v[0] == `-` || v[0] == `+`) {
		i = 1
	}
	mut digits := 0
	mut dot := false
	for i < n {
		c := v[i]
		if c >= `0` && c <= `9` {
			digits++
		} else if c == `.` && !dot {
			dot = true
		} else {
			break
		}
		i++
	}
	if digits == 0 {
		return false
	}
	if i == n {
		return true
	}
	if v[i] != `e` && v[i] != `E` {
		return false
	}
	i++
	if i < n && (v[i] == `-` || v[i] == `+`) {
		i++
	}
	if i >= n {
		return false
	}
	for i < n {
		if v[i] < `0` || v[i] > `9` {
			return false
		}
		i++
	}
	return true
}

// xlsx_view_int reads a shared-string index without copying the text.
@[direct_array_access]
fn xlsx_view_int(v string) ?int {
	if v.len == 0 || v.len > 10 {
		return none
	}
	mut acc := i64(0)
	for k in 0 .. v.len {
		c := v[k]
		if c < `0` || c > `9` {
			return none
		}
		acc = acc * 10 + i64(c - `0`)
	}
	if acc > 2147483647 {
		return none
	}
	return int(acc)
}

// xlsx_iso_node reads a `t="d"` cell's ISO text: a date (10 characters) or a
// datetime; a bare clock reads as a time.
fn xlsx_iso_node(text string) ?cx.Node {
	t := text.trim_space()
	if t.len >= 5 && t[2] == `:` {
		millis := xlsx_parse_clock(t) or { return none }
		return cx.mk_scalar(.time_type, cx.sv_string(xlsx_time_text(millis)))
	}
	y, m, d, millis := xlsx_parse_iso(t)?
	date := '${y:04}-${m:02}-${d:02}'
	if t.len == 10 {
		return cx.mk_scalar(.date_type, cx.sv_string(date))
	}
	return cx.mk_scalar(.datetime_type, cx.sv_string('${date}T${xlsx_time_text(millis)}'))
}

// xlsx_v_text reads a `<v>`'s character data up to its `</v>`: a view of the
// part's bytes when it is one plain run (no copy), else decoded into
// `scratch` and a view of that. The view is only good until the scanner or
// the scratch moves on. present = false for an empty `<v/>` / `<v></v>`.
fn xlsx_v_text(mut sc XmlScanner, mut scratch []u8) !(string, bool) {
	if sc.tok == .empty {
		return '', false
	}
	t := sc.next()
	if t == .end {
		return '', false
	}
	if t == .text {
		s := sc.text_s
		e := sc.text_e
		plain := sc.cdata || !sc.text_amp
		if plain {
			t2 := sc.next()
			if t2 == .end {
				return unsafe { tos(&u8(sc.buf.data) + s, e - s) }, true
			}
			scratch.clear()
			unsafe { scratch.push_many(&u8(sc.buf.data) + s, e - s) }
			xlsx_v_rest(mut sc, mut scratch, t2)!
		} else {
			scratch.clear()
			sc.append_text(mut scratch)
			xlsx_collect_text(mut sc, mut scratch)!
		}
		return unsafe { tos(&u8(scratch.data), scratch.len) }, true
	}
	scratch.clear()
	xlsx_v_rest(mut sc, mut scratch, t)!
	return unsafe { tos(&u8(scratch.data), scratch.len) }, true
}

// xlsx_v_rest continues a `<v>` whose next token `t` was already read.
fn xlsx_v_rest(mut sc XmlScanner, mut scratch []u8, t XmlTok) ! {
	match t {
		.end {
			return
		}
		.text {
			sc.append_text(mut scratch)
		}
		.start {
			if !sc.skip_element() {
				return xlsx_malformed('a cell value is not closed')
			}
		}
		.empty {}
		else {
			return xlsx_malformed('a cell value is not closed')
		}
	}
	xlsx_collect_text(mut sc, mut scratch)!
}

// xlsx_place sets `node` at the 1-based column `col` of a row.
@[inline]
fn xlsx_place(mut row []cx.Node, col int, node cx.Node) {
	if row.len == col - 1 {
		row << node
		return
	}
	for row.len < col - 1 {
		row << cx.mk_null()
	}
	if row.len < col {
		row << node
	} else {
		row[col - 1] = node
	}
}

// XlsxCellBufs — the cell reader's scratch for one sheet: the `<v>` text
// decoded when it is not one plain run, the formula and inline-string text,
// and the sheet's shared formulas by `si`.
struct XlsxCellBufs {
mut:
	scratch  []u8 = []u8{cap: 64}
	ftext    []u8 = []u8{cap: 64}
	shared_f map[int]XlsxSharedF
}

// XlsxSharedF is a shared formula's master: its text and the cell it sits in
// (cx-core-code#181) — a follower's formula is that text translated by the
// follower's offset from it.
struct XlsxSharedF {
	text string
	row  int
	col  int
}

// read_cell reads the `<c>` element whose start (or empty) tag `t` the
// scanner just read, through its end tag: its attributes (r, s, t), its
// children (v, f, is), its §2.2 value and, under :cells, its §2.3 cell map.
// `prev` is the column of the row's cell before it (0 at the row's start);
// answers the cell's column and node. xlsx_read_sheet and the streaming read
// (xlsx_rows_cells) read every cell here.
@[direct_array_access]
fn (mut ctx XlsxReadCtx) read_cell(mut sc XmlScanner, t XmlTok, row_no int, prev int, mut bufs XlsxCellBufs) !(int, cx.Node) {
	xml := sc.buf
	want_formula := ctx.shape == xlsx_shape_cells
	// the cell's attributes in one walk: r, s, t
	mut ref_col := 0
	mut s_idx := 0
	mut ctype := u8(`n`)
	mut at := sc.attr_s
	for {
		a := sc.next_attr(at) or { break }
		at = a.next
		if a.name_e - a.local_s != 1 {
			continue
		}
		c0 := xml[a.local_s]
		if c0 == `r` {
			rc, _ := xlsx_ref(xml, a.val_s, a.val_e) or {
				return xlsx_malformed('row ${row_no}: a cell reference does not parse')
			}
			ref_col = rc
		} else if c0 == `s` {
			s_idx = xml_span_int(xml, a.val_s, a.val_e) or { 0 }
		} else if c0 == `t` {
			ln := a.val_e - a.val_s
			f0 := xml[a.val_s]
			ctype = if ln == 1 && (f0 == `n` || f0 == `s` || f0 == `b` || f0 == `e` || f0 == `d`) {
				f0
			} else if sc.span_eq(a.val_s, a.val_e, 'str') {
				u8(`S`)
			} else if sc.span_eq(a.val_s, a.val_e, 'inlineStr') {
				u8(`i`)
			} else {
				return xlsx_malformed('row ${row_no}: unknown cell type')
			}
		}
	}
	col := if ref_col > 0 { ref_col } else { prev + 1 }
	if col > xlsx_max_cols {
		return xlsx_malformed('row ${row_no}: a column above ${xlsx_max_cols}')
	}
	// the cell's children: v, f, is
	mut view := ''
	mut present := false
	mut has_f := false
	mut has_is := false
	mut formula := ''
	mut inline := ''
	if t == .start {
		for {
			ct := sc.next()
			if ct == .end {
				break
			}
			if ct == .start || ct == .empty {
				if sc.is('v') {
					view, present = xlsx_v_text(mut sc, mut bufs.scratch)!
				} else if sc.is('f') {
					has_f = true
					if want_formula {
						ft := sc.attr_eq('t', 'shared')
						si := sc.attr_int('si') or { -1 }
						bufs.ftext.clear()
						xlsx_collect_text(mut sc, mut bufs.ftext)!
						formula = bufs.ftext.bytestr()
						if ft && si >= 0 {
							if formula.len > 0 {
								bufs.shared_f[si] = XlsxSharedF{
									text: formula
									row:  row_no
									col:  col
								}
							} else if m := bufs.shared_f[si] {
								// cx-core-code#181 (RULED: IDIOM-1): the
								// master's text moved to this cell
								formula = xlsx_translate_formula(m.text, row_no - m.row,
									col - m.col)
							}
						}
					} else if !sc.skip_element() {
						return xlsx_malformed('row ${row_no}: a formula is not closed')
					}
				} else if sc.is('is') {
					bufs.ftext.clear()
					xlsx_collect_rich(mut sc, mut bufs.ftext)!
					inline = xlsx_text_string(bufs.ftext)
					has_is = true
				} else if !sc.skip_element() {
					return xlsx_malformed('row ${row_no}: a cell is not closed')
				}
			} else if ct != .text {
				return xlsx_malformed('row ${row_no}: a cell is not closed')
			}
		}
	}
	// the value (§2.2)
	mut val := cx.mk_null()
	mut is_error := false
	xf := if s_idx < ctx.xfs.len { ctx.xfs[s_idx] } else { XlsxXf{} }
	match ctype {
		`n` {
			if present {
				num := xlsx_num_view(view) or {
					return xlsx_malformed('row ${row_no}: a number cell holds "${view}"')
				}
				val = if xf.kind == .number {
					num
				} else {
					ctx.serial_node(num, xf.kind)
				}
			}
		}
		`s` {
			if present {
				idx := xlsx_view_int(view) or { -1 }
				if idx < 0 || idx >= ctx.sst.len {
					return xlsx_malformed('row ${row_no}: shared string index "${view}" out of range')
				}
				val = ctx.sst[idx]
			}
		}
		`S` {
			if present {
				val = cx.mk_string(xlsx_text_view(view))
			}
		}
		`i` {
			if has_is {
				val = cx.mk_string(inline)
			} else if present {
				val = cx.mk_string(xlsx_text_view(view))
			}
		}
		`b` {
			if present {
				val = if view == '1' || view == 'true' {
					cx.mk_bool(true)
				} else if view == '0' || view == 'false' {
					cx.mk_bool(false)
				} else {
					return xlsx_malformed('row ${row_no}: a boolean cell holds "${view}"')
				}
			}
		}
		`e` {
			if present {
				val = cx.mk_string(view.clone())
				is_error = true
			}
		}
		`d` {
			if present {
				val = xlsx_iso_node(view) or {
					return xlsx_malformed('row ${row_no}: a date cell holds "${view}"')
				}
			}
		}
		else {}
	}
	if !want_formula || (val.is_null() && !has_f && !xf.has_fmt && !xf.has_style) {
		return col, val
	}
	// the cell map (§2.3)
	typ := if is_error {
		'error'
	} else if val.is_null() {
		'empty'
	} else {
		xlsx_type_atom(val)
	}
	mut mask := 0
	mut vals := []cx.Node{cap: 5}
	vals << val
	vals << ctx.atoms[typ] or { cx.mk_null() }
	if has_f {
		mask |= 1
		vals << cx.mk_string(formula)
	}
	if xf.has_fmt {
		mask |= 2
		vals << xf.fmt_node
	}
	if xf.has_style {
		mask |= 4
		vals << xf.style
	}
	return col, cx.mk_shaped_map(ctx.cell_shape(mask), vals)
}

// xlsx_read_sheet reads one worksheet part in one pass: the column widths,
// the cells row by row, the merged ranges; rows come back rectangular (§2.1).
@[direct_array_access]
fn xlsx_read_sheet(xml []u8, mut ctx XlsxReadCtx) !XlsxSheetOut {
	mut out := XlsxSheetOut{}
	mut sc := XmlScanner{
		buf: xml
	}
	mut rows := [][]cx.Node{}
	mut max_col := 0
	mut last_row := 0 // the last row with a cell (§2.1: rows run to it)
	mut width_hint := 0
	mut in_data := false
	mut in_row := false
	mut row_no := 0
	mut cur := []cx.Node{}
	mut col := 0
	mut bufs := XlsxCellBufs{}
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if in_data {
					if sc.is('c') {
						if !in_row {
							return xlsx_malformed('a cell outside a row')
						}
						ccol, node := ctx.read_cell(mut sc, t, row_no, col, mut bufs)!
						col = ccol
						if col > max_col {
							max_col = col
						}
						if row_no > last_row {
							last_row = row_no
						}
						xlsx_place(mut cur, col, node)
					} else if sc.is('row') {
						r := sc.attr_int('r') or { row_no + 1 }
						if r < 1 || r > xlsx_max_rows {
							return xlsx_malformed('a row number out of range')
						}
						row_no = r
						col = 0
						cur = []cx.Node{cap: if max_col > width_hint { max_col } else { width_hint }}
						if t == .empty {
							xlsx_put_row(mut rows, row_no, cur)
						} else {
							in_row = true
						}
					} else if t == .start && !sc.skip_element() {
						return xlsx_malformed('the sheet data is not well-formed XML')
					}
				} else if sc.is('sheetData') {
					in_data = t == .start
				} else if sc.is('col') {
					if w := sc.attr_str('width') {
						mn := sc.attr_int('min') or { 0 }
						mx := sc.attr_int('max') or { mn }
						wf := xlsx_parse_f64(w) or {
							return xlsx_malformed('a column width "${w}" is not a number')
						}
						out.columns << xlsx_map(['min', 'max', 'width'], [cx.mk_int(mn),
							cx.mk_int(mx), cx.mk_float(wf)])
					}
				} else if sc.is('mergeCell') {
					ref := sc.attr_str('ref') or { '' }
					if !xlsx_range_ok(ref) {
						return xlsx_malformed('a merged range "${ref}" does not parse')
					}
					out.merged << cx.mk_string(ref)
				} else if sc.is('dimension') {
					if dc := xlsx_dimension_cols(sc) {
						width_hint = dc
					}
				} else if sc.is('sheetPr') || sc.is('sheetViews') || sc.is('extLst')
					|| sc.is('conditionalFormatting') || sc.is('dataValidations')
					|| sc.is('headerFooter') {
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('the sheet is not well-formed XML')
					}
				}
			}
			.end {
				if in_data {
					if sc.is('row') {
						xlsx_put_row(mut rows, row_no, cur)
						in_row = false
					} else if sc.is('sheetData') {
						in_data = false
					}
				}
			}
			.text {}
			.eof {
				break
			}
			else {
				return xlsx_malformed('the sheet is not well-formed XML')
			}
		}
	}
	if in_data {
		return xlsx_malformed('the sheet data is not closed')
	}
	// rectangular rows (§2.1): row 1 to the last row with a cell, every row
	// padded to the last used column
	if rows.len > last_row {
		rows.trim(last_row)
	}
	out.rows = []cx.Node{cap: rows.len}
	for mut r in rows {
		for r.len < max_col {
			r << cx.mk_null()
		}
		out.rows << xlsx_arr(r)
	}
	return out
}

// xlsx_dimension_cols reads the `dimension` element the scanner is on: the
// last column of its range (`A1:E9`, or one cell); none when it states none.
fn xlsx_dimension_cols(sc &XmlScanner) ?int {
	sp := sc.attr('ref')?
	colon := xml_find(sc.buf, `:`, sp.s, sp.e)
	from := if colon >= 0 { colon + 1 } else { sp.s }
	dc, _ := xlsx_ref(sc.buf, from, sp.e)?
	return dc
}

// xlsx_put_row sets row `r` (1-based): rows absent before it are empty (nulls
// once padded); a row number seen again merges its cells over the earlier.
fn xlsx_put_row(mut rows [][]cx.Node, r int, cells []cx.Node) {
	if r > rows.len {
		for rows.len < r - 1 {
			rows << []cx.Node{}
		}
		rows << cells
		return
	}
	mut prev := rows[r - 1]
	for i, c in cells {
		if !c.is_null() {
			xlsx_place(mut prev, i + 1, c)
		}
	}
	rows[r - 1] = prev
}

// xlsx_header_key — a :records header cell's key (§2.6): text verbatim, a
// null cell its column letter, any other value its rendered image.
fn xlsx_header_key(n cx.Node, col int) string {
	if n.is_null() {
		return xlsx_col_letters(col)
	}
	if n.is_scalar_node() {
		return match n.scalar_kind() {
			.int_type { n.int_value().str() }
			.float_type { xlsx_float_text(n.float_value()) }
			.bool_type { if n.bool_value() { 'true' } else { 'false' } }
			else { n.string_value() }
		}
	}
	return xlsx_col_letters(col)
}

// xlsx_records turns a sheet's rows into §2.6 records: one shared map shape
// keyed by the header row (plain maps when the header repeats a key).
fn xlsx_records(rows []cx.Node) []cx.Node {
	if rows.len == 0 {
		return []
	}
	head := rows[0].element().items
	mut names := []string{cap: head.len}
	for i, h in head {
		names << xlsx_header_key(h, i + 1)
	}
	shape := cx.mk_map_shape_strings(names) or { unsafe { nil } }
	mut out := []cx.Node{cap: rows.len - 1}
	for ri in 1 .. rows.len {
		items := rows[ri].element().items
		out << if isnil(shape) { xlsx_map(names, items) } else { cx.mk_shaped_map(shape, items) }
	}
	return out
}

// ── the workbook map ──────────────────────────────────────────────────

fn xlsx_parse_package(pkg XlsxPackage, o XlsxOpts) !cx.Node {
	wb_part := pkg.workbook_part()!
	book := xlsx_read_workbook(pkg.read(wb_part)!)!
	picked := xlsx_pick_sheets(o, book.sheet_names())!
	parts := xlsx_book_parts(pkg, wb_part)!
	mut rel_target := map[string]string{}
	for rel in parts.rels {
		rel_target[rel.id] = rel.target
	}
	sst := if parts.sst != '' {
		xlsx_read_shared_strings(pkg.read(parts.sst)!)!
	} else {
		[]cx.Node{}
	}
	xfs := if parts.styles != '' {
		xlsx_read_styles(pkg.read(parts.styles)!)!
	} else {
		[]XlsxXf{}
	}
	mut ctx := xlsx_new_ctx(sst, xfs, book.date1904, o.shape)
	mut sheet_nodes := []cx.Node{cap: picked.len}
	// every sheet inflates into this one buffer, of the largest picked sheet's
	// size; xlsx_read_sheet keeps no view of its bytes (each node holds a
	// copy), so it is freed with the last
	mut largest := i64(0)
	for i in picked {
		if part := rel_target[book.sheets[i].rid] {
			if usz := pkg.size(part) {
				if usz > largest {
					largest = usz
				}
			}
		}
	}
	mut xml_buf := []u8{}
	defer {
		unsafe { xml_buf.free() }
	}
	for i in picked {
		ref := book.sheets[i]
		part := rel_target[ref.rid] or {
			return xlsx_malformed('sheet "${ref.name}": the workbook names a relationship "${ref.rid}" the package lacks')
		}
		if !pkg.has(part) {
			return xlsx_malformed('sheet "${ref.name}": the package lacks its part "${part}"')
		}
		xml := pkg.read_into(part, mut xml_buf, largest)!
		sh := xlsx_read_sheet(xml, mut ctx) or {
			msg := err.msg()
			return error(msg.replace_once('E_XLSX_MALFORMED: ', 'E_XLSX_MALFORMED: sheet "${ref.name}": '))
		}
		sheet_nodes << xlsx_sheet_node(ref.name, sh.rows, sh.columns, sh.merged, o.shape)
	}
	mut names := []cx.Node{cap: book.names.len}
	for dn in book.names {
		mut keys := ['name', 'refers-to']
		mut vals := [cx.mk_string(dn.name), cx.mk_string(dn.text)]
		if dn.local >= 0 && dn.local < book.sheets.len {
			keys << 'sheet'
			vals << cx.mk_string(book.sheets[dn.local].name)
		}
		names << xlsx_map(keys, vals)
	}
	return xlsx_book_node(sheet_nodes, names, book.date1904)
}

// xlsx_sheet_node — one sheet of the workbook map (§2.1), its rows in the
// shape asked (§2.6: :records keyed by the first row).
fn xlsx_sheet_node(name string, rows []cx.Node, columns []cx.Node, merged []cx.Node, shape int) cx.Node {
	shaped := if shape == xlsx_shape_records { xlsx_records(rows) } else { rows }
	return xlsx_map(['name', 'rows', 'columns', 'merged'], [
		cx.mk_string(name),
		xlsx_seq(shaped),
		xlsx_seq(columns),
		xlsx_seq(merged),
	])
}

// xlsx_book_node — the workbook map (§2.1) of its sheet maps.
fn xlsx_book_node(sheets []cx.Node, names []cx.Node, epoch1904 bool) cx.Node {
	return xlsx_map(['sheets', 'defined-names', 'date-system'], [
		xlsx_seq(sheets),
		xlsx_seq(names),
		xlsx_atom(if epoch1904 { 'epoch-1904' } else { 'epoch-1900' }),
	])
}

// xlsx_sheet_index resolves a sheet selector over the workbook's sheet names
// (§3.1, §3.3): a 1-based position (an int) or a name (a string); answers the
// 0-based index, or CXER7502 when no sheet answers to it.
fn xlsx_sheet_index(sel cx.Node, names []string) !int {
	if sel.scalar_kind() == .int_type {
		pos := sel.int_value()
		if pos < 1 || pos > names.len {
			return error('${xlsx_err_sheet_not_found}|E_XLSX_SHEET_NOT_FOUND: no sheet at position ${pos} (the workbook has ${names.len})')
		}
		return int(pos - 1)
	}
	name := sel.string_value()
	i := names.index(name)
	if i < 0 {
		return error('${xlsx_err_sheet_not_found}|E_XLSX_SHEET_NOT_FOUND: no sheet named "${name}"')
	}
	return i
}

// xlsx_pick_sheets answers the sheets parse-with-opts reads (§3.1): those
// `sheets` names, in the order asked, else every sheet in workbook order.
fn xlsx_pick_sheets(o XlsxOpts, names []string) ![]int {
	if !o.has_sheets {
		return []int{len: names.len, init: index}
	}
	mut picked := []int{cap: o.sheets.len}
	for it in o.sheets {
		picked << xlsx_sheet_index(it, names)!
	}
	return picked
}

// XlsxBookParts — the workbook part's relationships, and the shared-strings
// part and the stylesheet part they locate ('' when the package lacks one).
struct XlsxBookParts {
	rels   []XlsxRel
	sst    string
	styles string
}

// xlsx_book_parts reads the workbook part's relationships for parse and for
// the streaming read: the shared strings and the stylesheet by relationship
// type (the last of a type), falling back to their usual names.
fn xlsx_book_parts(pkg XlsxPackage, wb_part string) !XlsxBookParts {
	rels := pkg.rels(wb_part)!
	mut sst := ''
	mut styles := ''
	for rel in rels {
		if rel.typ.ends_with('/sharedStrings') {
			sst = rel.target
		} else if rel.typ.ends_with('/styles') {
			styles = rel.target
		}
	}
	if sst == '' && pkg.has('xl/sharedStrings.xml') {
		sst = 'xl/sharedStrings.xml'
	}
	if styles == '' && pkg.has('xl/styles.xml') {
		styles = 'xl/styles.xml'
	}
	return XlsxBookParts{
		rels:   rels
		sst:    if sst != '' && pkg.has(sst) { sst } else { '' }
		styles: if styles != '' && pkg.has(styles) { styles } else { '' }
	}
}

// ── ods table names (sheet-names over an ods, §3.1) ──────────────────

fn xlsx_ods_table_names(pkg XlsxPackage) ![]string {
	xml := pkg.read('content.xml')!
	mut sc := XmlScanner{
		buf: xml
	}
	mut names := []string{}
	for {
		t := sc.next()
		match t {
			.eof {
				break
			}
			.start, .empty {
				if sc.is('table') {
					names << sc.attr_str('name') or { '' }
				}
			}
			.end, .text {}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
	return names
}
