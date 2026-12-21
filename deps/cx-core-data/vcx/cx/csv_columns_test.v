module cx

// csv_columns_test.v: the plain CSV reader (csv_columns.v, cx-core-data#77) answers the records
// a row-at-a-time read makes, on one thread and on many, with dropped columns, blank lines, bad
// rows in place and the lines it leaves to the record reader.

fn csv_t_shape(names []string) &MapShape {
	return mk_map_shape_strings(names) or { panic('no shape') }
}

fn csv_t_bad(row int, got int, want int) Node {
	return mk_string('bad row ${row}: ${got} of ${want}')
}

fn csv_t_same(a Node, b Node) {
	assert a.nkind == b.nkind
	assert a.str() == b.str()
	ca := cx_node_canonical(a) or { panic(err.msg()) }
	cb := cx_node_canonical(b) or { panic(err.msg()) }
	assert ca == cb
}

// csv_t_expect is the list a row-at-a-time read makes of `text`'s lines (no quotes, LF, an
// optional CR at a line's end).
fn csv_t_expect(text string, names []string, keep []bool, trim bool, row0 int) []Node {
	sh := csv_t_shape(names.filter(keep.len == 0 || keep[names.index(it)]))
	mut out := []Node{}
	mut row := row0
	mut lines := text.split('\n')
	if text.ends_with('\n') {
		lines.delete_last()
	}
	for l0 in lines {
		l := l0.trim_right('\r')
		if l == '' {
			continue
		}
		cells := l.split(',')
		if cells.len == 1 && trim && cells[0].trim_space() == '' {
			continue
		}
		row++
		if cells.len != names.len {
			out << csv_t_bad(row, cells.len, names.len)
			continue
		}
		mut vals := []Node{}
		for j, c in cells {
			if keep.len == 0 || keep[j] {
				vals << mk_string(if trim { c.trim_space() } else { c })
			}
		}
		out << mk_shaped_map(sh, vals)
	}
	return out
}

fn csv_t_check(text string, names []string, o CsvPlainOpts) {
	kept := names.filter(o.keep.len == 0 || o.keep[names.index(it)])
	sh := csv_t_shape(kept)
	r := csv_plain_read(text.str, text.len, sh, names.len, o, 1, csv_t_bad)
	assert !r.fallback
	want := csv_t_expect(text, names, o.keep, o.trim, 1)
	assert r.list.len() == want.len
	assert r.records == want.len
	// every record of a small text; of a large one, every 61st and every bad row
	for i, w in want {
		if want.len < 5000 || i % 61 == 0 || w.nkind != .map_node || i == want.len - 1 {
			csv_t_same(r.list.record(i), w)
		}
	}
}

fn csv_t_text(n int) string {
	mut sb := []string{cap: n}
	for i in 0 .. n {
		if i % 1000 == 17 {
			sb << '' // a blank line
		}
		if i % 50000 == 3 {
			sb << 'short,${i}' // a bad row
		} else {
			sb << 'id${i % 100:03},${i % 7},v${i},${i % 13}.5\r'
		}
	}
	return sb.join('\n') + '\n'
}

fn test_plain_text_reads_as_its_rows_on_one_thread() {
	csv_t_check('a,b\nc,d\n\ne,f', ['x', 'y'], CsvPlainOpts{})
	csv_t_check(csv_t_text(3000), ['id', 'k', 'v', 'f'], CsvPlainOpts{})
}

fn test_plain_text_reads_as_its_rows_on_many_threads() {
	text := csv_t_text(150000)
	for t in [2, 3, 8] {
		csv_t_check(text, ['id', 'k', 'v', 'f'], CsvPlainOpts{
			threads: t
		})
	}
}

fn test_dropped_columns_and_trimmed_cells() {
	text := csv_t_text(150000).replace(',', ' , ')
	csv_t_check(text, ['id', 'k', 'v', 'f'], CsvPlainOpts{
		threads: 4
		trim:    true
		keep:    [true, false, false, true]
	})
}

fn test_a_line_that_is_not_plain_is_left_to_the_record_reader() {
	for text in ['a,b\n"c""q",d\n', 'a,b\n"c\nx",d\n', 'a,b\n"c\\x",d\n', 'a,b\n"c"x,d\n', 'a,b\nc"x,d\n',
		'a,b\n"c,d\n', 'a,b\nc\rx,d\n', 'a,b\n\xefc,d\n'] {
		r := csv_plain_read(text.str, text.len, csv_t_shape(['x', 'y']), 2, CsvPlainOpts{}, 1,
			csv_t_bad)
		assert r.fallback
	}
	// an empty line the dialect keeps is the record reader's too
	r := csv_plain_read(c'a,b\n\nc,d\n', 9, csv_t_shape(['x', 'y']), 2, CsvPlainOpts{
		skip_empty: false
	}, 1, csv_t_bad)
	assert r.fallback
}

// A field that opens with the quote and closes before its delimiter or line end — no doubled
// quote, no escape, no line break inside — is read as csv:rows' record reader reads it
// (csv_tokenize, RFC 4180 §2): its bytes between the quotes, the delimiter inside them literal,
// never trimmed; a dropped quoted column is skipped. TPC-H's comment columns are such fields
// (https://github.com/cx-home/cx-private/issues/2047: every TPC-H load was left to the record
// reader for them, so the columnar pass never loaded a TPC-H table).
fn test_a_quoted_field_reads_as_the_record_reader_reads_it() {
	names := ['k', 'c', 'v']
	text := 'a," x, y ",1\nb,"",2\n"c q",plain,3\n d ," z ",4\n'
	for trim in [false, true] {
		r := csv_plain_read(text.str, text.len, csv_t_shape(names), 3, CsvPlainOpts{
			trim: trim
		}, 1, csv_t_bad)
		assert !r.fallback, 'trim ${trim}'
		assert r.records == 4
		d := if trim { 'd' } else { ' d ' }
		want := [['a', ' x, y ', '1'], ['b', '', '2'], ['c q', 'plain', '3'],
			[d, ' z ', '4']]
		for i, w in want {
			got := r.list.record(i)
			for j, nm in names {
				gv := got.map_get(nm) or { panic('no ${nm}') }
				assert gv.string_value() == w[j], 'row ${i} ${nm}: ${gv.string_value()} vs ${w[j]} (trim ${trim})'
			}
		}
	}
	// the quoted column dropped: the others are read past it
	r := csv_plain_read(text.str, text.len, csv_t_shape(['k', 'v']), 3, CsvPlainOpts{
		keep: [true, false, true]
	}, 1, csv_t_bad)
	assert !r.fallback
	assert r.records == 4
	assert (r.list.record(2).map_get('k') or { panic('k') }).string_value() == 'c q'
	assert (r.list.record(0).map_get('v') or { panic('v') }).string_value() == '1'
	// the cells' places: inside the quotes
	mut cells := CsvCells{}
	cr := csv_plain_cells(mut cells, text.str, 0, text.len, 3, 3, CsvPlainOpts{})
	assert !cr.fallback && cr.records == 4
	x, y := cells.cell(0, 1)
	assert text[x..y] == ' x, y '
	// a one-field line that is quoted: left to the record reader (csv:rows drops an empty one
	// under skip-empty-lines)
	q := '""\nb\n'
	mut c1 := CsvCells{}
	r1 := csv_plain_cells(mut c1, q.str, 0, q.len, 1, 1, CsvPlainOpts{
		trim: true
	})
	assert r1.fallback
}

// A reader's pass keeps one builder for its range (columnar.md §4.6): each piece read into it is
// the records csv_plain_range answers for that piece, through pieces() (the open chunk's columns
// unsealed), and drain() keeps the open columns' list-wide dictionary for the next piece.
fn test_a_builder_kept_across_pieces_reads_each_piece_as_its_own_list() {
	names := ['k', 'v']
	sh := csv_t_shape(names)
	mut b := new_record_list_builder()
	mut offs := []int{}
	mut dict0 := unsafe { &Column(nil) }
	for piece in ['k,v\na,1\nb,2\na,3\n', 'k,v\nc,4\na,5\n', 'k,v\nb,6\n'] {
		text := piece.all_after_first('\n')
		b.drain(16)
		offs.clear()
		r := csv_plain_range_into(mut b, mut offs, text.str, 0, text.len, sh, 2, CsvPlainOpts{
			offsets: true
		}, 1, csv_t_bad)
		assert !r.fallback && !r.redo && r.list == unsafe { nil }
		want := csv_plain_range(text.str, 0, text.len, sh, 2, CsvPlainOpts{ offsets: true },
			1, csv_t_bad)
		assert r.records == want.records
		assert offs == want.offs
		chunks := b.pieces() or { panic('a piece of records answered none') }
		mut got := []Node{}
		for ch in chunks {
			for i in 0 .. ch.rows {
				got << ch.record(i)
			}
		}
		exp := want.list.records()
		assert got.len == exp.len
		for i, g in got {
			csv_t_same(g, exp[i])
		}
		// the open chunk's k column carries the range's dictionary from piece to piece
		kc := chunks.last().col(0)
		assert kc.kind() == .dict
		d := kc.dictionary() or { panic('no dictionary') }
		if isnil(dict0) {
			dict0 = d
		}
		assert voidptr(d) == voidptr(dict0)
	}
	// a, b and c, each entered once across the three pieces
	assert dict0.len() == 3
	// a dictionary past the bound is not carried: the column reads plain strings from the next
	// piece on
	b.drain(2)
	mut offs2 := []int{}
	text2 := 'd,7\n'
	csv_plain_range_into(mut b, mut offs2, text2.str, 0, text2.len, sh, 2, CsvPlainOpts{}, 1,
		csv_t_bad)
	ch2 := (b.pieces() or { panic('none') }).last()
	assert ch2.col(0).kind() == .utf8
	assert ch2.col(0).text_at(0) == 'd'
	csv_t_same(ch2.record(0), mk_shaped_map(sh, [mk_string('d'), mk_string('7')]))
	// an item that is not a record leaves the pieces to the caller's record reader
	b.drain(16)
	b.push_item(mk_string('not a record'))
	if _ := b.pieces() {
		assert false, 'a non-record item must answer none'
	}
}

// A load that parses a field reads its cells where they lie (columnar.md §4.4): csv_plain_cells
// places, row for row, the cells of the records csv_plain_range makes of the same text (blank
// lines skipped, cells trimmed, dropped columns skipped, a CR before a line's end left out), and
// stops where that reader stops: a line that is not plain (fallback) and a bad row, whose item
// only the builder makes (redo).
fn test_the_cells_of_a_range_are_the_cells_of_its_records() {
	names := ['id', 'k', 'v', 'f']
	for o in [CsvPlainOpts{}, CsvPlainOpts{
		trim: true
		keep: [true, false, false, true]
	}] {
		mut text := csv_t_text(49000).replace('short,3\n', '') // its one bad row left out
		if o.trim {
			text = text.replace(',', ' , ')
		}
		kept := names.filter(o.keep.len == 0 || o.keep[names.index(it)])
		sh := csv_t_shape(kept)
		want := csv_plain_range(text.str, 0, text.len, sh, names.len, o, 1, csv_t_bad)
		assert !want.fallback && !want.redo
		mut c := CsvCells{}
		// twice: the cells' buffer serves the next range with nothing of the last one left
		for _ in 0 .. 2 {
			r := csv_plain_cells(mut c, text.str, 0, text.len, names.len, kept.len, o)
			assert !r.fallback && !r.redo
			assert r.records == want.records
			assert c.rows() == want.list.len()
			for i in 0 .. c.rows() {
				rec := want.list.record(i)
				for j in 0 .. kept.len {
					x, y := c.cell(i, j)
					got := unsafe { tos(text.str + x, y - x) }
					assert got == rec.map_entry_at(j).value.string_value(), 'row ${i} cell ${j}'
				}
			}
		}
	}
	mut c := CsvCells{}
	for text in ['a,b\n"c""q",d\n', 'a,b\n"c\nx",d\n', 'a,b\n"c\\x",d\n', 'a,b\n"c"x,d\n', 'a,b\nc"x,d\n',
		'a,b\n"c,d\n', 'a,b\nc\rx,d\n', 'a,b\n\xefc,d\n'] {
		r := csv_plain_cells(mut c, text.str, 0, text.len, 2, 2, CsvPlainOpts{})
		assert r.fallback
	}
	bad := 'a,b\nc\nd,e\n'
	r := csv_plain_cells(mut c, bad.str, 0, bad.len, 2, 2, CsvPlainOpts{})
	assert r.redo && !r.fallback && r.records == 1 && c.rows() == 1
	x, y := c.cell(0, 1)
	assert unsafe { tos(bad.str + x, y - x) } == 'b'
}
