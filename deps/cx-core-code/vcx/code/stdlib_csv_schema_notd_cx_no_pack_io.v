module code

import cx

// cx-stdlib/csv `rows-with-schema` (csv.md §3.1; cx-core-data#83 row 4; columnar.md §4.4): a CSV
// file read a record at a time, as csv:rows reads it, under a declared shape. Each schema column
// is a type (as parse-with-schema takes it) or a map {type: T, missing: null, pattern: P,
// formats: (F …)}; the schema is checked at the call, after the header is read (CXER1505 naming
// the column). Each declared field is checked and converted as its record is read; the first row
// outside the shape is the walk's LAST item (CXER1504 naming the row and the column), and no
// record after it is read.
//
//   csv-rows-schema-iter $handle $schema → the rows as a host pull source
//                                           (host_pull_csv_schema_rows), or the CXER1505 refusal

// CsvDayPart is one part of a :date field's LDML pattern: a literal byte, or the year (yyyy,
// four digits), the month or the day (MM / dd two digits, M / d one or two).
struct CsvDayPart {
	kind u8 // 0 a literal byte, 1 the year, 2 the month, 3 the day
	lit  u8
	two  bool // exactly two digits (MM, dd); else one or two (M, d)
}

// CsvColForm is one declared column's form.
struct CsvColForm {
mut:
	col     int // the column's index in the header
	name    string
	typ     string
	missing bool // an empty field reads as null
	pattern string
	days    [][]CsvDayPart // a :date field's patterns, in order; empty: yyyy-MM-dd
}

// CsvSchemaWalk — one rows-with-schema walk's state on the handle it reads (as CsvRowsCache is
// csv:rows'): the header's shape, each column's form (nil where the schema does not name it) and
// whether the walk has ended at a row outside the shape.
@[heap]
struct CsvSchemaWalk {
mut:
	walk   voidptr
	shape  &cx.MapShape = unsafe { nil }
	ncols  int
	forms  []CsvColForm
	form_i []int // per header column: its index in forms, -1 when undeclared
	ended  bool
}

// csv_schema_refuse is the CXER1505 refusal naming the column.
fn csv_schema_refuse(col string, why string) cx.Node {
	return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: column "${col}": ${why}')
}

// csv_day_pattern reads one LDML day pattern: yyyy, MM / M, dd / d once each, every character
// that is not a letter standing for itself. none for any other letter or run.
fn csv_day_pattern(f string) ?[]CsvDayPart {
	mut parts := []CsvDayPart{}
	mut seen := [false, false, false]
	mut i := 0
	for i < f.len {
		c := f[i]
		if (c >= `a` && c <= `z`) || (c >= `A` && c <= `Z`) {
			mut j := i
			for j < f.len && f[j] == c {
				j++
			}
			run := j - i
			kind := match c {
				`y` { if run == 4 { u8(1) } else { u8(0) } }
				`M` { if run <= 2 { u8(2) } else { u8(0) } }
				`d` { if run <= 2 { u8(3) } else { u8(0) } }
				else { u8(0) }
			}
			if kind == 0 || seen[kind - 1] {
				return none
			}
			seen[kind - 1] = true
			parts << CsvDayPart{
				kind: kind
				two:  kind == 1 || run == 2
			}
			i = j
			continue
		}
		parts << CsvDayPart{
			kind: 0
			lit:  c
		}
		i++
	}
	if !seen[0] || !seen[1] || !seen[2] {
		return none
	}
	return parts
}

// csv_schema_forms reads the schema against the header: the declared columns' forms, or the
// CXER1505 refusal of the first column outside the closed forms (csv.md §3.1).
fn csv_schema_forms(schema cx.Node, header []string) ([]CsvColForm, ?cx.Node) {
	mut forms := []CsvColForm{}
	keys, vals, ok := csv_map_entries(schema)
	if !ok {
		return forms, mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: a schema is a map of column names to their forms')
	}
	for i, k in keys {
		v := vals[i]
		mut f := CsvColForm{
			name: k
		}
		if v.is_map_node() {
			fkeys, fvals, _ := csv_map_entries(v)
			mut has_type := false
			mut fmts := []string{}
			mut has_fmts := false
			for j, fk in fkeys {
				fv := fvals[j]
				match fk {
					'type' {
						f.typ = csv_node_str(fv) or { '' }
						has_type = true
					}
					'missing' {
						if !fv.is_null() {
							return forms, csv_schema_refuse(k, 'missing is null or absent')
						}
						f.missing = true
					}
					'pattern' {
						p := csv_node_str(fv) or {
							return forms, csv_schema_refuse(k, 'a pattern is a string')
						}
						if !fv.is_scalar_node() || !fv.scalar_value().is_string() {
							return forms, csv_schema_refuse(k, 'a pattern is a string')
						}
						fused_pat_check(p) or {
							return forms, csv_schema_refuse(k, 'pattern "${p}" does not compile: ${err.msg()}')
						}
						f.pattern = p
					}
					'formats' {
						has_fmts = true
						if items := csv_seq_items(fv) {
							for it in items {
								fmts << csv_node_str(it) or {
									return forms, csv_schema_refuse(k, 'a format is a string')
								}
							}
						} else {
							fmts << csv_node_str(fv) or {
								return forms, csv_schema_refuse(k, 'formats is a sequence of strings')
							}
						}
					}
					else {
						return forms, csv_schema_refuse(k, 'unknown key "${fk}" — a column form has type, missing, pattern and formats')
					}
				}
			}
			if !has_type {
				return forms, csv_schema_refuse(k, 'a column form names its type')
			}
			if has_fmts {
				if f.typ != 'date' {
					return forms, csv_schema_refuse(k, 'formats is for a :date column')
				}
				if fmts.len == 0 {
					return forms, csv_schema_refuse(k, 'formats lists at least one pattern')
				}
				for fm in fmts {
					parts := csv_day_pattern(fm) or {
						return forms, csv_schema_refuse(k, 'format "${fm}" is not a day pattern of yyyy, MM or M, dd or d')
					}
					f.days << parts
				}
			}
		} else {
			f.typ = csv_node_str(v) or { '' }
		}
		if e := csv_schema_refusal([k], [f.typ]) {
			return forms, e
		}
		f.col = header.index(k)
		if f.col < 0 {
			return forms, csv_schema_refuse(k, 'the header does not name it')
		}
		forms << f
	}
	return forms, none
}

// csv_day_parts reads the `n` bytes at `p` under one day pattern: the year, month and day, or ok
// false when they do not fit it or name no real day.
fn csv_day_parts(p &u8, n int, parts []CsvDayPart) (int, int, int, bool) {
	mut y := 0
	mut m := 0
	mut d := 0
	mut i := 0
	for pt in parts {
		if pt.kind == 0 {
			if i >= n || unsafe { p[i] } != pt.lit {
				return 0, 0, 0, false
			}
			i++
			continue
		}
		want := if pt.kind == 1 { 4 } else { 2 }
		mut k := 0
		mut v := 0
		for k < want && i < n && unsafe { p[i] } >= `0` && unsafe { p[i] } <= `9` {
			v = v * 10 + int(unsafe { p[i] } - `0`)
			i++
			k++
		}
		if k == 0 || (pt.two && k != want) {
			return 0, 0, 0, false
		}
		match pt.kind {
			1 { y = v }
			2 { m = v }
			else { d = v }
		}
	}
	if i != n || m < 1 || m > 12 || d < 1 {
		return 0, 0, 0, false
	}
	dim := match m {
		2 { if (y % 4 == 0 && y % 100 != 0) || y % 400 == 0 { 29 } else { 28 } }
		4, 6, 9, 11 { 30 }
		else { 31 }
	}
	if d > dim {
		return 0, 0, 0, false
	}
	return y, m, d, true
}

// csv_day_read reads `s` under one day pattern into its ISO text, or none.
fn csv_day_read(s string, parts []CsvDayPart) ?string {
	y, m, d, ok := csv_day_parts(s.str, s.len, parts)
	if !ok {
		return none
	}
	return '${y:04d}-${m:02d}-${d:02d}'
}

// csv_day_iso_bytes writes the ISO text (10 bytes) of the `n` bytes at `p` read under the first of
// `days` that fits them into `out`; false when none does.
fn csv_day_iso_bytes(p &u8, n int, days [][]CsvDayPart, mut out []u8) bool {
	for parts in days {
		y, m, d, ok := csv_day_parts(p, n, parts)
		if !ok {
			continue
		}
		out[0] = u8(`0` + y / 1000)
		out[1] = u8(`0` + y / 100 % 10)
		out[2] = u8(`0` + y / 10 % 10)
		out[3] = u8(`0` + y % 10)
		out[4] = `-`
		out[5] = u8(`0` + m / 10)
		out[6] = u8(`0` + m % 10)
		out[7] = `-`
		out[8] = u8(`0` + d / 10)
		out[9] = u8(`0` + d % 10)
		return true
	}
	return false
}

// csv_int_field reads an optional sign and digits within the 64-bit range.
fn csv_int_field(s string) ?i64 {
	if !csv_is_int_literal(s) {
		return none
	}
	neg := s[0] == `-`
	start := if s[0] == `-` || s[0] == `+` { 1 } else { 0 }
	mut v := u64(0)
	for j in start .. s.len {
		dgt := u64(s[j] - `0`)
		if v > (u64(9223372036854775808) - dgt) / 10 {
			return none
		}
		v = v * 10 + dgt
	}
	if neg {
		return if v == u64(9223372036854775808) { i64(-9223372036854775807 - 1) } else { -i64(v) }
	}
	if v > u64(9223372036854775807) {
		return none
	}
	return i64(v)
}

// csv_schema_field checks and converts one declared field: its value, or '' and the reason it is
// outside the form.
fn csv_schema_field(f CsvColForm, raw string) (cx.Node, string) {
	if raw == '' {
		if f.missing {
			return cx.mk_null(), ''
		}
		if f.typ != 'string' {
			return cx.mk_null(), 'the field is empty and the column is not missing: null'
		}
	}
	if f.pattern != '' {
		hit := cx.re2_full_match_flags(f.pattern, cx.Re2Flags{}, raw) or { false }
		if !hit {
			return cx.mk_null(), 'does not match the pattern "${f.pattern}"'
		}
	}
	match f.typ {
		'int' {
			v := csv_int_field(raw) or { return cx.mk_null(), 'is not :int (a sign and digits within 64 bits)' }
			return csv_int(v), ''
		}
		'date' {
			if f.days.len == 0 {
				iso := csv_day_read(raw, csv_iso_day) or { return cx.mk_null(), 'is not :date (yyyy-MM-dd)' }
				return cx.mk_scalar(.date_type, cx.sv_string(iso)), ''
			}
			for parts in f.days {
				if iso := csv_day_read(raw, parts) {
					return cx.mk_scalar(.date_type, cx.sv_string(iso)), ''
				}
			}
			return cx.mk_null(), 'is not :date in any of its formats'
		}
		'decimal' {
			val, cerr := csv_coerce_cell(f.name, raw, [f.name], [f.typ])
			if cerr != '' {
				return cx.mk_null(), 'is not :decimal'
			}
			// held as its fixed point where it fits, as [cast … :decimal] holds it (cx-core-data#75),
			// so a row's decimal is the cast's value and a list of such rows keeps a decimal column
			if d := cx.cx_exact_fix_of_image(val.scalar_value().string_value()) {
				return cx.mk_decimal_fix(d), ''
			}
			return val, ''
		}
		else {
			val, cerr := csv_coerce_cell(f.name, raw, [f.name], [f.typ])
			if cerr != '' {
				return cx.mk_null(), 'is not :${f.typ}'
			}
			return val, ''
		}
	}
}

// csv_iso_day is yyyy-MM-dd as day parts.
const csv_iso_day = [CsvDayPart{
	kind: 1
	two:  true
}, CsvDayPart{
	lit: `-`
}, CsvDayPart{
	kind: 2
	two:  true
}, CsvDayPart{
	lit: `-`
}, CsvDayPart{
	kind: 3
	two:  true
}]

// csv_schema_rows_iter answers csv-rows-schema-iter: the header read, the schema checked against
// it, and the rows as a host pull source; or the CXER1500 / CXER1505 refusal.
fn csv_schema_rows_iter(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return none
	}
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	d := CsvDialect{}
	cells, perr, got := csv_rows_read_record(mut h, d)
	if perr != '' {
		return mk_err('cx-err:CXER1500', 'E_CSV_MALFORMED: row 1: ${perr}')
	}
	header := if got { cells.map(csv_node_str(it) or { '' }) } else { []string{} }
	_, serr := csv_schema_forms(args[1], header)
	if e := serr {
		return e
	}
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: .iter_host_pull
		source_args: [cx.mk_string(host_pull_csv_schema_rows), args[0], args[1],
			csv_seq(header.map(csv_str(it)))]
		trim:        true
		single_use:  true
	})
}

// csv_schema_rows_pull is rows-with-schema's pull hook: the next record off the handle as its
// checked row, the row outside the shape as the walk's last item, or none at the end.
fn csv_schema_rows_pull(mut src cx.IteratorNode) ?cx.Node {
	if src.source_args.len > 4 {
		return none // the walk ended at its last item
	}
	if refusal := cap_guard('read', 'csv-rows-schema-iter') {
		src.source_args << cx.mk_null()
		return refusal
	}
	mut h, errn, ok := io_get_open(src.source_args[1])
	if !ok {
		src.source_args << cx.mk_null()
		return errn
	}
	walk := voidptr(&src)
	mut w := h.csv_schema
	if src.consumed == 0 || w == unsafe { nil } || w.walk != walk {
		header := (csv_seq_items(src.source_args[3]) or { []cx.Node{} }).map(csv_node_str(it) or { '' })
		forms, serr := csv_schema_forms(src.source_args[2], header)
		if e := serr {
			src.source_args << cx.mk_null()
			return e
		}
		mut fi := []int{len: header.len, init: -1}
		for i, f in forms {
			fi[f.col] = i
		}
		w = &CsvSchemaWalk{
			walk:   walk
			ncols:  header.len
			forms:  forms
			form_i: fi
		}
		if sh := cx.mk_map_shape_strings(header) {
			w.shape = sh
		}
		h.csv_schema = w
	}
	src.consumed++
	// the header is row 1; a typed walk ([$csv:rows HANDLE {types: …}]) numbers its data rows from 1
	row_no := if scalar_text_of(src.source_args[0]) == host_pull_csv_typed_rows { src.consumed } else { src.consumed + 1 }
	cells, perr, got := csv_rows_read_record(mut h, CsvDialect{})
	if !got {
		return none
	}
	if perr != '' {
		src.source_args << cx.mk_null()
		return mk_err('cx-err:CXER1500', 'E_CSV_MALFORMED: row ${row_no}: ${perr}')
	}
	if cells.len != w.ncols {
		src.source_args << cx.mk_null()
		return mk_err('cx-err:CXER1503', 'E_CSV_FIELD_COUNT_MISMATCH: row ${row_no}: row has ${cells.len} fields, header has ${w.ncols}')
	}
	mut vals := []cx.Node{cap: cells.len}
	for ci, c in cells {
		fx := w.form_i[ci]
		if fx < 0 {
			vals << c
			continue
		}
		f := w.forms[fx]
		raw := csv_node_str(c) or { '' }
		v, why := csv_schema_field(f, raw)
		if why != '' {
			src.source_args << cx.mk_null()
			return mk_err('cx-err:CXER1504', 'E_CSV_COERCION_FAILED: row ${row_no}: column "${f.name}": "${raw}" ${why}')
		}
		vals << v
	}
	if isnil(w.shape) {
		header := (csv_seq_items(src.source_args[3]) or { []cx.Node{} }).map(csv_node_str(it) or { '' })
		return csv_map(header, vals)
	}
	return cx.mk_shaped_map(w.shape, vals)
}

// ── cx pivots typed loading (cx-core-code#253; csv.md §3.1 rows) ─────────────────────────────
//
//   csv-rows-typed-iter $handle {types: T} → the rows as a host pull source
//                                            (host_pull_csv_typed_rows), or the CXER1505 refusal
//
// [$csv:rows HANDLE {types: T}] is rows-with-schema's walk under the schema T makes: each typed
// column {type: X, missing: null} (an empty cell is null), a :text column left as text, and every
// row numbered as a data row (the first row after the header is row 1). T is a map of column to
// type, a list of types in header order, or :infer — the file read once to its end, each column
// given the narrowest of int, decimal and text that holds every non-empty cell (never float), and
// the handle put back at the first row after the header.

// csv_typed_schema builds the schema node of `cols` / `types`: a typed column's form
// {type: X, missing: null}; a :text (:string) column is left out (it stays text).
fn csv_typed_schema(cols []string, types []string) cx.Node {
	mut keys := []string{}
	mut vals := []cx.Node{}
	for i, c in cols {
		if types[i] == 'string' {
			continue
		}
		keys << c
		vals << csv_map(['type', 'missing'], [csv_str(types[i]), cx.mk_null()])
	}
	return csv_map(keys, vals)
}

// csv_typed_name reads one types entry: a type name (an atom or a string), :text read as :string;
// '' for a value that is not a type name.
fn csv_typed_name(v cx.Node) string {
	if !v.is_scalar_node() {
		return ''
	}
	t := csv_node_str(v) or { return '' }
	return if t == 'text' { 'string' } else { t }
}

// csv_infer_kind narrows a column's kind (0 int, 1 decimal, 2 text) by one non-empty cell.
fn csv_infer_kind(kind int, raw string) int {
	if kind == 0 {
		if _ := csv_int_field(raw) {
			return 0
		}
	}
	if kind <= 1 {
		_, why := csv_schema_field(CsvColForm{
			name: ''
			typ:  'decimal'
		}, raw)
		if why == '' {
			return 1
		}
	}
	return 2
}

// csv_typed_rows_iter answers csv-rows-typed-iter.
fn csv_typed_rows_iter(args []cx.Node) ?cx.Node {
	if args.len < 2 {
		return none
	}
	okeys, ovals, is_map := csv_map_entries(args[1])
	if !is_map {
		return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: rows options are a map {types: …}')
	}
	mut tv := cx.Node{}
	mut has_types := false
	for i, k in okeys {
		if k != 'types' {
			return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: unknown rows option "${k}" — the option is types')
		}
		tv = ovals[i]
		has_types = true
	}
	if !has_types {
		return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: rows options are a map {types: …}')
	}
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	d := CsvDialect{}
	cells, perr, got := csv_rows_read_record(mut h, d)
	if perr != '' {
		return mk_err('cx-err:CXER1500', 'E_CSV_MALFORMED: row 1: ${perr}')
	}
	header := if got { cells.map(csv_node_str(it) or { '' }) } else { []string{} }
	mut cols := []string{}
	mut types := []string{}
	if tv.is_map_node() {
		tkeys, tvals, _ := csv_map_entries(tv)
		for i, k in tkeys {
			cols << k
			types << csv_typed_name(tvals[i])
		}
	} else if items := csv_seq_items(tv) {
		if items.len > header.len {
			return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: types lists ${items.len} types, the header names ${header.len} columns')
		}
		for i, it in items {
			cols << header[i]
			types << csv_typed_name(it)
		}
	} else if tv.is_scalar_node() && (csv_node_str(tv) or { '' }) == 'infer' {
		// read the file once: each column's narrowest kind over its non-empty cells
		if h.is_std || h.child_fd >= 0 {
			return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: types: :infer reads the file twice — a stream cannot be read again')
		}
		fpos := h.file.tell() or {
			return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: types: :infer reads the file twice — the handle has no position')
		}
		start := i64(fpos) - i64(io_peek_avail(h))
		mut kinds := []int{len: header.len}
		mut seen := []bool{len: header.len}
		for {
			row, rerr, more := csv_rows_read_record(mut h, d)
			if !more || rerr != '' || row.len != header.len {
				break // the walk names a malformed or short record when it reaches it
			}
			for ci, c in row {
				raw := csv_node_str(c) or { '' }
				if raw == '' || kinds[ci] == 2 {
					continue
				}
				seen[ci] = true
				kinds[ci] = csv_infer_kind(kinds[ci], raw)
			}
		}
		h.peeked = []u8{}
		h.peek_pos = 0
		h.file.seek(start, .start) or {
			return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: types: :infer reads the file twice — the handle cannot seek back')
		}
		for ci, nm in header {
			cols << nm
			types << if !seen[ci] { 'string' } else { ['int', 'decimal', 'string'][kinds[ci]] }
		}
	} else {
		return mk_err('cx-err:CXER1505', 'E_CSV_SCHEMA_INVALID: types is a map of column to type, a list of types in header order, or :infer')
	}
	if e := csv_schema_refusal(cols, types) {
		return e
	}
	schema := csv_typed_schema(cols, types)
	_, serr := csv_schema_forms(schema, header)
	if e := serr {
		return e
	}
	return cx.mk_iterator_node(cx.IteratorNode{
		source_kind: .iter_host_pull
		source_args: [cx.mk_string(host_pull_csv_typed_rows), args[0], schema,
			csv_seq(header.map(csv_str(it)))]
		trim:        true
		single_use:  true
	})
}
