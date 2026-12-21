module code

import cx
import math
import strings

// stdlib_xlsx_write.v — xlsx-emit (xlsx.md §3.2): a workbook map (§2) to the bytes
// of a complete .xlsx. Every part is built in one strings.Builder and packed in
// zip_pack's layout (stdlib_zip.v) with the DOS-epoch mtime, each part one
// deterministic deflate stream, so equal input is byte-identical output (§5).
// Each part's XML is handed to its deflater every 64 KB, so no part is ever
// held whole.
//
// The workbook is validated before any part is packed: the workbook, sheet,
// column, defined-name, row, cell-map and style shapes are closed (§2.1, §2.3,
// §2.5), and anything outside them refuses CXER7503 naming what is wrong.
//
// The pieces the streaming writer shares (stdlib_xlsx_rows_*.v, §3.4) are kept
// free of emit's whole-workbook state: XlsxWCtx writes one row of cells into a
// worksheet builder (shared strings, or inline text when `inline_str`), interns
// the styles it meets in XlsxWStyles, a worksheet's head and tail around its
// rows are xlsx_w_sheet_head and xlsx_w_sheet_tail, and the static parts
// (content types, the relationships, the properties, the workbook part, the
// stylesheet) are plain functions of what the writer saw.

const xlsx_w_max_rows = 1048576
const xlsx_w_max_cols = 16384
const xlsx_w_ns_main = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main'
const xlsx_w_ns_rel = 'http://schemas.openxmlformats.org/officeDocument/2006/relationships'
const xlsx_w_decl = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>\n'
const xlsx_w_default_font = '<font><sz val="11"/><name val="Calibri"/><family val="2"/></font>'
const xlsx_w_default_border = '<border><left/><right/><top/><bottom/><diagonal/></border>'
const xlsx_w_default_xf = '<xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/>'
// the built-in number-format ids a code is recognized by (§2.4): the locale's
// date ids 27–36 and 50–58 are left out, so `yyyy-mm-dd` stays a custom code
const xlsx_w_builtin_ids = [1, 2, 3, 4, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, 21, 22,
	37, 38, 39, 40, 45, 46, 47, 48, 49]

// ── emit ──────────────────────────────────────────────────────────────

fn xlsx_emit(workbook cx.Node) cx.Node {
	out := xlsx_w_emit(workbook) or {
		msg := err.msg()
		err_code := if msg.starts_with('E_XLSX_UNSUPPORTED') {
			xlsx_err_unsupported
		} else {
			xlsx_err_invalid
		}
		return mk_err(err_code, msg)
	}
	return bytes_node(out)
}

// XlsxWSheetIn — one validated sheet of the workbook map.
struct XlsxWSheetIn {
	name    string
	rows    []cx.Node
	columns []cx.Node
	merged  []cx.Node
	protect bool
}

// xlsx_w_book_sheets checks a workbook map's frame (§2.1), as emit and emit-ods
// read it: a map of the workbook keys, its date system, and a non-empty
// sequence of sheets; answers the map, whether it is 1904-based and the sheets.
fn xlsx_w_book_sheets(workbook cx.Node) !(cx.Node, bool, []cx.Node) {
	wb := meta_unwrap(workbook)
	if !wb.is_map_node() {
		return xlsx_w_fail('the workbook is a map, got ${xlsx_w_desc(wb)}')
	}
	xlsx_w_closed_keys(wb, ['sheets', 'defined-names', 'date-system'], 'the workbook')!
	epoch1904 := xlsx_w_date_system(wb)!
	sheets_node := wb.map_get('sheets') or { return xlsx_w_fail('the workbook has no sheets') }
	sheet_items := xlsx_w_seq(sheets_node) or {
		return xlsx_w_fail('sheets is a sequence of sheet maps, got ${xlsx_w_desc(sheets_node)}')
	}
	if sheet_items.len == 0 {
		return xlsx_w_fail('sheets is empty: a workbook carries at least one sheet')
	}
	return wb, epoch1904, sheet_items
}

// xlsx_w_sheet_in checks the i-th (0-based) sheet's map and name (§2.1: the
// sheet keys, a name unique in `seen`); answers the map and the name.
fn xlsx_w_sheet_in(s_in cx.Node, i int, mut seen map[string]bool) !(cx.Node, string) {
	s := meta_unwrap(s_in)
	if !s.is_map_node() {
		return xlsx_w_fail('sheet ${i + 1} is a map, got ${xlsx_w_desc(s)}')
	}
	xlsx_w_closed_keys(s, ['name', 'rows', 'columns', 'merged', 'protect'], 'sheet ${i + 1}')!
	name_node := s.map_get('name') or { return xlsx_w_fail('sheet ${i + 1} has no name') }
	name := xlsx_w_str(name_node) or {
		return xlsx_w_fail('sheet ${i + 1}: name is a string, got ${xlsx_w_desc(name_node)}')
	}
	xlsx_w_sheet_name_ok(name, mut seen)!
	return s, name
}

// xlsx_w_protect reads a sheet's (or a streamed sheet's opts') `protect`
// (§2.1): a bool, false when absent. It is a guard against accidental edits,
// never security: no password is written (§2.1, cx-core-code#175).
fn xlsx_w_protect(m cx.Node, what string) !bool {
	pn := m.map_get('protect') or { return false }
	return xlsx_w_bool(pn) or {
		return xlsx_w_fail('${what}: protect is a bool, got ${xlsx_w_desc(meta_unwrap(pn))}')
	}
}

fn xlsx_w_emit(workbook cx.Node) ![]u8 {
	wb, epoch1904, sheet_items := xlsx_w_book_sheets(workbook)!
	mut sheets := []XlsxWSheetIn{cap: sheet_items.len}
	mut names := []string{cap: sheet_items.len}
	mut seen := map[string]bool{}
	for i, s_in in sheet_items {
		s, name := xlsx_w_sheet_in(s_in, i, mut seen)!
		names << name
		rows := xlsx_w_opt_seq(s, 'rows', 'sheet "${name}"')!
		if rows.len > xlsx_w_max_rows {
			// trailing empty rows write nothing; the limit is on the last row written
			mut last := rows.len
			for last > xlsx_w_max_rows && xlsx_w_row_blank(rows[last - 1]) {
				last--
			}
			if last > xlsx_w_max_rows {
				return xlsx_w_fail('sheet "${name}": row ${last} is above the ${xlsx_w_max_rows}-row limit')
			}
		}
		sheets << XlsxWSheetIn{
			name:    name
			rows:    rows
			columns: xlsx_w_opt_seq(s, 'columns', 'sheet "${name}"')!
			merged:  xlsx_w_opt_seq(s, 'merged', 'sheet "${name}"')!
			protect: xlsx_w_protect(s, 'sheet "${name}"')!
		}
	}
	defined := xlsx_w_defined_names(wb, names)!

	mut ctx := XlsxWCtx{
		epoch1904: epoch1904
	}
	ctx.styles.init()
	// each worksheet is deflated as its rows are written; the parts the sheets
	// feed (styles, shared strings) follow
	mut sheet_parts := []XlsxWPart{cap: sheets.len}
	for si, sh in sheets {
		sheet_parts << ctx.sheet_part('xl/worksheets/sheet${si + 1}.xml', sh, si == 0)!
	}
	mut parts := []XlsxWPart{cap: 8 + sheets.len}
	parts << xlsx_w_pack_part('[Content_Types].xml', xlsx_w_content_types(sheets.len, true))!
	parts << xlsx_w_pack_part('_rels/.rels', xlsx_w_root_rels())!
	parts << xlsx_w_pack_part('docProps/app.xml', xlsx_w_app())!
	parts << xlsx_w_pack_part('docProps/core.xml', xlsx_w_core())!
	parts << xlsx_w_pack_part('xl/workbook.xml', xlsx_w_workbook(names, defined, epoch1904))!
	parts << xlsx_w_pack_part('xl/_rels/workbook.xml.rels', xlsx_w_workbook_rels(sheets.len, true))!
	parts << xlsx_w_pack_part('xl/styles.xml', ctx.styles.xml())!
	parts << ctx.sst_part('xl/sharedStrings.xml')!
	parts << sheet_parts
	return xlsx_w_zip(parts)
}

// ── the package ───────────────────────────────────────────────────────

// XlsxWPart — one part packed for the zip container: its CRC and size, and its
// payload, one raw-deflate stream.
struct XlsxWPart {
	name    string
	method  u32
	crc     u32
	usz     i64
	payload []u8
}

// the builder size at which a part's XML is handed to its deflater
const xlsx_w_flush_at = 65536

// XlsxWPartOut deflates a part as it is written into one complete raw-deflate
// stream with the module's block deflater (stdlib_xlsx_stream.v): fixed-Huffman
// LZ77 blocks of 64 KB, each stored instead when that is smaller —
// deterministic. The XML reaches it a builder-full at a time, so a part's
// transient is one block, never the whole part; the CRC-32 and the size run
// alongside.
struct XlsxWPartOut {
	name string
mut:
	sink &XlsxBufferSink
	d    &XlsxDeflater
	crc  u32
	usz  i64
}

fn xlsx_w_part_out(name string) &XlsxWPartOut {
	mut sink := &XlsxBufferSink{}
	return &XlsxWPartOut{
		name: name
		sink: sink
		d:    xlsx_deflater_new(sink)
	}
}

// put hands the builder's bytes to the stream and empties the builder.
fn (mut o XlsxWPartOut) put(mut sb strings.Builder) ! {
	if sb.len == 0 {
		return
	}
	data := unsafe { (&u8(sb.data)).vbytes(sb.len) }
	o.crc = xlsx_crc_update(o.crc, data)
	o.usz += sb.len
	if o.usz > zip_u32_ceiling {
		return error('E_XLSX_UNSUPPORTED: part ${o.name} exceeds the 4 GiB zip32 size ceiling')
	}
	o.d.write(data) or { return error('E_XLSX_UNSUPPORTED: part ${o.name} could not be deflated') }
	sb.go_back_to(0)
}

// put_if_full hands the builder over once it holds a block's worth.
@[inline]
fn (mut o XlsxWPartOut) put_if_full(mut sb strings.Builder) ! {
	if sb.len >= xlsx_w_flush_at {
		o.put(mut sb)!
	}
}

fn (mut o XlsxWPartOut) finish(mut sb strings.Builder) !XlsxWPart {
	o.put(mut sb)!
	o.d.finish() or { return error('E_XLSX_UNSUPPORTED: part ${o.name} could not be deflated') }
	return XlsxWPart{
		name:    o.name
		method:  8
		crc:     o.crc
		usz:     o.usz
		payload: o.sink.data
	}
}

// xlsx_w_pack_part packs a part built whole (the small fixed parts).
fn xlsx_w_pack_part(name string, xml string) !XlsxWPart {
	mut o := xlsx_w_part_out(name)
	mut sb := strings.new_builder(xml.len + 1)
	sb.write_string(xml)
	return o.finish(mut sb)
}

// xlsx_w_zip writes the container exactly as zip_pack lays it out (stdlib_zip.v,
// zip.md §4): local headers (the zip writer's, stdlib_xlsx_stream.v) and
// payloads in part order, the central directory, the end record; version 20,
// the UTF-8 flag, the DOS-epoch timestamp, no extra fields, no comments. The
// parts' octets go straight in, never through a bytes value's hex image. The
// directory stays zip32 to the last byte (a size of 2^32-1 is written as it
// is), so its records are not the zip writer's, which turn zip64 there.
fn xlsx_w_zip(parts []XlsxWPart) ![]u8 {
	dos_time, dos_date := zip_unix_to_dos(zip_dos_epoch_unix)
	mut total := i64(22)
	for p in parts {
		total += i64(76 + 2 * p.name.len + p.payload.len)
	}
	if total > zip_u32_ceiling {
		return error('E_XLSX_UNSUPPORTED: the package would exceed the 4 GiB zip32 ceiling')
	}
	mut out := []u8{cap: int(total)}
	mut offsets := []u32{cap: parts.len}
	for p in parts {
		offsets << u32(out.len)
		out << xlsx_zip_local_header(p.name, p.method, 0x0800, p.crc, u32(p.payload.len),
			u32(p.usz))
		out << p.payload
	}
	cd_offset := out.len
	for i, p in parts {
		zip_put_u32(mut out, zip_sig_cdh)
		zip_put_u16(mut out, 20)
		zip_put_u16(mut out, 20)
		zip_put_u16(mut out, 0x0800)
		zip_put_u16(mut out, p.method)
		zip_put_u16(mut out, dos_time)
		zip_put_u16(mut out, dos_date)
		zip_put_u32(mut out, p.crc)
		zip_put_u32(mut out, u32(p.payload.len))
		zip_put_u32(mut out, u32(p.usz))
		zip_put_u16(mut out, u32(p.name.len))
		zip_put_u16(mut out, 0)
		zip_put_u16(mut out, 0)
		zip_put_u16(mut out, 0)
		zip_put_u16(mut out, 0)
		zip_put_u32(mut out, 0)
		zip_put_u32(mut out, offsets[i])
		out << p.name.bytes()
	}
	cd_size := out.len - cd_offset
	zip_put_u32(mut out, zip_sig_eocd)
	zip_put_u16(mut out, 0)
	zip_put_u16(mut out, 0)
	zip_put_u16(mut out, u32(parts.len))
	zip_put_u16(mut out, u32(parts.len))
	zip_put_u32(mut out, u32(cd_size))
	zip_put_u32(mut out, u32(cd_offset))
	zip_put_u16(mut out, 0)
	return out
}

// ── shape checks ──────────────────────────────────────────────────────

fn xlsx_w_fail(msg string) IError {
	return error('E_XLSX_INVALID: ${msg}')
}

// xlsx_w_closed_keys refuses a key outside `allowed` (README §4.1).
fn xlsx_w_closed_keys(m cx.Node, allowed []string, what string) ! {
	for e in m.map_entries() {
		k := e.key_str()
		if e.is_compound() || k !in allowed {
			return xlsx_w_fail('${what}: unknown key "${k}" (the keys are ${allowed.join(', ')})')
		}
	}
}

// xlsx_w_seq — the items of a sequence (a `(…)` literal, a comprehension's
// sequence, a parsed sequence); none for anything else.
fn xlsx_w_seq(n_in cx.Node) ?[]cx.Node {
	n := meta_unwrap(n_in)
	match n.kind() {
		.sequence_node {
			return n.sequence_node().items
		}
		.iterator_node {
			return iterate(n)
		}
		.element {
			name := n.element_head().name
			if name == '__cx_seq__' || name == '' || name == 'sequence' {
				return n.element().items
			}
			return none
		}
		else {
			return none
		}
	}
}

// xlsx_w_arr — the items of an array; none for anything else.
fn xlsx_w_arr(n_in cx.Node) ?[]cx.Node {
	n := meta_unwrap(n_in)
	match n.kind() {
		.array_node {
			return n.array_items()
		}
		.element {
			name := n.element_head().name
			if name == '__cx_arr__' || name == 'array' {
				return n.element().items
			}
			return none
		}
		else {
			return none
		}
	}
}

// xlsx_w_opt_seq — a map's optional sequence-valued key; () when absent.
fn xlsx_w_opt_seq(m cx.Node, key string, what string) ![]cx.Node {
	v := m.map_get(key) or { return []cx.Node{} }
	return xlsx_w_seq(v) or {
		return xlsx_w_fail('${what}: ${key} is a sequence, got ${xlsx_w_desc(v)}')
	}
}

fn xlsx_w_str(n_in cx.Node) ?string {
	n := meta_unwrap(n_in)
	if n.is_scalar_node() && n.scalar_kind() == .string_type {
		return n.scalar_value().string_value()
	}
	return none
}

// xlsx_w_number reads an int, float or decimal as its value and its cell text:
// an int's digits, any other as a double's text (§2.2).
fn xlsx_w_number(n_in cx.Node) ?(f64, string) {
	n := meta_unwrap(n_in)
	if !n.is_scalar_node() {
		return none
	}
	match n.scalar_kind() {
		.int_type {
			i := n.scalar_value().int_value()
			return f64(i), i.str()
		}
		.float_type {
			f := n.scalar_value().float_value()
			if math.is_nan(f) || math.is_inf(f, 0) {
				return none
			}
			return f, xlsx_float_text(f)
		}
		.decimal_type {
			f := n.scalar_value().string_value().f64()
			if math.is_nan(f) || math.is_inf(f, 0) {
				return none
			}
			return f, xlsx_float_text(f)
		}
		else {
			return none
		}
	}
}

fn xlsx_w_atom(n_in cx.Node) ?string {
	n := meta_unwrap(n_in)
	if n.is_scalar_node() && n.scalar_kind() == .atom_type {
		return n.scalar_value().string_value()
	}
	return none
}

fn xlsx_w_bool(n_in cx.Node) ?bool {
	n := meta_unwrap(n_in)
	if n.is_scalar_node() && n.scalar_kind() == .bool_type {
		return n.scalar_value().bool_value()
	}
	return none
}

fn xlsx_w_int_of(n_in cx.Node) ?i64 {
	n := meta_unwrap(n_in)
	if n.is_scalar_node() && n.scalar_kind() == .int_type {
		return n.scalar_value().int_value()
	}
	return none
}

// xlsx_w_desc names a node's kind for a refusal message.
fn xlsx_w_desc(n cx.Node) string {
	if n.is_scalar_node() {
		k := match n.scalar_kind() {
			.int_type { 'int' }
			.float_type { 'float' }
			.bool_type { 'bool' }
			.null_type { 'null' }
			.string_type { 'string' }
			.date_type { 'date' }
			.datetime_type { 'datetime' }
			.bytes_type { 'bytes' }
			.decimal_type { 'decimal' }
			.bigint_type { 'bigint' }
			.duration_type { 'duration' }
			.period_type { 'period' }
			.atom_type { 'atom' }
			.time_type { 'time' }
			else { 'scalar' }
		}

		return 'a ${k}'
	}
	if n.is_map_node() {
		return 'a map'
	}
	match n.kind() {
		.sequence_node, .iterator_node {
			return 'a sequence'
		}
		.array_node {
			return 'an array'
		}
		.element {
			name := n.element_head().name
			return match name {
				'__cx_arr__', 'array' { 'an array' }
				'__cx_seq__', '', 'sequence' { 'a sequence' }
				else { 'an element [${name}]' }
			}
		}
		else {
			return 'a ${n.kind()}'
		}
	}
}

fn xlsx_w_date_system(wb cx.Node) !bool {
	ds := wb.map_get('date-system') or { return false }
	a := xlsx_w_atom(ds) or {
		return xlsx_w_fail('date-system is :epoch-1900 or :epoch-1904, got ${xlsx_w_desc(ds)}')
	}
	return match a {
		'epoch-1900' { false }
		'epoch-1904' { true }
		else { xlsx_w_fail('date-system is :epoch-1900 or :epoch-1904, got :${a}') }
	}
}

// xlsx_w_sheet_name_ok — §2.1: 1–31 characters, none of \ / ? * [ ] :, unique in
// the workbook (as Excel compares names: case-insensitively).
fn xlsx_w_sheet_name_ok(name string, mut seen map[string]bool) ! {
	n := name.runes().len
	if n == 0 {
		return xlsx_w_fail('a sheet name is empty')
	}
	if n > 31 {
		return xlsx_w_fail('sheet name "${name}" is ${n} characters, over the 31-character limit')
	}
	for c in name {
		if c in [`\\`, `/`, `?`, `*`, `[`, `]`, `:`] {
			return xlsx_w_fail('sheet name "${name}" carries the reserved character "${c.ascii_str()}" (none of \\ / ? * [ ] : may appear)')
		}
	}
	key := name.to_lower()
	if key in seen {
		return xlsx_w_fail('sheet name "${name}" repeats in the workbook')
	}
	seen[key] = true
}

fn xlsx_w_row_blank(row cx.Node) bool {
	items := xlsx_w_arr(row) or { return false }
	for it in items {
		if !xlsx_w_is_null(it) {
			return false
		}
	}
	return true
}

@[inline]
fn xlsx_w_is_null(n cx.Node) bool {
	return n.is_scalar_node() && n.scalar_kind() == .null_type
}

// ── defined names (§2.1) ──────────────────────────────────────────────

struct XlsxWDefinedName {
	name      string
	refers_to string
	local     int = -1 // the 0-based sheet position of a sheet-local name
}

fn xlsx_w_defined_names(wb cx.Node, sheet_names []string) ![]XlsxWDefinedName {
	items := xlsx_w_opt_seq(wb, 'defined-names', 'the workbook')!
	mut out := []XlsxWDefinedName{cap: items.len}
	mut seen := map[string]bool{}
	for i, d_in in items {
		d := meta_unwrap(d_in)
		what := 'defined name ${i + 1}'
		if !d.is_map_node() {
			return xlsx_w_fail('${what} is a map, got ${xlsx_w_desc(d)}')
		}
		xlsx_w_closed_keys(d, ['name', 'refers-to', 'sheet'], what)!
		name_node := d.map_get('name') or { return xlsx_w_fail('${what} has no name') }
		name := xlsx_w_str(name_node) or {
			return xlsx_w_fail('${what}: name is a string, got ${xlsx_w_desc(name_node)}')
		}
		xlsx_w_defined_name_ok(name)!
		ref_node := d.map_get('refers-to') or {
			return xlsx_w_fail('defined name "${name}" has no refers-to')
		}
		refers := xlsx_w_str(ref_node) or {
			return xlsx_w_fail('defined name "${name}": refers-to is a string, got ${xlsx_w_desc(ref_node)}')
		}
		if refers.len == 0 {
			return xlsx_w_fail('defined name "${name}": refers-to is empty')
		}
		mut local := -1
		if sn := d.map_get('sheet') {
			sheet := xlsx_w_str(sn) or {
				return xlsx_w_fail('defined name "${name}": sheet is a string, got ${xlsx_w_desc(sn)}')
			}
			local = sheet_names.index(sheet)
			if local < 0 {
				return xlsx_w_fail('defined name "${name}": sheet "${sheet}" is not a sheet of the workbook')
			}
		}
		key := '${local}\x00${name.to_lower()}'
		if key in seen {
			return xlsx_w_fail('defined name "${name}" repeats in its scope')
		}
		seen[key] = true
		out << XlsxWDefinedName{
			name:      name
			refers_to: refers
			local:     local
		}
	}
	return out
}

// xlsx_w_defined_name_ok — a name Excel accepts: 1–255 characters, a letter,
// `_` or `\` first, then letters, digits, `_`, `.`, `\` or `?`; never a cell
// reference (A1 or R1C1) nor `R` / `C` alone.
fn xlsx_w_defined_name_ok(name string) ! {
	bad :=
		xlsx_w_fail('defined name "${name}" is not a valid name (a letter, _ or \\ first, then letters, digits, _ . \\ ?; not a cell reference)')
	if name == '' || name.runes().len > 255 {
		return bad
	}
	for i, c in name {
		letter := (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) || c >= 0x80
			|| c == `_` || c == `\\`
		if i == 0 {
			if !letter {
				return bad
			}
		} else if !letter && !(c >= `0` && c <= `9`) && c != `.` && c != `?` {
			return bad
		}
	}
	up := name.to_upper()
	if up == 'R' || up == 'C' {
		return bad
	}
	if xlsx_w_is_ref(up) {
		return bad
	}
	// R1C1 forms: R<n>C<n>, R<n>, C<n>, RC
	if up[0] == `R` || up[0] == `C` {
		mut i := 1
		for i < up.len && up[i] >= `0` && up[i] <= `9` {
			i++
		}
		if i == up.len {
			return bad
		}
		if up[0] == `R` && up[i] == `C` {
			mut j := i + 1
			for j < up.len && up[j] >= `0` && up[j] <= `9` {
				j++
			}
			if j == up.len {
				return bad
			}
		}
	}
}

// ── cell references ───────────────────────────────────────────────────

fn xlsx_w_is_ref(s string) bool {
	xlsx_w_parse_ref(s) or { return false }
	return true
}

// xlsx_w_parse_ref reads `A1`-style (column letters upper-case, a row with no
// leading zero) within the sheet limits: the 1-based column and row.
fn xlsx_w_parse_ref(s string) ?(int, int) {
	mut i := 0
	mut col := 0
	for i < s.len && s[i] >= `A` && s[i] <= `Z` {
		col = col * 26 + int(s[i] - `A`) + 1
		i++
		if i > 3 {
			return none
		}
	}
	if i == 0 || i == s.len || s[i] == `0` {
		return none
	}
	mut row := 0
	for j in i .. s.len {
		c := s[j]
		if c < `0` || c > `9` {
			return none
		}
		row = row * 10 + int(c - `0`)
		if row > xlsx_w_max_rows {
			return none
		}
	}
	if col > xlsx_w_max_cols {
		return none
	}
	return col, row
}

// ── XML text ──────────────────────────────────────────────────────────

// xlsx_w_esc appends `s` as XML text (an attribute value when `attr`): the
// markup characters as entities, a CR (and in an attribute a tab or LF) as a
// character reference so it survives normalization, and every other control
// character — which XML 1.0 cannot carry — as OOXML's `_xHHHH_` escape; a
// literal `_xHHHH_` in the text has its underscore escaped (`_x005F_`) so it
// reads back as itself.
fn xlsx_w_esc(mut sb strings.Builder, s string, attr bool) {
	mut clean := true
	for c in s {
		if c < 0x20 || c == `&` || c == `<` || c == `>` || c == `"` || c == `_` {
			clean = false
			break
		}
	}
	if clean {
		sb.write_string(s)
		return
	}
	for i := 0; i < s.len; i++ {
		c := s[i]
		match c {
			`&` {
				sb.write_string('&amp;')
			}
			`<` {
				sb.write_string('&lt;')
			}
			`>` {
				sb.write_string('&gt;')
			}
			`"` {
				if attr {
					sb.write_string('&quot;')
				} else {
					sb.write_u8(c)
				}
			}
			`_` {
				if xlsx_is_escape(unsafe { s.str.vbytes(s.len) }, i) {
					sb.write_string('_x005F_')
				} else {
					sb.write_u8(c)
				}
			}
			`\r` {
				sb.write_string('&#13;')
			}
			`\t`, `\n` {
				if attr {
					sb.write_string(if c == `\t` { '&#9;' } else { '&#10;' })
				} else {
					sb.write_u8(c)
				}
			}
			else {
				if c < 0x20 {
					sb.write_string('_x00')
					sb.write_u8(xlsx_w_hex_digit(c >> 4))
					sb.write_u8(xlsx_w_hex_digit(c & 0xf))
					sb.write_u8(`_`)
				} else {
					sb.write_u8(c)
				}
			}
		}
	}
}

@[inline]
fn xlsx_w_hex_digit(v u8) u8 {
	return if v < 10 { `0` + v } else { `A` + v - 10 }
}

fn xlsx_w_has_edge_space(s string) bool {
	if s == '' {
		return false
	}
	a := s[0]
	z := s[s.len - 1]
	return a == ` ` || a == `\t` || a == `\n` || a == `\r` || z == ` ` || z == `\t` || z == `\n`
		|| z == `\r`
}

// xlsx_w_put_int appends a decimal integer without allocating.
fn xlsx_w_put_int(mut sb strings.Builder, v i64) {
	if v == 0 {
		sb.write_u8(`0`)
		return
	}
	mut buf := [20]u8{}
	mut u := if v < 0 { u64(-(v + 1)) + 1 } else { u64(v) }
	mut i := 20
	for u > 0 {
		i--
		buf[i] = u8(`0` + u % 10)
		u /= 10
	}
	if v < 0 {
		sb.write_u8(`-`)
	}
	for j in i .. 20 {
		sb.write_u8(buf[j])
	}
}

// xlsx_w_serial_text — a date serial as cell text: an integral serial as its
// digits, any other as a float's.
fn xlsx_w_serial_text(f f64) string {
	if f == math.floor(f) && math.abs(f) < 1e15 {
		return i64(f).str()
	}
	return xlsx_float_text(f)
}

// ── the stylesheet (§2.5) ─────────────────────────────────────────────

// XlsxWStyles interns number formats, fonts, fills, borders and cell formats
// (xfs) by their XML, which is their signature: a workbook of a million cells in
// two styles carries two xfs. Index 0 of each table is the default.
struct XlsxWStyles {
mut:
	numfmt_ids   map[string]int
	numfmt_codes []string // the custom codes, ids from 164
	font_ids     map[string]int
	fonts        []string
	fill_ids     map[string]int
	fills        []string
	border_ids   map[string]int
	borders      []string
	xf_ids       map[string]int
	xfs          []string
	kind_xf      []int // the xf of a date-kind value with no cell map, by XlsxSerialKind
}

fn (mut st XlsxWStyles) init() {
	st.fonts = [xlsx_w_default_font]
	st.font_ids[xlsx_w_default_font] = 0
	st.fills = ['<fill><patternFill patternType="none"/></fill>',
		'<fill><patternFill patternType="gray125"/></fill>']
	st.borders = [xlsx_w_default_border]
	st.border_ids[xlsx_w_default_border] = 0
	st.xfs = [xlsx_w_default_xf]
	st.xf_ids[xlsx_w_default_xf] = 0
	st.kind_xf = []int{len: 5, init: -1}
}

// numfmt_id — the id of a format code: 0 for General, a built-in id for a
// built-in code, a custom id from 164 otherwise.
fn (mut st XlsxWStyles) numfmt_id(fmt_code string) int {
	if fmt_code == '' || fmt_code == 'General' {
		return 0
	}
	if id := st.numfmt_ids[fmt_code] {
		return id
	}
	mut id := -1
	for b in xlsx_w_builtin_ids {
		if xlsx_builtin_format_code(b) == fmt_code {
			id = b
			break
		}
	}
	if id < 0 {
		id = 164 + st.numfmt_codes.len
		st.numfmt_codes << fmt_code
	}
	st.numfmt_ids[fmt_code] = id
	return id
}

fn xlsx_w_intern(mut ids map[string]int, mut table []string, x string) int {
	if id := ids[x] {
		return id
	}
	id := table.len
	table << x
	ids[x] = id
	return id
}

// kind_default_xf — the xf of a plain date / datetime / time / duration value:
// its §2.4 default format, no style.
fn (mut st XlsxWStyles) kind_default_xf(kind XlsxSerialKind) int {
	k := int(kind)
	if st.kind_xf[k] >= 0 {
		return st.kind_xf[k]
	}
	xf := st.xf(st.numfmt_id(xlsx_default_format_code(kind)), 0, 0, 0, '', false)
	st.kind_xf[k] = xf
	return xf
}

// xf — the index of a cell format, interned: its number format, font, fill,
// border and alignment, and `unlocked` (§2.5 `locked: false`) as
// `<protection locked="0"/>`, which only a protected sheet enforces.
fn (mut st XlsxWStyles) xf(numfmt int, font int, fill int, border int, align string, unlocked bool) int {
	if numfmt == 0 && font == 0 && fill == 0 && border == 0 && align == '' && !unlocked {
		return 0
	}
	mut x := strings.new_builder(160)
	x.write_string('<xf numFmtId="${numfmt}" fontId="${font}" fillId="${fill}" borderId="${border}" xfId="0"')
	if numfmt != 0 {
		x.write_string(' applyNumberFormat="1"')
	}
	if font != 0 {
		x.write_string(' applyFont="1"')
	}
	if fill != 0 {
		x.write_string(' applyFill="1"')
	}
	if border != 0 {
		x.write_string(' applyBorder="1"')
	}
	if align != '' {
		x.write_string(' applyAlignment="1"')
	}
	if unlocked {
		x.write_string(' applyProtection="1"')
	}
	if align != '' || unlocked {
		// CT_Xf's children are in order: alignment, then protection
		x.write_u8(`>`)
		x.write_string(align)
		if unlocked {
			x.write_string('<protection locked="0"/>')
		}
		x.write_string('</xf>')
	} else {
		x.write_string('/>')
	}
	return xlsx_w_intern(mut st.xf_ids, mut st.xfs, x.str())
}

// cell_xf — the xf of a cell: its number format and its style map (§2.5),
// the style's keys and values checked (CXER7503 on an unknown key or value).
// `col_unlocked` is the cell's column's `locked: false` (§2.1), which the
// style's own `locked` overrides.
fn (mut st XlsxWStyles) cell_xf(numfmt_code string, style_in ?cx.Node, where string, col_unlocked bool) !int {
	numfmt := st.numfmt_id(numfmt_code)
	style := style_in or { return st.xf(numfmt, 0, 0, 0, '', col_unlocked) }
	m := meta_unwrap(style)
	if !m.is_map_node() {
		return xlsx_w_fail('${where}: style is a map, got ${xlsx_w_desc(m)}')
	}
	mut font_name := 'Calibri'
	mut font_size := '11'
	mut bold := false
	mut italic := false
	mut strike := false
	mut underline := ''
	mut font_color := ''
	mut fill := ''
	mut halign := ''
	mut valign := ''
	mut wrap := false
	mut unlocked := col_unlocked
	mut sides := ['', '', '', ''] // left, right, top, bottom
	for e in m.map_entries() {
		k := e.key_str()
		if e.is_compound() || e.is_decl() {
			return xlsx_w_fail('${where}: style key "${k}" is not a style key')
		}
		v := meta_unwrap(e.value)
		match k {
			'font-name' {
				font_name = xlsx_w_str(v) or {
					return xlsx_w_fail('${where}: style font-name is a string, got ${xlsx_w_desc(v)}')
				}
				if font_name.len == 0 {
					return xlsx_w_fail('${where}: style font-name is empty')
				}
			}
			'font-size' {
				size, text := xlsx_w_number(v) or {
					return xlsx_w_fail('${where}: style font-size is a number, got ${xlsx_w_desc(v)}')
				}
				font_size = text
				if !(size >= 1 && size <= 409) {
					return xlsx_w_fail('${where}: style font-size ${font_size} is outside 1–409 points')
				}
			}
			'bold', 'italic', 'strike', 'wrap', 'locked' {
				b := xlsx_w_bool(v) or {
					return xlsx_w_fail('${where}: style ${k} is a bool, got ${xlsx_w_desc(v)}')
				}
				match k {
					'bold' { bold = b }
					'italic' { italic = b }
					'strike' { strike = b }
					'locked' { unlocked = !b }
					else { wrap = b }
				}
			}
			'underline' {
				a := xlsx_w_style_atom(v, k, ['single', 'double', 'none'], where)!
				underline = if a == 'none' { '' } else { a }
			}
			'font-color', 'fill' {
				c := xlsx_w_str(v) or {
					return xlsx_w_fail('${where}: style ${k} is an \'RRGGBB\' string, got ${xlsx_w_desc(v)}')
				}
				if c.len != 6 || !c.bytes().all(it.is_hex_digit()) {
					return xlsx_w_fail('${where}: style ${k} "${c}" is not six hex digits RRGGBB')
				}
				if k == 'fill' {
					fill = c
				} else {
					font_color = c
				}
			}
			'align' {
				halign = xlsx_w_style_atom(v, k, ['general', 'left', 'center', 'right', 'justify'],
					where)!
			}
			'valign' {
				valign = xlsx_w_style_atom(v, k, ['top', 'center', 'bottom'], where)!
			}
			'border' {
				if v.is_map_node() {
					for be in v.map_entries() {
						bk := be.key_str()
						pos := ['left', 'right', 'top', 'bottom'].index(bk)
						if be.is_compound() || be.is_decl() || pos < 0 {
							return xlsx_w_fail('${where}: style border key "${bk}" is not a side (top, bottom, left, right)')
						}
						a := xlsx_w_style_atom(be.value, 'border ${bk}', xlsx_border_styles, where)!
						sides[pos] = if a == 'none' { '' } else { a }
					}
				} else {
					a := xlsx_w_style_atom(v, k, xlsx_border_styles, where)!
					s := if a == 'none' { '' } else { a }
					sides = [s, s, s, s]
				}
			}
			else {
				return xlsx_w_fail('${where}: unknown style key "${k}" (the keys are font-name, font-size, bold, italic, strike, underline, font-color, fill, align, valign, wrap, border, locked)')
			}
		}
	}
	// font
	mut fx := strings.new_builder(128)
	fx.write_string('<font>')
	if bold {
		fx.write_string('<b/>')
	}
	if italic {
		fx.write_string('<i/>')
	}
	if strike {
		fx.write_string('<strike/>')
	}
	if underline == 'single' {
		fx.write_string('<u/>')
	} else if underline == 'double' {
		fx.write_string('<u val="double"/>')
	}
	fx.write_string('<sz val="${font_size}"/>')
	if font_color != '' {
		fx.write_string('<color rgb="FF${font_color}"/>')
	}
	fx.write_string('<name val="')
	xlsx_w_esc(mut fx, font_name, true)
	fx.write_string('"/>')
	if font_name == 'Calibri' {
		fx.write_string('<family val="2"/>')
	}
	fx.write_string('</font>')
	font := xlsx_w_intern(mut st.font_ids, mut st.fonts, fx.str())
	// fill
	mut fill_id := 0
	if fill != '' {
		fill_id = xlsx_w_intern(mut st.fill_ids, mut st.fills,
			'<fill><patternFill patternType="solid"><fgColor rgb="FF${fill}"/><bgColor indexed="64"/></patternFill></fill>')
	}
	// border
	mut border := 0
	if sides.any(it.len > 0) {
		mut bx := strings.new_builder(96)
		bx.write_string('<border>')
		for i, side in ['left', 'right', 'top', 'bottom'] {
			if sides[i].len > 0 {
				bx.write_string('<${side} style="${sides[i]}"/>')
			} else {
				bx.write_string('<${side}/>')
			}
		}
		bx.write_string('<diagonal/></border>')
		border = xlsx_w_intern(mut st.border_ids, mut st.borders, bx.str())
	}
	// alignment
	mut align := ''
	if halign != '' || valign != '' || wrap {
		mut ax := strings.new_builder(64)
		ax.write_string('<alignment')
		if halign != '' {
			ax.write_string(' horizontal="${halign}"')
		}
		if valign != '' {
			ax.write_string(' vertical="${valign}"')
		}
		if wrap {
			ax.write_string(' wrapText="1"')
		}
		ax.write_string('/>')
		align = ax.str()
	}
	return st.xf(numfmt, font, fill_id, border, align, unlocked)
}

fn xlsx_w_style_atom(v_in cx.Node, key string, allowed []string, where string) !string {
	v := meta_unwrap(v_in)
	a := xlsx_w_atom(v) or {
		return xlsx_w_fail('${where}: style ${key} is one of :${allowed.join(', :')}, got ${xlsx_w_desc(v)}')
	}
	if a !in allowed {
		return xlsx_w_fail('${where}: style ${key} is one of :${allowed.join(', :')}, got :${a}')
	}
	return a
}

// xml — the stylesheet part.
fn (st &XlsxWStyles) xml() string {
	mut sb := strings.new_builder(1024)
	sb.write_string(xlsx_w_decl)
	sb.write_string('<styleSheet xmlns="${xlsx_w_ns_main}">')
	if st.numfmt_codes.len > 0 {
		sb.write_string('<numFmts count="${st.numfmt_codes.len}">')
		for i, fc in st.numfmt_codes {
			sb.write_string('<numFmt numFmtId="${164 + i}" formatCode="')
			xlsx_w_esc(mut sb, fc, true)
			sb.write_string('"/>')
		}
		sb.write_string('</numFmts>')
	}
	sb.write_string('<fonts count="${st.fonts.len}">')
	for f in st.fonts {
		sb.write_string(f)
	}
	sb.write_string('</fonts><fills count="${st.fills.len}">')
	for f in st.fills {
		sb.write_string(f)
	}
	sb.write_string('</fills><borders count="${st.borders.len}">')
	for b in st.borders {
		sb.write_string(b)
	}
	sb.write_string('</borders><cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>')
	sb.write_string('<cellXfs count="${st.xfs.len}">')
	for x in st.xfs {
		sb.write_string(x)
	}
	sb.write_string('</cellXfs><cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>')
	sb.write_string('<dxfs count="0"/><tableStyles count="0" defaultTableStyle="TableStyleMedium9" defaultPivotStyle="PivotStyleLight16"/>')
	sb.write_string('</styleSheet>')
	return sb.str()
}

// ── cells and rows ────────────────────────────────────────────────────

// XlsxWCtx — the state a workbook's sheets share while they are written: the
// stylesheet, the shared-strings table (unless `inline_str`, the streaming
// writer's choice, §4), the date system and the column-letter cache.
struct XlsxWCtx {
mut:
	styles     XlsxWStyles
	sst_ids    map[string]int
	sst        []string
	sst_count  int
	inline_str bool
	epoch1904  bool
	cols       []string
	// the last float and the last date-kind value of each kind, with their
	// cell text: columns repeat values, and the text is the costly part
	last_float      f64
	last_float_text string
	last_date       []string = []string{len: 5}
	last_serial     []string = []string{len: 5}
	// the sheet in progress's columns declared `locked: false` (§2.1), by
	// 1-based column; a plain value written in one takes the unlocked twin of
	// its default format, cached per workbook (-1 until first met)
	unlocked     []bool
	unl_plain_xf int   = -1
	unl_kind_xf  []int = []int{len: 5, init: -1}
}

fn (c &XlsxWCtx) col_unlocked(col int) bool {
	return col <= c.unlocked.len && c.unlocked[col - 1]
}

// unlocked_value_xf — the xf of a plain value in an unlocked column: its
// default number format (§2.4) and `<protection locked="0"/>`.
fn (mut c XlsxWCtx) unlocked_value_xf(v XlsxWValue) int {
	if v.kind == .serial {
		k := int(v.dkind)
		if c.unl_kind_xf[k] < 0 {
			c.unl_kind_xf[k] = c.styles.xf(c.styles.numfmt_id(xlsx_default_format_code(v.dkind)),
				0, 0, 0, '', true)
		}
		return c.unl_kind_xf[k]
	}
	if c.unl_plain_xf < 0 {
		c.unl_plain_xf = c.styles.xf(0, 0, 0, 0, '', true)
	}
	return c.unl_plain_xf
}

fn (mut c XlsxWCtx) col_name(col int) string {
	for c.cols.len < col {
		c.cols << xlsx_col_letters(c.cols.len + 1)
	}
	return c.cols[col - 1]
}

// XlsxWValue — a cell's value classified for writing.
enum XlsxWValKind {
	null
	integer // `ival` is the int
	number  // `text` is the number's cell text
	text
	boolean
	serial // a date, datetime, time or duration: `text` the serial, `kind` its kind
}

struct XlsxWValue {
	kind  XlsxWValKind
	text  string
	ival  i64
	truth bool
	dkind XlsxSerialKind
}

// classify reads a value node (§2.2): int, float, decimal / bigint (as a double),
// string, bool, date, datetime, time, duration or null; none for anything else.
fn (mut c XlsxWCtx) classify(n cx.Node) ?XlsxWValue {
	if !n.is_scalar_node() {
		return none
	}
	match n.scalar_kind() {
		.null_type {
			return XlsxWValue{
				kind: .null
			}
		}
		.int_type {
			return XlsxWValue{
				kind: .integer
				ival: n.scalar_value().int_value()
			}
		}
		.float_type {
			f := n.scalar_value().float_value()
			if math.is_nan(f) || math.is_inf(f, 0) {
				return none
			}
			if math.f64_bits(f) != math.f64_bits(c.last_float) || c.last_float_text == '' {
				c.last_float = f
				c.last_float_text = xlsx_float_text(f)
			}
			return XlsxWValue{
				kind: .number
				text: c.last_float_text
			}
		}
		.decimal_type, .bigint_type {
			f := n.scalar_value().string_value().f64()
			if math.is_nan(f) || math.is_inf(f, 0) {
				return none
			}
			return XlsxWValue{
				kind: .number
				text: xlsx_float_text(f)
			}
		}
		.string_type {
			return XlsxWValue{
				kind: .text
				text: n.scalar_value().string_value()
			}
		}
		.bool_type {
			return XlsxWValue{
				kind:  .boolean
				truth: n.scalar_value().bool_value()
			}
		}
		.date_type, .datetime_type, .time_type, .duration_type {
			dkind := match n.scalar_kind() {
				.date_type { XlsxSerialKind.date }
				.datetime_type { XlsxSerialKind.datetime }
				.time_type { XlsxSerialKind.time }
				else { XlsxSerialKind.elapsed }
			}

			// a column of dates repeats its values: the last serial of each kind is kept
			k := int(dkind)
			text := n.scalar_value().string_value()
			if c.last_date[k] != text || c.last_serial[k] == '' {
				serial := xlsx_node_serial(n, c.epoch1904) or { return none }
				c.last_date[k] = text
				c.last_serial[k] = xlsx_w_serial_text(serial)
			}
			return XlsxWValue{
				kind:  .serial
				text:  c.last_serial[k]
				dkind: dkind
			}
		}
		else {
			return none
		}
	}
}

// write_row writes row `r` (1-based) of the sheet `sheet` into `sb`: a `<row>`
// holding one `<c>` per non-null item, nothing when the row has no cell. A row
// item is a value (§2.2) or a cell map (§2.3); anything else refuses CXER7503.
fn (mut c XlsxWCtx) write_row(mut sb strings.Builder, sheet string, r int, items []cx.Node) ! {
	mut opened := false
	mut rtext := ''
	for ci, item_in in items {
		item := meta_unwrap(item_in)
		if xlsx_w_is_null(item) {
			continue
		}
		col := ci + 1
		if col > xlsx_w_max_cols {
			return xlsx_w_fail('sheet "${sheet}", row ${r}: column ${col} is above the ${xlsx_w_max_cols}-column limit')
		}
		if !opened {
			rtext = r.str()
			sb.write_string('<row r="')
			sb.write_string(rtext)
			sb.write_string('">')
			opened = true
		}
		if item.is_scalar_node() {
			v := c.classify(item) or {
				return xlsx_w_fail('${sheet}!${c.col_name(col)}${r}: a cell value is an int, float, decimal, bigint, string, bool, date, datetime, time, duration or null, got ${xlsx_w_cell_desc(item)}')
			}
			mut xf := 0
			if c.unlocked.len > 0 && c.col_unlocked(col) {
				xf = c.unlocked_value_xf(v)
			} else if v.kind == .serial {
				xf = c.styles.kind_default_xf(v.dkind)
			}
			c.put_cell(mut sb, col, rtext, v, xf, '')
		} else if item.is_map_node() {
			c.put_cell_map(mut sb, sheet, col, r, rtext, item)!
		} else {
			return xlsx_w_fail('${sheet}!${c.col_name(col)}${r}: a cell is a value or a cell map, got ${xlsx_w_desc(item)}')
		}
	}
	if opened {
		sb.write_string('</row>')
	}
}

fn xlsx_w_cell_desc(n cx.Node) string {
	if n.is_scalar_node() && (n.scalar_kind() == .float_type || n.scalar_kind() == .decimal_type
		|| n.scalar_kind() == .bigint_type) {
		return 'a non-finite number'
	}
	return xlsx_w_desc(n)
}

fn (mut c XlsxWCtx) put_cell_map(mut sb strings.Builder, sheet string, col int, r int, rtext string, m cx.Node) ! {
	where := '${sheet}!${c.col_name(col)}${r}'
	xlsx_w_closed_keys(m, ['value', 'type', 'formula', 'number-format', 'style'], where)!
	mut v := XlsxWValue{
		kind: .null
	}
	mut has_value := false
	if vn := m.map_get('value') {
		has_value = true
		vu := meta_unwrap(vn)
		v = c.classify(vu) or {
			return xlsx_w_fail('${where}: value is an int, float, decimal, bigint, string, bool, date, datetime, time, duration or null, got ${xlsx_w_cell_desc(vu)}')
		}
	}
	xlsx_w_cell_type(m, where)!
	formula := xlsx_w_cell_formula(m, where)!
	if !has_value && formula == '' {
		return xlsx_w_fail('${where}: a cell map carries a value, a formula, or both')
	}
	mut numfmt := xlsx_w_cell_numfmt(m, where)!
	if numfmt == '' && v.kind == .serial {
		numfmt = xlsx_default_format_code(v.dkind)
	}
	xf := c.styles.cell_xf(numfmt, m.map_get('style'), where, c.col_unlocked(col))!
	c.put_cell(mut sb, col, rtext, v, xf, formula)
}

// xlsx_w_cell_type checks a cell map's `type` (§2.3: one of the type atoms),
// which is read back, never written; emit, write-row and emit-ods check it.
fn xlsx_w_cell_type(m cx.Node, where string) ! {
	if tn := m.map_get('type') {
		a := xlsx_w_atom(tn) or {
			return xlsx_w_fail('${where}: type is an atom, got ${xlsx_w_desc(meta_unwrap(tn))}')
		}
		if a !in xlsx_type_atoms {
			return xlsx_w_fail('${where}: type is one of :${xlsx_type_atoms.join(', :')}, got :${a}')
		}
	}
}

// xlsx_w_cell_formula reads a cell map's `formula` (§2.3, §4): a string, its
// leading `=` dropped, not empty; '' when the map carries none.
fn xlsx_w_cell_formula(m cx.Node, where string) !string {
	fnode := m.map_get('formula') or { return '' }
	mut formula := xlsx_w_str(fnode) or {
		return xlsx_w_fail('${where}: formula is a string, got ${xlsx_w_desc(meta_unwrap(fnode))}')
	}
	if formula.starts_with('=') {
		formula = formula[1..]
	}
	if formula == '' {
		return xlsx_w_fail('${where}: formula is empty')
	}
	return formula
}

// xlsx_w_cell_numfmt reads a cell map's `number-format` (§2.3): a string, not
// empty; '' when the map carries none.
fn xlsx_w_cell_numfmt(m cx.Node, where string) !string {
	nf := m.map_get('number-format') or { return '' }
	numfmt := xlsx_w_str(nf) or {
		return xlsx_w_fail('${where}: number-format is a string, got ${xlsx_w_desc(meta_unwrap(nf))}')
	}
	if numfmt == '' {
		return xlsx_w_fail('${where}: number-format is empty')
	}
	return numfmt
}

// put_cell writes one `<c>`: its reference, its xf when not the default, its
// type, its formula and its value.
fn (mut c XlsxWCtx) put_cell(mut sb strings.Builder, col int, rtext string, v XlsxWValue, xf int, formula string) {
	sb.write_string('<c r="')
	sb.write_string(c.col_name(col))
	sb.write_string(rtext)
	sb.write_u8(`"`)
	if xf != 0 {
		sb.write_string(' s="')
		xlsx_w_put_int(mut sb, i64(xf))
		sb.write_u8(`"`)
	}
	match v.kind {
		.text {
			if formula != '' {
				sb.write_string(' t="str"><f>')
				xlsx_w_esc(mut sb, formula, false)
				sb.write_string('</f><v>')
				xlsx_w_esc(mut sb, v.text, false)
				sb.write_string('</v></c>')
			} else if c.inline_str {
				sb.write_string(' t="inlineStr"><is>')
				xlsx_w_put_t(mut sb, v.text)
				sb.write_string('</is></c>')
			} else {
				c.sst_count++
				id := c.sst_ids[v.text] or {
					n := c.sst.len
					c.sst << v.text
					c.sst_ids[v.text] = n
					n
				}
				sb.write_string(' t="s"><v>')
				xlsx_w_put_int(mut sb, i64(id))
				sb.write_string('</v></c>')
			}
			return
		}
		.boolean {
			sb.write_string(' t="b">')
		}
		.null {
			if formula == '' {
				sb.write_string('/>')
				return
			}
			sb.write_u8(`>`)
		}
		else {
			sb.write_u8(`>`)
		}
	}

	if formula != '' {
		sb.write_string('<f>')
		xlsx_w_esc(mut sb, formula, false)
		sb.write_string('</f>')
	}
	match v.kind {
		.boolean {
			sb.write_string(if v.truth { '<v>1</v>' } else { '<v>0</v>' })
		}
		.integer {
			sb.write_string('<v>')
			xlsx_w_put_int(mut sb, v.ival)
			sb.write_string('</v>')
		}
		.number, .serial {
			sb.write_string('<v>')
			sb.write_string(v.text)
			sb.write_string('</v>')
		}
		else {}
	}

	sb.write_string('</c>')
}

// xlsx_w_put_t writes a `<t>` text element, preserving edge whitespace.
fn xlsx_w_put_t(mut sb strings.Builder, s string) {
	if s == '' {
		sb.write_string('<t/>')
		return
	}
	if xlsx_w_has_edge_space(s) {
		sb.write_string('<t xml:space="preserve">')
	} else {
		sb.write_string('<t>')
	}
	xlsx_w_esc(mut sb, s, false)
	sb.write_string('</t>')
}

// sst_part — the shared-strings part: every text cell's string, deduplicated in
// first-seen order, deflated a block at a time.
fn (c &XlsxWCtx) sst_part(name string) !XlsxWPart {
	mut o := xlsx_w_part_out(name)
	mut sb := strings.new_builder(xlsx_w_flush_at + 4096)
	sb.write_string(xlsx_w_decl)
	sb.write_string('<sst xmlns="${xlsx_w_ns_main}" count="${c.sst_count}" uniqueCount="${c.sst.len}"')
	if c.sst.len == 0 {
		sb.write_string('/>')
		return o.finish(mut sb)
	}
	sb.write_u8(`>`)
	for s in c.sst {
		sb.write_string('<si>')
		xlsx_w_put_t(mut sb, s)
		sb.write_string('</si>')
		o.put_if_full(mut sb)!
	}
	sb.write_string('</sst>')
	return o.finish(mut sb)
}

// ── a worksheet part ──────────────────────────────────────────────────

// xlsx_w_cols_xml checks a sheet's columns (§2.1: maps {min, max, width} and
// an optional `locked`, the ranges ascending without overlap) and answers the
// `<cols>` element and the columns declared
// `locked: false`, by 1-based column (empty when none). An unlocked column's
// `<col>` carries the unlocked format as its style, so its empty cells are
// open on a protected sheet; the cells written in it take it too (write_row).
fn xlsx_w_cols_xml(sheet string, columns []cx.Node, mut st XlsxWStyles) !(string, []bool) {
	if columns.len == 0 {
		return '', []bool{}
	}
	mut unlocked := []bool{}
	mut sb := strings.new_builder(64 * columns.len)
	sb.write_string('<cols>')
	mut prev_max := 0
	for i, col_in in columns {
		m := meta_unwrap(col_in)
		what := 'sheet "${sheet}", column entry ${i + 1}'
		if !m.is_map_node() {
			return xlsx_w_fail('${what} is a map {min, max, width}, got ${xlsx_w_desc(m)}')
		}
		xlsx_w_closed_keys(m, ['min', 'max', 'width', 'locked'], what)!
		mut bounds := [0, 0]
		for bi, key in ['min', 'max'] {
			bn := m.map_get(key) or { return xlsx_w_fail('${what} has no ${key}') }
			b := xlsx_w_int_of(bn) or {
				return xlsx_w_fail('${what}: ${key} is an int, got ${xlsx_w_desc(meta_unwrap(bn))}')
			}
			if b < 1 || b > xlsx_w_max_cols {
				return xlsx_w_fail('${what}: ${key} ${b} is outside columns 1–${xlsx_w_max_cols}')
			}
			bounds[bi] = int(b)
		}
		if bounds[0] > bounds[1] {
			return xlsx_w_fail('${what}: min ${bounds[0]} is above max ${bounds[1]}')
		}
		if bounds[0] <= prev_max {
			return xlsx_w_fail('${what}: columns ${bounds[0]}–${bounds[1]} overlap or precede the entry before (column ranges ascend without overlap)')
		}
		prev_max = bounds[1]
		wn_in := m.map_get('width') or { return xlsx_w_fail('${what} has no width') }
		wn := meta_unwrap(wn_in)
		width, wtext := xlsx_w_number(wn) or {
			return xlsx_w_fail('${what}: width is a number, got ${xlsx_w_desc(wn)}')
		}
		if !(width >= 0 && width <= 255) {
			return xlsx_w_fail('${what}: width ${wtext} is outside 0–255 characters')
		}
		mut col_unlocked := false
		if ln := m.map_get('locked') {
			locked := xlsx_w_bool(ln) or {
				return xlsx_w_fail('${what}: locked is a bool, got ${xlsx_w_desc(meta_unwrap(ln))}')
			}
			col_unlocked = !locked
		}
		sb.write_string('<col min="${bounds[0]}" max="${bounds[1]}" width="${wtext}"')
		if col_unlocked {
			xf := st.xf(0, 0, 0, 0, '', true)
			sb.write_string(' style="${xf}"')
			for unlocked.len < bounds[1] {
				unlocked << false
			}
			for k in bounds[0] .. bounds[1] + 1 {
				unlocked[k - 1] = true
			}
		}
		sb.write_string(' customWidth="1"/>')
	}
	sb.write_string('</cols>')
	return sb.str(), unlocked
}

// xlsx_w_merged_xml checks a sheet's merged ranges (`A1:C1`, the first corner
// top-left, at least two cells, no two overlapping) and answers `<mergeCells>`.
fn xlsx_w_merged_xml(sheet string, merged []cx.Node) !string {
	if merged.len == 0 {
		return ''
	}
	mut boxes := [][]int{cap: merged.len}
	mut sb := strings.new_builder(32 * merged.len)
	sb.write_string('<mergeCells count="${merged.len}">')
	for i, r_in in merged {
		rn := meta_unwrap(r_in)
		what := 'sheet "${sheet}", merged range ${i + 1}'
		rs := xlsx_w_str(rn) or {
			return xlsx_w_fail('${what} is a range string like \'A1:C1\', got ${xlsx_w_desc(rn)}')
		}
		parts := rs.split(':')
		if parts.len != 2 {
			return xlsx_w_fail('${what} "${rs}" is not a range like A1:C1')
		}
		c1, r1 := xlsx_w_parse_ref(parts[0]) or {
			return xlsx_w_fail('${what} "${rs}" is not a range like A1:C1')
		}
		c2, r2 := xlsx_w_parse_ref(parts[1]) or {
			return xlsx_w_fail('${what} "${rs}" is not a range like A1:C1')
		}
		if c1 > c2 || r1 > r2 {
			return xlsx_w_fail('${what} "${rs}": the first corner is the top-left one')
		}
		if c1 == c2 && r1 == r2 {
			return xlsx_w_fail('${what} "${rs}" is one cell; a merged range spans at least two')
		}
		for j, b in boxes {
			if c1 <= b[2] && b[0] <= c2 && r1 <= b[3] && b[1] <= r2 {
				return xlsx_w_fail('${what} "${rs}" overlaps merged range ${j + 1}')
			}
		}
		boxes << [c1, r1, c2, r2]
		sb.write_string('<mergeCell ref="${rs}"/>')
	}
	sb.write_string('</mergeCells>')
	return sb.str()
}

// sheet_part — the worksheet part of one sheet (§3.2): its dimension, views,
// column widths, cells and merged ranges, deflated a block at a time as the
// rows are written.
fn (mut c XlsxWCtx) sheet_part(name string, sh XlsxWSheetIn, first bool) !XlsxWPart {
	cols_xml, unlocked := xlsx_w_cols_xml(sh.name, sh.columns, mut c.styles)!
	c.unlocked = unlocked
	merged_xml := xlsx_w_merged_xml(sh.name, sh.merged)!
	// the rows as arrays, and the rectangle the cells span (the dimension)
	mut rows := [][]cx.Node{cap: sh.rows.len}
	mut last_row := 0
	mut last_col := 0
	for i, row_in in sh.rows {
		items := xlsx_w_arr(row_in) or {
			return xlsx_w_fail('sheet "${sh.name}", row ${i + 1} is an array, got ${xlsx_w_desc(meta_unwrap(row_in))}')
		}
		mut k := items.len
		for k > 0 && xlsx_w_is_null(meta_unwrap(items[k - 1])) {
			k--
		}
		if k > 0 {
			last_row = i + 1
			if k > last_col {
				last_col = k
			}
		}
		rows << items
	}
	if last_col > xlsx_w_max_cols {
		return xlsx_w_fail('sheet "${sh.name}": column ${last_col} is above the ${xlsx_w_max_cols}-column limit')
	}
	mut o := xlsx_w_part_out(name)
	mut sb := strings.new_builder(xlsx_w_flush_at + 8192)
	dim := if last_row == 0 { 'A1' } else { 'A1:${c.col_name(last_col)}${last_row}' }
	xlsx_w_sheet_head(mut sb, dim, first, cols_xml)
	if last_row == 0 {
		sb.write_string('<sheetData/>')
	} else {
		sb.write_string('<sheetData>')
		for i in 0 .. last_row {
			c.write_row(mut sb, sh.name, i + 1, rows[i])!
			o.put_if_full(mut sb)!
		}
		sb.write_string('</sheetData>')
	}
	xlsx_w_sheet_tail(mut sb, merged_xml, sh.protect)
	c.unlocked = []bool{}
	return o.finish(mut sb)
}

// xlsx_w_sheet_head writes a worksheet part up to its sheet data: the
// declaration, the root, the dimension (`dim`; none when '', as the streaming
// writer cannot know it), the views (the first sheet selected) and the column
// widths. sheet_part and the streaming writer's write-sheet both start here.
fn xlsx_w_sheet_head(mut sb strings.Builder, dim string, first bool, cols_xml string) {
	sb.write_string(xlsx_w_decl)
	sb.write_string('<worksheet xmlns="${xlsx_w_ns_main}" xmlns:r="${xlsx_w_ns_rel}">')
	if dim != '' {
		sb.write_string('<dimension ref="${dim}"/>')
	}
	sb.write_string('<sheetViews><sheetView ')
	if first {
		sb.write_string('tabSelected="1" ')
	}
	sb.write_string('workbookViewId="0"/></sheetViews><sheetFormatPr defaultRowHeight="15"/>')
	sb.write_string(cols_xml)
}

// xlsx_w_sheet_tail writes a worksheet part after its sheet data: the sheet's
// protection when `protect` (§2.1; CT_Worksheet puts it after the sheet data
// and before the merged ranges), the merged ranges, the page margins and the
// root's end tag. No password hash is written: the protection guards against
// accidental edits, never against a reader who wants to change the sheet.
fn xlsx_w_sheet_tail(mut sb strings.Builder, merged_xml string, protect bool) {
	if protect {
		sb.write_string('<sheetProtection sheet="1" objects="1" scenarios="1"/>')
	}
	sb.write_string(merged_xml)
	sb.write_string('<pageMargins left="0.7" right="0.7" top="0.75" bottom="0.75" header="0.3" footer="0.3"/>')
	sb.write_string('</worksheet>')
}

// ── the package parts ─────────────────────────────────────────────────

fn xlsx_w_content_types(n_sheets int, with_sst bool) string {
	mut sb := strings.new_builder(1024 + 140 * n_sheets)
	sb.write_string(xlsx_w_decl)
	sb.write_string('<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">')
	sb.write_string('<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>')
	sb.write_string('<Default Extension="xml" ContentType="application/xml"/>')
	sb.write_string('<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>')
	for i in 1 .. n_sheets + 1 {
		sb.write_string('<Override PartName="/xl/worksheets/sheet${i}.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>')
	}
	sb.write_string('<Override PartName="/xl/styles.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml"/>')
	if with_sst {
		sb.write_string('<Override PartName="/xl/sharedStrings.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sharedStrings+xml"/>')
	}
	sb.write_string('<Override PartName="/docProps/core.xml" ContentType="application/vnd.openxmlformats-package.core-properties+xml"/>')
	sb.write_string('<Override PartName="/docProps/app.xml" ContentType="application/vnd.openxmlformats-officedocument.extended-properties+xml"/>')
	sb.write_string('</Types>')
	return sb.str()
}

fn xlsx_w_root_rels() string {
	return xlsx_w_decl +
		'<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">' +
		'<Relationship Id="rId1" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument" Target="xl/workbook.xml"/>' +
		'<Relationship Id="rId2" Type="http://schemas.openxmlformats.org/package/2006/relationships/metadata/core-properties" Target="docProps/core.xml"/>' +
		'<Relationship Id="rId3" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/extended-properties" Target="docProps/app.xml"/>' +
		'</Relationships>'
}

fn xlsx_w_app() string {
	return xlsx_w_decl +
		'<Properties xmlns="http://schemas.openxmlformats.org/officeDocument/2006/extended-properties" xmlns:vt="http://schemas.openxmlformats.org/officeDocument/2006/docPropsVTypes">' +
		'<Application>cx-stdlib/xlsx</Application></Properties>'
}

// xlsx_w_core — the core properties, fixed (§5): created and modified at the
// unix epoch, no author.
fn xlsx_w_core() string {
	return xlsx_w_decl +
		'<cp:coreProperties xmlns:cp="http://schemas.openxmlformats.org/package/2006/metadata/core-properties" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:dcterms="http://purl.org/dc/terms/" xmlns:dcmitype="http://purl.org/dc/dcmitype/" xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">' +
		'<dcterms:created xsi:type="dcterms:W3CDTF">1970-01-01T00:00:00Z</dcterms:created>' +
		'<dcterms:modified xsi:type="dcterms:W3CDTF">1970-01-01T00:00:00Z</dcterms:modified>' +
		'</cp:coreProperties>'
}

fn xlsx_w_workbook(names []string, defined []XlsxWDefinedName, epoch1904 bool) string {
	mut sb := strings.new_builder(512 + 80 * names.len + 96 * defined.len)
	sb.write_string(xlsx_w_decl)
	sb.write_string('<workbook xmlns="${xlsx_w_ns_main}" xmlns:r="${xlsx_w_ns_rel}">')
	if epoch1904 {
		sb.write_string('<workbookPr date1904="1"/>')
	} else {
		sb.write_string('<workbookPr/>')
	}
	sb.write_string('<bookViews><workbookView activeTab="0"/></bookViews><sheets>')
	for i, name in names {
		sb.write_string('<sheet name="')
		xlsx_w_esc(mut sb, name, true)
		sb.write_string('" sheetId="${i + 1}" r:id="rId${i + 1}"/>')
	}
	sb.write_string('</sheets>')
	if defined.len > 0 {
		sb.write_string('<definedNames>')
		for d in defined {
			sb.write_string('<definedName name="')
			xlsx_w_esc(mut sb, d.name, true)
			sb.write_u8(`"`)
			if d.local >= 0 {
				sb.write_string(' localSheetId="${d.local}"')
			}
			sb.write_u8(`>`)
			xlsx_w_esc(mut sb, d.refers_to, false)
			sb.write_string('</definedName>')
		}
		sb.write_string('</definedNames>')
	}
	sb.write_string('<calcPr calcId="124519" fullCalcOnLoad="1"/></workbook>')
	return sb.str()
}

fn xlsx_w_workbook_rels(n_sheets int, with_sst bool) string {
	mut sb := strings.new_builder(512 + 160 * n_sheets)
	sb.write_string(xlsx_w_decl)
	sb.write_string('<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">')
	for i in 1 .. n_sheets + 1 {
		sb.write_string('<Relationship Id="rId${i}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet" Target="worksheets/sheet${i}.xml"/>')
	}
	sb.write_string('<Relationship Id="rId${n_sheets + 1}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/styles" Target="styles.xml"/>')
	if with_sst {
		sb.write_string('<Relationship Id="rId${n_sheets + 2}" Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/sharedStrings" Target="sharedStrings.xml"/>')
	}
	sb.write_string('</Relationships>')
	return sb.str()
}
