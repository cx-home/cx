module code

import cx
import math
import strings

// stdlib_ods.v — parse-ods and emit-ods (xlsx.md §3.5, over the workbook map
// of §2): an OpenDocument spreadsheet at the capability of pandas' `odf`
// engine — typed cell values per sheet, no formulas, no styles.
//
// Reading: the package is opened as the read path opens an xlsx
// (xlsx_open_package: an OLE file is CXER7501, bytes that are not a zip
// CXER7500); a `mimetype` entry naming anything but an ods is CXER7501, and
// a package without `content.xml` is CXER7500. `content.xml` is read in one
// pass of the byte-level scanner (stdlib_xlsx_xml.v): the automatic column
// styles' widths, then every `table:table` in document order as a sheet.
// Repeated rows and cells are expanded as pandas expands them: a row or a run
// of cells with no value is held back and written only when a value follows,
// so the filler LibreOffice writes to the sheet's last row and column never
// becomes cells, and a value repeated N times is N cells.
//
// Writing: `mimetype` first and stored, then the manifest, `content.xml`,
// `styles.xml` and `meta.xml` (fixed text, §5), each deflated by the module's
// block emitter through the streaming zip writer's whole-entry form.

// one character of column width, in centimetres: the width an ods states as a
// length is reported in §2.1's character units at this rate
const ods_char_cm = 0.1865
const ods_max_rows = 1048576
const ods_max_cols = 16384
const ods_template_mimetype = 'application/vnd.oasis.opendocument.spreadsheet-template'

// ── entry points ──────────────────────────────────────────────────────

fn ods_parse(b []u8) cx.Node {
	return ods_parse_with_opts(b, cx.mk_map([]cx.MapEntry{}))
}

// ods_parse_with_opts reads an ods under parse-with-opts' options (§3.1):
// `shape` and `sheets` as for an xlsx; under `:cells` a cell map carries
// `value` and `type` only (§4).
fn ods_parse_with_opts(b []u8, opts cx.Node) cx.Node {
	o := xlsx_read_opts(meta_unwrap(opts)) or { return xlsx_err_node(err) }
	pkg := xlsx_open_package(b) or { return xlsx_err_node(err) }
	return ods_parse_package(pkg, o) or { return xlsx_err_node(err) }
}

fn ods_emit(workbook cx.Node) cx.Node {
	out := ods_w_emit(workbook) or {
		msg := err.msg()
		if idx := msg.index('|') {
			ecode := msg[..idx]
			if ecode.starts_with('cx-err:CXER75') {
				return mk_err(ecode, msg[idx + 1..])
			}
		}
		ecode := if msg.starts_with('E_XLSX_UNSUPPORTED') {
			xlsx_err_unsupported
		} else {
			xlsx_err_invalid
		}
		return mk_err(ecode, msg)
	}
	return bytes_node(out)
}

// ── reading ───────────────────────────────────────────────────────────

struct OdsSpan {
	col int
	cs  int
	rs  int
}

struct OdsSheetOut {
mut:
	rows    []cx.Node
	columns []cx.Node
	merged  []cx.Node
}

struct OdsReadCtx {
	shape int
mut:
	widths     map[string]f64 // automatic table-column style → width in characters
	cell_shape &cx.MapShape = unsafe { nil }
	atoms      map[string]cx.Node
	text       []u8
}

fn ods_check_package(pkg XlsxPackage) ! {
	if pkg.has('mimetype') {
		mt := pkg.read('mimetype')!.bytestr().trim_space()
		if mt != xlsx_ods_mimetype && mt != ods_template_mimetype {
			return error('${xlsx_err_unsupported}|E_XLSX_UNSUPPORTED: the package is "${mt}", not an OpenDocument spreadsheet')
		}
	}
	if !pkg.has('content.xml') {
		return xlsx_malformed('not an ods package: it has no content.xml')
	}
}

fn ods_parse_package(pkg XlsxPackage, o XlsxOpts) !cx.Node {
	ods_check_package(pkg)!
	xml := pkg.read('content.xml')!
	mut want_pos := map[int]bool{}
	mut want_name := map[string]bool{}
	for it in o.sheets {
		if it.scalar_kind() == .int_type {
			want_pos[int(it.int_value())] = true
		} else {
			want_name[it.string_value()] = true
		}
	}
	mut ctx := OdsReadCtx{
		shape: o.shape
	}
	if o.shape == xlsx_shape_cells {
		ctx.cell_shape = cx.mk_map_shape_strings(['value', 'type']) or { unsafe { nil } }
		for nm in xlsx_type_atoms {
			ctx.atoms[nm] = xlsx_atom(nm)
		}
	}
	mut sc := XmlScanner{
		buf: xml
	}
	mut names := []string{}
	mut parsed := map[int]OdsSheetOut{}
	for {
		t := sc.next()
		match t {
			.eof {
				break
			}
			.start, .empty {
				if sc.is('automatic-styles') {
					if t == .start {
						ctx.read_styles(mut sc)!
					}
				} else if sc.is('table') {
					i := names.len
					name := sc.attr_str('name') or { '' }
					names << name
					if !o.has_sheets || (i + 1) in want_pos || name in want_name {
						parsed[i] = ctx.read_table(mut sc) or {
							msg := err.msg()
							return error(msg.replace_once('E_XLSX_MALFORMED: ', 'E_XLSX_MALFORMED: sheet "${name}": '))
						}
					} else if t == .start && !sc.skip_element() {
						return xlsx_malformed('ods content.xml is not well-formed XML')
					}
				}
			}
			.end, .text {}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
	picked := xlsx_pick_sheets(o, names)!
	mut sheet_nodes := []cx.Node{cap: picked.len}
	for i in picked {
		sh := parsed[i] or { OdsSheetOut{} }
		sheet_nodes << xlsx_sheet_node(names[i], sh.rows, sh.columns, sh.merged, o.shape)
	}
	return xlsx_book_node(sheet_nodes, []cx.Node{}, false)
}

// ods_attr answers attribute `prefix:local`'s raw value span; when the tag
// carries no attribute under that prefix, the first attribute of that local
// name under any prefix (a producer that binds the namespace to another prefix).
fn (sc &XmlScanner) ods_attr(prefix string, local string) ?XmlSpan {
	mut at := sc.attr_s
	mut fallback := XmlSpan{-1, -1}
	for {
		a := sc.next_attr(at) or { break }
		at = a.next
		if !sc.attr_is(a, local) {
			continue
		}
		p := a.local_s - 1 - prefix.len
		if p >= 0 && sc.buf[a.local_s - 1] == `:` && sc.span_eq(p, a.local_s - 1, prefix)
			&& (p == 0 || xml_is_space(sc.buf[p - 1])) {
			return XmlSpan{a.val_s, a.val_e}
		}
		if fallback.s < 0 {
			fallback = XmlSpan{a.val_s, a.val_e}
		}
	}
	if fallback.s >= 0 {
		return fallback
	}
	return none
}

// ods_count reads a repeat or span count: absent or below 1 is 1.
fn (sc &XmlScanner) ods_count(local string) int {
	n := sc.attr_int(local) or { return 1 }
	return if n < 1 { 1 } else { n }
}

// ods_length_cm reads an ODF length (`2.258cm`, `0.889in`, `64pt`, …) in centimetres.
fn ods_length_cm(raw string) ?f64 {
	s := raw.trim_space()
	mut i := 0
	for i < s.len && ((s[i] >= `0` && s[i] <= `9`) || s[i] == `.` || s[i] == `-` || s[i] == `+`) {
		i++
	}
	if i == 0 {
		return none
	}
	v := xlsx_parse_f64(s[..i]) or { return none }
	factor := match s[i..] {
		'cm' { 1.0 }
		'mm' { 0.1 }
		'in', 'inch' { 2.54 }
		'pt' { 2.54 / 72.0 }
		'pc' { 2.54 / 6.0 }
		'px' { 2.54 / 96.0 }
		else { return none }
	}
	return v * factor
}

// read_styles reads office:automatic-styles for the table-column styles'
// widths; the scanner is on its start tag and ends past its end tag.
fn (mut ctx OdsReadCtx) read_styles(mut sc XmlScanner) ! {
	mut depth := 1
	mut cur := ''
	for depth > 0 {
		t := sc.next()
		match t {
			.start, .empty {
				if t == .start {
					depth++
				}
				if sc.is('style') {
					cur = if sc.attr_eq('family', 'table-column') {
						sc.attr_str('name') or { '' }
					} else {
						''
					}
				} else if sc.is('table-column-properties') && cur != '' {
					if w := sc.attr_str('column-width') {
						if cm := ods_length_cm(w) {
							ctx.widths[cur] = math.round(cm / ods_char_cm * 100.0) / 100.0
						}
					}
				}
			}
			.end {
				depth--
			}
			.text {}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
}

// read_table reads one table:table into its rows, column widths and merged
// ranges; the scanner is on its start tag and ends past its end tag.
fn (mut ctx OdsReadCtx) read_table(mut sc XmlScanner) !OdsSheetOut {
	mut out := OdsSheetOut{}
	if sc.tok == .empty {
		return out
	}
	mut rows := [][]cx.Node{}
	mut pending_rows := 0 // empty rows held back until a row with a value follows
	mut max_len := 0
	mut row_no := i64(0) // rows read so far, empty ones included
	mut col_no := 0 // columns declared so far
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if sc.is('table-row') {
					rep := sc.ods_count('number-rows-repeated')
					mut spans := []OdsSpan{}
					cells := ctx.read_row(mut sc, mut spans)!
					if spans.len > 0 {
						for k in 0 .. rep {
							r := row_no + k + 1
							if r > ods_max_rows {
								break
							}
							for sp in spans {
								first := xlsx_col_letters(sp.col)
								last := xlsx_col_letters(sp.col + sp.cs - 1)
								out.merged << cx.mk_string('${first}${r}:${last}${r + sp.rs - 1}')
							}
						}
					}
					if cells.len == 0 {
						pending_rows += rep
					} else {
						if i64(rows.len) + i64(pending_rows) + i64(rep) > ods_max_rows {
							return xlsx_malformed('a row past row ${ods_max_rows}')
						}
						for _ in 0 .. pending_rows {
							rows << []cx.Node{}
						}
						pending_rows = 0
						for _ in 0 .. rep {
							rows << cells
						}
						if cells.len > max_len {
							max_len = cells.len
						}
					}
					row_no += rep
				} else if sc.is('table-column') {
					rep := sc.ods_count('number-columns-repeated')
					style := sc.attr_str('style-name') or { '' }
					if col_no < ods_max_cols {
						if w := ctx.widths[style] {
							hi := if col_no + rep > ods_max_cols { ods_max_cols } else { col_no + rep }
							out.columns << xlsx_map(['min', 'max', 'width'], [
								cx.mk_int(i64(col_no + 1)),
								cx.mk_int(i64(hi)),
								cx.mk_float(w),
							])
						}
					}
					col_no = if col_no + rep > ods_max_cols { ods_max_cols } else { col_no + rep }
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('ods content.xml is not well-formed XML')
					}
				} else if sc.is('table-header-rows') || sc.is('table-rows')
					|| sc.is('table-row-group') || sc.is('table-columns')
					|| sc.is('table-column-group') || sc.is('table-header-columns') {
					// a grouping: its rows and columns are read in place
				} else if t == .start && !sc.skip_element() {
					return xlsx_malformed('ods content.xml is not well-formed XML')
				}
			}
			.end {
				if sc.is('table') {
					break
				}
			}
			.text {}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
	mut nodes := []cx.Node{cap: rows.len}
	for r in rows {
		mut items := []cx.Node{cap: max_len}
		if ctx.shape == xlsx_shape_cells {
			for v in r {
				items << ctx.cell_map(v)
			}
		} else {
			items << r
		}
		for items.len < max_len {
			items << cx.mk_null()
		}
		nodes << xlsx_arr(items)
	}
	out.rows = nodes
	return out
}

// cell_map — a value as a :cells cell map ({value, type}; null stays null).
fn (mut ctx OdsReadCtx) cell_map(v cx.Node) cx.Node {
	if v.is_null() {
		return v
	}
	atom := ctx.atoms[xlsx_type_atom(v)] or { xlsx_atom(xlsx_type_atom(v)) }
	if isnil(ctx.cell_shape) {
		return xlsx_map(['value', 'type'], [v, atom])
	}
	return cx.mk_shaped_map(ctx.cell_shape, [v, atom])
}

// read_row reads one table:table-row's cells up to its last value (trailing
// cells with no value are not kept) and its spanned cells; the scanner is on
// its start tag and ends past its end tag.
fn (mut ctx OdsReadCtx) read_row(mut sc XmlScanner, mut spans []OdsSpan) ![]cx.Node {
	mut cells := []cx.Node{}
	if sc.tok == .empty {
		return cells
	}
	mut col := 0 // cells read so far
	mut pending := 0 // cells with no value held back until a value follows
	for {
		t := sc.next()
		match t {
			.start, .empty {
				covered := sc.is('covered-table-cell')
				if covered || sc.is('table-cell') {
					rep := sc.ods_count('number-columns-repeated')
					mut v := cx.mk_null()
					if covered {
						if t == .start && !sc.skip_element() {
							return xlsx_malformed('ods content.xml is not well-formed XML')
						}
					} else {
						cs := sc.ods_count('number-columns-spanned')
						rs := sc.ods_count('number-rows-spanned')
						if cs > 1 || rs > 1 {
							for k in 0 .. rep {
								if col + k + 1 > ods_max_cols {
									break
								}
								spans << OdsSpan{col + k + 1, cs, rs}
							}
						}
						v = ctx.read_cell(mut sc)!
					}
					if v.is_null() {
						pending += rep
					} else {
						if col + rep > ods_max_cols {
							return xlsx_malformed('a cell past column ${ods_max_cols}')
						}
						for _ in 0 .. pending {
							cells << cx.mk_null()
						}
						pending = 0
						for _ in 0 .. rep {
							cells << v
						}
					}
					col += rep
					if col > ods_max_cols {
						col = ods_max_cols + 1
					}
				} else if t == .start && !sc.skip_element() {
					return xlsx_malformed('ods content.xml is not well-formed XML')
				}
			}
			.end {
				if sc.is('table-row') {
					break
				}
			}
			.text {}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
	return cells
}

// read_cell reads one table:table-cell's value by its office:value-type;
// the scanner is on its start (or empty) tag and ends past the cell.
fn (mut ctx OdsReadCtx) read_cell(mut sc XmlScanner) !cx.Node {
	vt_span := sc.ods_attr('office', 'value-type') or {
		// no value type: the cell's text, when it has any (LibreOffice reads
		// such a cell as text), else no value
		ctx.text.clear()
		ods_cell_text(mut sc, mut ctx.text)!
		if ctx.text.len == 0 {
			return cx.mk_null()
		}
		return cx.mk_string(ctx.text.bytestr())
	}
	vt := sc.span_string(vt_span.s, vt_span.e)
	mut v := cx.mk_null()
	match vt {
		'string' {
			string_value := sc.attr_str('string-value')
			ctx.text.clear()
			paragraphs := ods_cell_text(mut sc, mut ctx.text)!
			text := if paragraphs == 0 { string_value or { '' } } else { ctx.text.bytestr() }
			// an empty text cell is no value, as pandas reads it (and writes a
			// missing value)
			if text == '' {
				return cx.mk_null()
			}
			return cx.mk_string(text)
		}
		'float' {
			raw := sc.attr_str('value') or { return xlsx_malformed('a float cell has no office:value') }
			v = xlsx_number_node(raw.trim_space()) or {
				return xlsx_malformed('a float cell\'s office:value "${raw}" is not a number')
			}
		}
		'percentage', 'currency' {
			raw := sc.attr_str('value') or {
				return xlsx_malformed('a ${vt} cell has no office:value')
			}
			f := xlsx_parse_f64(raw) or {
				return xlsx_malformed('a ${vt} cell\'s office:value "${raw}" is not a number')
			}
			v = cx.mk_float(f)
		}
		'boolean' {
			b := sc.attr_bool('boolean-value') or {
				return xlsx_malformed('a boolean cell has no office:boolean-value')
			}
			v = cx.mk_bool(b)
		}
		'date' {
			raw := sc.attr_str('date-value') or {
				return xlsx_malformed('a date cell has no office:date-value')
			}
			v = xlsx_iso_node(raw) or {
				return xlsx_malformed('a date cell\'s office:date-value "${raw}" is not a date')
			}
		}
		'time' {
			raw := sc.attr_str('time-value') or {
				return xlsx_malformed('a time cell has no office:time-value')
			}
			ns := parse_duration_str(raw) or {
				return xlsx_malformed('a time cell\'s office:time-value "${raw}" is not an ISO 8601 duration')
			}
			v = cx.mk_scalar(.duration_type, cx.sv_of(format_duration_canonical(ns)))
		}
		'void' {}
		else {
			return xlsx_malformed('a cell\'s office:value-type "${vt}" is not an OpenDocument value type')
		}
	}
	if sc.tok == .start && !sc.skip_element() {
		return xlsx_malformed('ods content.xml is not well-formed XML')
	}
	return v
}

// ods_cell_text appends a cell's text — its text:p / text:h paragraphs joined
// by a newline, office:annotation (a comment) left out — and answers the
// number of paragraphs. The scanner is on the cell's start (or empty) tag and
// ends past the cell.
fn ods_cell_text(mut sc XmlScanner, mut out []u8) !int {
	if sc.tok == .empty {
		return 0
	}
	mut paragraphs := 0
	for {
		t := sc.next()
		match t {
			.start, .empty {
				if sc.is('p') || sc.is('h') {
					if paragraphs > 0 {
						out << `\n`
					}
					paragraphs++
					if t == .start {
						ods_para_text(mut sc, mut out)!
					}
				} else if t == .start && !sc.skip_element() {
					return xlsx_malformed('ods content.xml is not well-formed XML')
				}
			}
			.end {
				return paragraphs
			}
			.text {}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
	return paragraphs
}

// ods_para_text appends one paragraph's text: character data, text:s as its
// count of spaces, text:tab as a tab, text:line-break as a newline, the text
// of spans and links; annotations and notes left out.
fn ods_para_text(mut sc XmlScanner, mut out []u8) ! {
	mut depth := 1
	for depth > 0 {
		t := sc.next()
		match t {
			.text {
				sc.append_text(mut out)
			}
			.start, .empty {
				if sc.is('s') {
					n := sc.ods_count('c')
					for _ in 0 .. n {
						out << ` `
					}
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('ods content.xml is not well-formed XML')
					}
				} else if sc.is('tab') {
					out << `\t`
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('ods content.xml is not well-formed XML')
					}
				} else if sc.is('line-break') {
					out << `\n`
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('ods content.xml is not well-formed XML')
					}
				} else if sc.is('annotation') || sc.is('note') {
					if t == .start && !sc.skip_element() {
						return xlsx_malformed('ods content.xml is not well-formed XML')
					}
				} else if t == .start {
					depth++
				}
			}
			.end {
				depth--
			}
			else {
				return xlsx_malformed('ods content.xml is not well-formed XML')
			}
		}
	}
}

// ── writing ───────────────────────────────────────────────────────────

const ods_w_ns = 'xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:style="urn:oasis:names:tc:opendocument:xmlns:style:1.0" xmlns:text="urn:oasis:names:tc:opendocument:xmlns:text:1.0" xmlns:table="urn:oasis:names:tc:opendocument:xmlns:table:1.0" xmlns:fo="urn:oasis:names:tc:opendocument:xmlns:xsl-fo-compatible:1.0"'
const ods_w_decl = '<?xml version="1.0" encoding="UTF-8"?>\n'

fn ods_w_manifest() string {
	return ods_w_decl +
		'<manifest:manifest xmlns:manifest="urn:oasis:names:tc:opendocument:xmlns:manifest:1.0" manifest:version="1.2">' +
		'<manifest:file-entry manifest:full-path="/" manifest:version="1.2" manifest:media-type="${xlsx_ods_mimetype}"/>' +
		'<manifest:file-entry manifest:full-path="content.xml" manifest:media-type="text/xml"/>' +
		'<manifest:file-entry manifest:full-path="styles.xml" manifest:media-type="text/xml"/>' +
		'<manifest:file-entry manifest:full-path="meta.xml" manifest:media-type="text/xml"/>' +
		'</manifest:manifest>'
}

fn ods_w_styles() string {
	return ods_w_decl + '<office:document-styles ${ods_w_ns} office:version="1.2">' +
		'<office:styles/><office:automatic-styles/><office:master-styles/>' +
		'</office:document-styles>'
}

fn ods_w_meta() string {
	return ods_w_decl +
		'<office:document-meta xmlns:office="urn:oasis:names:tc:opendocument:xmlns:office:1.0" xmlns:meta="urn:oasis:names:tc:opendocument:xmlns:meta:1.0" xmlns:dc="http://purl.org/dc/elements/1.1/" office:version="1.2">' +
		'<office:meta><meta:generator>cx-stdlib/xlsx</meta:generator>' +
		'<meta:creation-date>1970-01-01T00:00:00Z</meta:creation-date>' +
		'<dc:date>1970-01-01T00:00:00Z</dc:date></office:meta></office:document-meta>'
}

// OdsWCell — a row item classified for writing.
enum OdsWKind {
	null
	number  // `text` is office:value and the display text
	text    // `text` is the string
	boolean // `truth`
	date    // `text` is office:date-value and the display text
	clock   // `text` is office:time-value, `disp` the display text
}

struct OdsWCell {
	kind  OdsWKind
	text  string
	disp  string
	truth bool
}

fn ods_w_emit(workbook cx.Node) ![]u8 {
	wb, _, sheet_items := xlsx_w_book_sheets(workbook)!
	mut names := []string{cap: sheet_items.len}
	mut seen := map[string]bool{}
	mut sheet_maps := []cx.Node{cap: sheet_items.len}
	for i, s_in in sheet_items {
		s, name := xlsx_w_sheet_in(s_in, i, mut seen)!
		names << name
		sheet_maps << s
	}
	// the keys emit-ods does not write are still checked as emit checks them
	_ := xlsx_w_defined_names(wb, names)!
	mut styles := XlsxWStyles{}
	styles.init()
	mut sb := strings.new_builder(4096)
	sb.write_string(ods_w_decl)
	sb.write_string('<office:document-content ${ods_w_ns} office:version="1.2">')
	sb.write_string('<office:automatic-styles/><office:body><office:spreadsheet>')
	for si, s in sheet_maps {
		name := names[si]
		rows := xlsx_w_opt_seq(s, 'rows', 'sheet "${name}"')!
		// checked as emit checks them; `locked` and `protect` are xlsx's (§3.5)
		_, _ := xlsx_w_cols_xml(name, xlsx_w_opt_seq(s, 'columns', 'sheet "${name}"')!, mut styles)!
		_ := xlsx_w_protect(s, 'sheet "${name}"')!
		_ := xlsx_w_merged_xml(name, xlsx_w_opt_seq(s, 'merged', 'sheet "${name}"')!)!
		// classify every row first: the table's column count precedes its rows
		mut grid := [][]OdsWCell{cap: rows.len}
		mut width := 0
		mut last := 0 // the last row with a value
		for ri, row_in in rows {
			items := xlsx_w_arr(row_in) or {
				return xlsx_w_fail('sheet "${name}", row ${ri + 1}: a row is an array, got ${xlsx_w_desc(meta_unwrap(row_in))}')
			}
			mut cells := []OdsWCell{cap: items.len}
			mut used := 0
			for ci, item in items {
				where := OdsWhere{name, ri + 1, ci + 1}
				c := ods_w_cell(item, where, mut styles)!
				cells << c
				if c.kind != .null {
					if ci + 1 > xlsx_w_max_cols {
						return xlsx_w_fail('sheet "${name}", row ${ri + 1}: column ${ci + 1} is above the ${xlsx_w_max_cols}-column limit')
					}
					used = ci + 1
				}
			}
			if used > 0 {
				if ri + 1 > xlsx_w_max_rows {
					return xlsx_w_fail('sheet "${name}": row ${ri + 1} is above the ${xlsx_w_max_rows}-row limit')
				}
				last = ri + 1
			}
			if used > width {
				width = used
			}
			grid << cells[..used]
		}
		sb.write_string('<table:table table:name="')
		xlsx_w_esc(mut sb, name, true)
		sb.write_string('">')
		if width > 1 {
			sb.write_string('<table:table-column table:number-columns-repeated="${width}"/>')
		} else {
			sb.write_string('<table:table-column/>')
		}
		if last == 0 {
			sb.write_string('<table:table-row><table:table-cell/></table:table-row>')
		}
		mut blank := 0 // empty rows not yet written
		for ri in 0 .. last {
			cells := grid[ri]
			if cells.len == 0 {
				blank++
				continue
			}
			ods_w_blank_rows(mut sb, blank)
			blank = 0
			sb.write_string('<table:table-row>')
			mut gap := 0
			for c in cells {
				if c.kind == .null {
					gap++
					continue
				}
				ods_w_gap(mut sb, gap)
				gap = 0
				ods_w_put_cell(mut sb, c)
			}
			sb.write_string('</table:table-row>')
		}
		sb.write_string('</table:table>')
	}
	sb.write_string('</office:spreadsheet></office:body></office:document-content>')
	content := sb.str()

	mut sink := &XlsxBufferSink{}
	mut z := xlsx_zip_writer_new(sink)
	z.add_entry('mimetype', xlsx_ods_mimetype.bytes(), false)!
	z.add_entry('META-INF/manifest.xml', ods_w_manifest().bytes(), true)!
	z.add_entry('content.xml', content.bytes(), true)!
	z.add_entry('styles.xml', ods_w_styles().bytes(), true)!
	z.add_entry('meta.xml', ods_w_meta().bytes(), true)!
	z.finish()!
	return sink.data
}

fn ods_w_blank_rows(mut sb strings.Builder, n int) {
	if n == 0 {
		return
	}
	if n == 1 {
		sb.write_string('<table:table-row><table:table-cell/></table:table-row>')
	} else {
		sb.write_string('<table:table-row table:number-rows-repeated="${n}"><table:table-cell/></table:table-row>')
	}
}

fn ods_w_gap(mut sb strings.Builder, n int) {
	if n == 0 {
		return
	}
	if n == 1 {
		sb.write_string('<table:table-cell/>')
	} else {
		sb.write_string('<table:table-cell table:number-columns-repeated="${n}"/>')
	}
}

// ods_w_cell classifies a row item: a value (§2.2) or a cell map (§2.3) whose
// `value` is written — its formula, number format and style are checked as
// emit checks them and not written (§3.5).
// OdsWhere names a cell for a refusal, built only when one is raised.
struct OdsWhere {
	sheet string
	row   int
	col   int
}

fn (w OdsWhere) str() string {
	return '${w.sheet}!${xlsx_col_letters(w.col)}${w.row}'
}

fn ods_w_cell(item_in cx.Node, where OdsWhere, mut styles XlsxWStyles) !OdsWCell {
	item := meta_unwrap(item_in)
	if item.is_scalar_node() {
		return ods_w_value(item, where)
	}
	if !item.is_map_node() {
		return xlsx_w_fail('${where}: a cell is a value or a cell map, got ${xlsx_w_desc(item)}')
	}
	ws := where.str()
	xlsx_w_closed_keys(item, ['value', 'type', 'formula', 'number-format', 'style'], ws)!
	xlsx_w_cell_type(item, ws)!
	formula := xlsx_w_cell_formula(item, ws)!
	numfmt := xlsx_w_cell_numfmt(item, ws)!
	_ := styles.cell_xf(numfmt, item.map_get('style'), ws, false)!
	vn := item.map_get('value') or {
		if formula == '' {
			return xlsx_w_fail('${where}: a cell map carries a value, a formula, or both')
		}
		return OdsWCell{
			kind: .null
		}
	}
	vu := meta_unwrap(vn)
	if !vu.is_scalar_node() {
		return xlsx_w_fail('${where}: value is an int, float, decimal, bigint, string, bool, date, datetime, time, duration or null, got ${xlsx_w_desc(vu)}')
	}
	return ods_w_value(vu, where)
}

fn ods_w_value(n cx.Node, where OdsWhere) !OdsWCell {
	sv := n.scalar_value()
	match n.scalar_kind() {
		.null_type {
			return OdsWCell{
				kind: .null
			}
		}
		.int_type {
			return OdsWCell{
				kind: .number
				text: sv.int_value().str()
			}
		}
		.float_type, .decimal_type, .bigint_type {
			f := if n.scalar_kind() == .float_type {
				sv.float_value()
			} else {
				sv.string_value().f64()
			}
			if math.is_nan(f) || math.is_inf(f, 0) {
				return xlsx_w_fail('${where}: a cell value is an int, float, decimal, bigint, string, bool, date, datetime, time, duration or null, got a non-finite number')
			}
			return OdsWCell{
				kind: .number
				text: xlsx_float_text(f)
			}
		}
		.string_type {
			s := sv.string_value()
			for c in s {
				if c < 0x20 && c != `\t` && c != `\n` && c != `\r` {
					return xlsx_w_fail('${where}: the control character U+${u32(c):04X} cannot be written to an ods (XML 1.0 cannot carry it)')
				}
			}
			return OdsWCell{
				kind: .text
				text: s
			}
		}
		.bool_type {
			return OdsWCell{
				kind:  .boolean
				truth: sv.bool_value()
			}
		}
		.date_type, .datetime_type {
			text := sv.string_value()
			y, mo, d, millis := xlsx_parse_iso(text) or {
				return xlsx_w_fail('${where}: the date "${text}" cannot be read')
			}
			mut iso := '${y:04}-${mo:02}-${d:02}'
			if n.scalar_kind() == .datetime_type {
				iso += 'T${xlsx_time_text(millis)}'
			}
			return OdsWCell{
				kind: .date
				text: iso
			}
		}
		.time_type {
			text := sv.string_value()
			millis := xlsx_parse_clock(text) or {
				return xlsx_w_fail('${where}: the time "${text}" cannot be read')
			}
			return ods_w_clock(i64(millis) * 1_000_000)
		}
		.duration_type {
			text := sv.string_value()
			ns := parse_duration_str(text) or {
				return xlsx_w_fail('${where}: the duration "${text}" cannot be read')
			}
			return ods_w_clock(ns)
		}
		else {
			return xlsx_w_fail('${where}: a cell value is an int, float, decimal, bigint, string, bool, date, datetime, time, duration or null, got ${xlsx_w_desc(n)}')
		}
	}
}

// ods_w_clock — a length of time as office:time-value (`PT09H30M00S`, the
// form LibreOffice writes, hours past 24 kept as hours) and its display text
// (`09:30:00`).
fn ods_w_clock(ns_in i64) OdsWCell {
	neg := ns_in < 0
	ns := if neg { -ns_in } else { ns_in }
	h := ns / 3_600_000_000_000
	m := (ns / 60_000_000_000) % 60
	s := (ns / 1_000_000_000) % 60
	frac := ns % 1_000_000_000
	mut fs := ''
	if frac != 0 {
		fs = '.${frac:09}'.trim_right('0')
	}
	sign := if neg { '-' } else { '' }
	return OdsWCell{
		kind: .clock
		text: '${sign}PT${h:02}H${m:02}M${s:02}${fs}S'
		disp: '${sign}${h:02}:${m:02}:${s:02}${fs}'
	}
}

fn ods_w_put_cell(mut sb strings.Builder, c OdsWCell) {
	match c.kind {
		.number {
			sb.write_string('<table:table-cell office:value-type="float" office:value="')
			sb.write_string(c.text)
			sb.write_string('"><text:p>')
			sb.write_string(c.text)
			sb.write_string('</text:p></table:table-cell>')
		}
		.text {
			sb.write_string('<table:table-cell office:value-type="string">')
			ods_w_text(mut sb, c.text)
			sb.write_string('</table:table-cell>')
		}
		.boolean {
			// pandas reads a boolean cell by its display text: TRUE / FALSE
			if c.truth {
				sb.write_string('<table:table-cell office:value-type="boolean" office:boolean-value="true"><text:p>TRUE</text:p></table:table-cell>')
			} else {
				sb.write_string('<table:table-cell office:value-type="boolean" office:boolean-value="false"><text:p>FALSE</text:p></table:table-cell>')
			}
		}
		.date {
			sb.write_string('<table:table-cell office:value-type="date" office:date-value="')
			sb.write_string(c.text)
			sb.write_string('"><text:p>')
			sb.write_string(c.text)
			sb.write_string('</text:p></table:table-cell>')
		}
		.clock {
			sb.write_string('<table:table-cell office:value-type="time" office:time-value="')
			sb.write_string(c.text)
			sb.write_string('"><text:p>')
			sb.write_string(c.disp)
			sb.write_string('</text:p></table:table-cell>')
		}
		.null {
			sb.write_string('<table:table-cell/>')
		}
	}
}

// ods_w_text writes a string as text:p paragraphs, one per line: the markup
// characters escaped, a space that follows a space or opens the paragraph as
// text:s (an ODF reader collapses white space), a tab as text:tab, a CR as a
// character reference.
fn ods_w_text(mut sb strings.Builder, s string) {
	for line in s.split('\n') {
		sb.write_string('<text:p>')
		mut spaces := 0
		mut at_start := true
		for i := 0; i < line.len; i++ {
			c := line[i]
			if c == ` ` {
				if at_start || (i > 0 && line[i - 1] == ` `) {
					spaces++
				} else {
					sb.write_u8(` `)
				}
				continue
			}
			ods_w_spaces(mut sb, spaces)
			spaces = 0
			at_start = false
			match c {
				`&` { sb.write_string('&amp;') }
				`<` { sb.write_string('&lt;') }
				`>` { sb.write_string('&gt;') }
				`\t` { sb.write_string('<text:tab/>') }
				`\r` { sb.write_string('&#13;') }
				else { sb.write_u8(c) }
			}
		}
		ods_w_spaces(mut sb, spaces)
		sb.write_string('</text:p>')
	}
}

fn ods_w_spaces(mut sb strings.Builder, n int) {
	if n == 0 {
		return
	}
	if n == 1 {
		sb.write_string('<text:s/>')
	} else {
		sb.write_string('<text:s text:c="${n}"/>')
	}
}
