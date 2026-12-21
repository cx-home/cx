module code

import cx

// cx-stdlib/csv `rows` / `rows-with-dialect` (csv.md §3.1, cx-core-code#95):
// a CSV file read one RECORD at a time off an io handle, so a program streams
// a file of any size through [?for] or [?reduce] (cx-core-code#91) holding one
// row. Both read the handle, so both are `read` effects (cap-gated here, as
// io's read-line is, and listed in capability_gated_prims). The `-d
// cx_no_pack_io` twin answers a refusal: with io compiled out no handle exists.
//
//   csv-rows-header $handle $dialect → the header record's fields, or () when
//                                      the file has no record at all
//   csv-rows-step $handle $dialect $header $n → () at the end, else the
//                                      [$unfold] pair [row, n+1]
//
// A record is one line, or several when a quoted field holds a line break:
// lines are read until the record's quotes close. Blank lines are skipped per
// the dialect's skip-empty-lines. A record that is malformed (CXER1500) or has
// a field count unlike the header's (CXER1503) is that row's item — an
// [err] — and the walk goes on past it only if the consumer does.

// csv_rows_read_record reads the next non-blank record off the handle and
// tokenizes it. Answers the record's cells as string nodes (every caller made
// the row's nodes of them: cx-private#1935 builds them in the split), the parse
// error text ('' when none), and false at the end of the file.
fn csv_rows_read_record(mut h IoHandle, d CsvDialect) ([]cx.Node, string, bool) {
	cells, _, perr, got := csv_rows_read_record_shaped(mut h, d, unsafe { nil })
	return cells, perr, got
}

// csv_rows_read_record_shaped is csv_rows_read_record for a walk whose rows are
// maps of one header `shape` (nil for none): a quote-free line of exactly the
// shape's field count comes back as its record already built — the second
// answer, a map node, with no cells (cx-core-code#242, csv_rows_record: the
// map and its values one allocation, the cells' bytes one more); every other
// record comes back as cells and a null second answer, as csv_rows_read_record
// answers it.
fn csv_rows_read_record_shaped(mut h IoHandle, d CsvDialect, shape &cx.MapShape) ([]cx.Node, cx.Node, string, bool) {
	quote := d.quote_char[0]
	for {
		first, g0 := io_read_line(mut h)
		if !g0 {
			return []cx.Node{}, cx.mk_null(), '', false
		}
		mut rows := [][]string{}
		mut errs := []CsvParseError{}
		// cx-private#1935: the split refuses a line holding the quote byte in the
		// same scan that counts its delimiters, so a plain line is read once, not
		// once more by an index of its quote
		mut ln := first.len
		if ln > 0 && first[ln - 1] == `\r` {
			ln--
		}
		if n := csv_rows_count_plain(first, ln, d, quote) {
			if !isnil(shape) && n == shape.keys.len {
				return []cx.Node{}, csv_rows_record(first, ln, d, shape), '', true
			}
			cells := csv_rows_split_counted(first, ln, d, n)
			if d.skip_empty_lines && cells.len == 1 && csv_rows_blank(first, ln, d.trim_whitespace) {
				continue
			}
			return cells, cx.mk_null(), '', true
		}
		if first.index(quote) < 0 {
			// cx-private#1869: a line without the quote byte is one whole
			// record (only an open quote carries a record past its line), so
			// it is tokenized once — not once to find the record's end and
			// again for its cells.
			rows, errs = csv_tokenize(unsafe { tos(first.data, ln) }, d)
		} else {
			mut text := first.clone()
			mut done := false
			for {
				rows, errs = csv_tokenize(text.bytestr(), d)
				if errs.len == 0 {
					done = true
					break
				}
				line, g := io_read_line(mut h)
				if !g {
					break
				}
				text << `\n`
				text << line
			}
			// the record's text without a trailing CR; the tokenize that found
			// its end stands for it unless the CR goes
			if !done || (text.len > 0 && text[text.len - 1] == `\r`) {
				mut st := text.bytestr()
				if st.ends_with('\r') {
					st = st[..st.len - 1]
				}
				rows, errs = csv_tokenize(st, d)
			}
		}
		if errs.len > 0 {
			return []cx.Node{}, cx.mk_null(), errs[0].message, true
		}
		if rows.len == 0 {
			// a blank line the dialect skips
			continue
		}
		return rows[0].map(csv_str(it)), cx.mk_null(), '', true
	}
	return []cx.Node{}, cx.mk_null(), '', false
}

// csv_rows_split_plain is the record of one quote-free line read straight off
// its bytes (cx-private#1869): the cells between delimiters, trimmed as
// csv_finish_field trims an unquoted field — no row list, no error list, no
// field buffer. none (csv_tokenize reads it) for an empty line, a line with a
// CR inside it (the tokenizer ends a record there) or one opening with the
// BOM's first byte (the tokenizer strips the BOM). cx-private#1935: also none
// for a line holding the quote byte (found in the scan that counts the
// delimiters), and the cells come back as the row's string nodes — every
// caller built them from the strings, one more array and one more pass a
// record.
fn csv_rows_split_plain(line []u8, ln int, d CsvDialect, quote u8) ?[]cx.Node {
	n := csv_rows_count_plain(line, ln, d, quote)?
	return csv_rows_split_counted(line, ln, d, n)
}

// csv_rows_count_plain is the number of cells of a line csv_rows_split_plain
// reads, or none for a line it refuses (see there). The line's bytes are read
// through a pointer: the scan stays inside ln.
fn csv_rows_count_plain(line []u8, ln int, d CsvDialect, quote u8) ?int {
	delim := d.delimiter[0]
	if ln == 0 || line[0] == 0xEF || quote == delim {
		return none
	}
	lp := unsafe { &u8(line.data) }
	mut n := 1
	for j in 0 .. ln {
		c := unsafe { lp[j] }
		if c == delim {
			n++
		} else if c == `\r` || c == quote {
			return none
		}
	}
	return n
}

// csv_rows_split_counted is the n cells of a line csv_rows_count_plain counted.
// The cells' bytes share ONE allocation (cx-private#1925): the line's bytes
// less its delimiters, each cell NUL-terminated where a C reader expects it,
// laid end to end; a record of eight cells was eight clones before.
fn csv_rows_split_counted(line []u8, ln int, d CsvDialect, n int) []cx.Node {
	mut cells := []cx.Node{len: n}
	// ln bytes - (n - 1) delimiters + n NULs = ln + 1
	csv_rows_fill(line, ln, d, unsafe { &cx.Node(cells.data) }, unsafe { malloc_noscan(ln + 1) })
	return cells
}

// csv_rows_record is a header walk's row of a line csv_rows_count_plain counted
// at exactly the header's field count (cx-core-code#242): the shaped map of
// `shape` with its values in the map's own allocation (cx.mk_shaped_map_block)
// — the map and its values one block where they were two — written straight
// off the line's bytes into the cells' one allocation of them.
fn csv_rows_record(line []u8, ln int, d CsvDialect, shape &cx.MapShape) cx.Node {
	m := cx.mk_shaped_map_block(shape)
	csv_rows_fill(line, ln, d, m.block_vals(), unsafe { malloc_noscan(ln + 1) })
	return cx.mk_shaped_map_node(m)
}

// csv_rows_fill writes a counted line's cells: the k-th cell's string node to
// vals[k], its bytes (NUL after each) end to end from p, which holds ln + 1.
fn csv_rows_fill(line []u8, ln int, d CsvDialect, vals &cx.Node, p &u8) {
	delim := d.delimiter[0]
	lp := unsafe { &u8(line.data) }
	mut k := 0
	mut a := 0
	mut w := 0
	trim := d.trim_whitespace
	for j in 0 .. ln + 1 {
		if j == ln || unsafe { lp[j] } == delim {
			// cx-private#1935: the cell is trimmed on the line's bytes, as
			// trim_space trims it (` `, `\n`, `\t`, `\v`, `\f`, `\r`), before
			// it is copied — trim_space on the copied cell cloned every cell
			// it left whole (V's substr clones a full-length slice)
			mut lo := a
			mut hi := j
			if trim {
				for lo < hi && csv_rows_is_space(unsafe { lp[lo] }) {
					lo++
				}
				for hi > lo && csv_rows_is_space(unsafe { lp[hi - 1] }) {
					hi--
				}
			}
			l := hi - lo
			unsafe {
				vmemcpy(p + w, lp + lo, l)
				p[w + l] = 0
				// a call, not an expression: V clones a string stored from any
				// other form (gen/c infix.v needs_clone), which undid the one
				// allocation
				vals[k] = csv_rows_cell(p, w, l)
			}
			k++
			w += l + 1
			a = j + 1
		}
	}
}

// csv_rows_cell is the string node of the cell of l bytes at p + w (NUL after
// it), sharing the record's one allocation.
@[inline]
fn csv_rows_cell(p &u8, w int, l int) cx.Node {
	return csv_str(unsafe { tos(p + w, l) })
}

// csv_rows_blank answers whether a one-cell plain line is the empty cell the
// dialect's skip-empty-lines skips: all whitespace when cells are trimmed.
fn csv_rows_blank(line []u8, ln int, trim bool) bool {
	if !trim {
		return ln == 0
	}
	for j in 0 .. ln {
		if !csv_rows_is_space(line[j]) {
			return false
		}
	}
	return true
}

// csv_rows_is_space is trim_space's cutset as one byte test.
@[inline]
fn csv_rows_is_space(c u8) bool {
	return c == ` ` || c == `\n` || c == `\t` || c == `\v` || c == `\f` || c == `\r`
}

fn csv_rows_builtin(name string, args []cx.Node) ?cx.Node {
	if name != 'csv-rows-header' && name != 'csv-rows-step' && name != 'csv-rows-iter'
		&& name != 'csv-rows-schema-iter' && name != 'csv-rows-typed-iter' {
		return none
	}
	if d := cap_guard('read', name) {
		return d
	}
	if name == 'csv-rows-schema-iter' {
		return csv_schema_rows_iter(args)
	}
	if name == 'csv-rows-typed-iter' {
		return csv_typed_rows_iter(args)
	}
	if args.len < 2 {
		return none
	}
	mut h, errn, ok := io_get_open(args[0])
	if !ok {
		return errn
	}
	d, derr := csv_resolve_dialect(args[1])
	if e := derr {
		return e
	}
	if name == 'csv-rows-iter' {
		// cx-core-code#131: the rows as a host pull source (iter_pull.v,
		// host_pull_csv_rows) — bounded by the file it reads, so the
		// generator budget never watches it (EV-BUDGET: a host pull source is
		// statically finite, as io:line-iter is); single-use, trimmed as read.
		if args.len < 3 {
			return none
		}
		// cx-private#1925: the header travels as a shape-shared map of its
		// names (each bound to its own name) — the pull reads the names off it
		// and makes every row a map of that one shape
		mut hdr := args[2]
		if d.header {
			names := (csv_seq_items(args[2]) or { []cx.Node{} }).map(csv_node_str(it) or { '' })
			if sh := cx.mk_map_shape_strings(names) {
				hdr = cx.mk_shaped_map(sh, names.map(csv_str(it)))
			}
		}
		return cx.mk_iterator_node(cx.IteratorNode{
			source_kind: .iter_host_pull
			source_args: [cx.mk_string(host_pull_csv_rows), args[0], args[1], hdr]
			trim:        true
			single_use:  true
		})
	}
	if name == 'csv-rows-header' {
		if !d.header {
			// a headerless dialect: every record is a row
			return csv_seq([]cx.Node{})
		}
		cells, perr, got := csv_rows_read_record(mut h, d)
		if !got {
			return csv_seq([]cx.Node{})
		}
		if perr != '' {
			return mk_err('cx-err:CXER1500', 'E_CSV_MALFORMED: row 1: ${perr}')
		}
		return csv_seq(cells)
	}
	// csv-rows-step
	if args.len < 4 {
		return none
	}
	header := (csv_seq_items(args[2]) or { []cx.Node{} }).map(csv_node_str(it) or { '' })
	n := (scalar_int(args[3]) or { i64(0) }) + 1
	// the row's ordinal as parse reports it: the header is row 1
	row_no := if d.header { n + 1 } else { n }
	next := csv_int(n)
	cells, perr, got := csv_rows_read_record(mut h, d)
	if !got {
		return csv_seq([]cx.Node{})
	}
	if perr != '' {
		return csv_arr([mk_err('cx-err:CXER1500', 'E_CSV_MALFORMED: row ${row_no}: ${perr}'), next])
	}
	if !d.header {
		return csv_arr([csv_arr(cells), next])
	}
	if cells.len != header.len {
		return csv_arr([
			mk_err('cx-err:CXER1503', 'E_CSV_FIELD_COUNT_MISMATCH: row ${row_no}: row has ${cells.len} fields, header has ${header.len}'),
			next,
		])
	}
	return csv_arr([csv_map(header, cells), next])
}

// CsvRowsCache — one csv:rows walk's dialect and header, kept on the handle it
// reads (IoHandle.csv_rows, cx-private#1869). `walk` is the walk's iterator; a
// walk's first pull always resolves afresh, so a later walk on the same handle
// (even one allocated where a collected walk was) never reads another's cache.
@[heap]
struct CsvRowsCache {
	walk   voidptr
	d      CsvDialect
	header []string
}

// csv_rows_pull is csv:rows' pull hook (cx-core-code#131): the next record off
// the handle as the row csv-rows-step answers — a map under a header dialect,
// an array without one, the CXER1500 / CXER1503 err as that row's item — or
// none at the end of the file. The row's ordinal is the source's own cursor
// (`consumed`). A handle closed under the walk answers its err as an item and
// then the end.
fn csv_rows_pull(mut src cx.IteratorNode) ?cx.Node {
	if src.source_args.len > 4 {
		return none // the closed-handle err was the last item
	}
	// a `read` effect charged at each pull, as csv-rows-step was (csv.md §3.1)
	if refusal := cap_guard('read', 'csv-rows-iter') {
		src.source_args << cx.mk_null()
		return refusal
	}
	mut h, errn, ok := io_get_open(src.source_args[1])
	if !ok {
		src.source_args << cx.mk_null()
		return errn
	}
	walk := voidptr(&src)
	mut c := h.csv_rows
	if src.consumed == 0 || c == unsafe { nil } || c.walk != walk {
		d0, derr := csv_resolve_dialect(src.source_args[2])
		if e := derr {
			src.source_args << cx.mk_null()
			return e
		}
		hdr := if d0.header && !src.source_args[3].map_is_shaped() {
			(csv_seq_items(src.source_args[3]) or { []cx.Node{} }).map(csv_node_str(it) or { '' })
		} else {
			[]string{}
		}
		c = &CsvRowsCache{
			walk:   walk
			d:      d0
			header: hdr
		}
		h.csv_rows = c
	}
	d := c.d
	src.consumed++
	n := src.consumed
	row_no := if d.header { n + 1 } else { n }
	hn := src.source_args[3]
	// the header's shape (csv-rows-iter): a plain line of its field count is
	// read straight into its record (cx-core-code#242)
	shape := if d.header && hn.map_is_shaped() { hn.map_shape_or_nil() } else { unsafe { &cx.MapShape(nil) } }
	cells, rec, perr, got := csv_rows_read_record_shaped(mut h, d, shape)
	if !got {
		return none
	}
	if perr != '' {
		return mk_err('cx-err:CXER1500', 'E_CSV_MALFORMED: row ${row_no}: ${perr}')
	}
	if rec.nkind == .map_node {
		return rec
	}
	if !d.header {
		return csv_arr(cells)
	}
	if hn.map_is_shaped() {
		// the header's shape (csv-rows-iter): one shared key vector per walk
		if cells.len != hn.map_len() {
			return mk_err('cx-err:CXER1503', 'E_CSV_FIELD_COUNT_MISMATCH: row ${row_no}: row has ${cells.len} fields, header has ${hn.map_len()}')
		}
		return cx.mk_shaped_map(hn.map_shape_or_nil(), cells)
	}
	header := c.header
	if cells.len != header.len {
		return mk_err('cx-err:CXER1503', 'E_CSV_FIELD_COUNT_MISMATCH: row ${row_no}: row has ${cells.len} fields, header has ${header.len}')
	}
	return csv_map(header, cells)
}
