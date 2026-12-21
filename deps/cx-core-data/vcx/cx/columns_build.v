module cx

// columns_build.v — columns a kernel writes whole, with no node per value (cx-core-code#162;
// design spec/02-working/columnar.md §5.3, §5.4): a typed column over values the kernel computed
// (a group's sum, its mean, its count), and a column gathered from a list's field at given rows
// (a group's key at its first row, a join's fields at the matching rows). Each is a sealed column
// a chunk reads like any other: chunk_over puts them under a record shape, list_of_chunks makes the
// answer's list.

// column_of_ints is the sealed int column of `v`, at the narrowest width that holds 0 and every
// value (the width a chunk builder seals the same values at).
pub fn column_of_ints(v []i64) &Column {
	n := v.len
	mut lo := i64(0)
	mut hi := i64(0)
	for x in v {
		if x < lo {
			lo = x
		}
		if x > hi {
			hi = x
		}
	}
	w := int_width(lo, hi)
	mut c := &Column{
		kind:    .integer
		stype:   .int_type
		width:   w
		len:     n
		sealed:  true
		imin:    lo
		imax:    hi
		ibounds: true
	}
	c.data = colbuf_alloc(n * w)
	unsafe {
		match w {
			1 {
				for i, x in v {
					&i8(c.data.p)[i] = i8(x)
				}
			}
			2 {
				for i, x in v {
					&i16(c.data.p)[i] = i16(x)
				}
			}
			4 {
				for i, x in v {
					&i32(c.data.p)[i] = i32(x)
				}
			}
			else {
				vmemcpy(c.data.p, v.data, n * 8)
			}
		}
	}
	return c
}

// column_with_nulls is `c`, a column a kernel has just made and not yet shared, with every row
// `valid` marks false read as null (its validity bitmap set, its null count kept). `c` itself is
// answered when every row is valid. A reader's load writes a cast column's empty cells this way
// (cx-core-code#168).
pub fn column_with_nulls(c &Column, valid []bool) &Column {
	mut n := 0
	for ok in valid {
		if !ok {
			n++
		}
	}
	if n == 0 {
		return c
	}
	mut m := unsafe { c }
	m.valid = colbuf_alloc(bitmap_bytes(m.len))
	for i, ok in valid {
		bit_set(m.valid.p, i, ok)
	}
	m.nulls = n
	return m
}

// column_with_absent is `c`, a column a kernel has just made and not yet shared, with every row
// `present` marks false read as absent (its presence bitmap set, its absent count kept): the record
// of such a row lacks the column's key (design D1 (a)). `c` itself is answered when every row is
// present. A pivot's cell that no row fills is such a row (cx-core-code#165, table.md §3.1).
pub fn column_with_absent(c &Column, present []bool) &Column {
	mut n := 0
	for ok in present {
		if !ok {
			n++
		}
	}
	if n == 0 {
		return c
	}
	mut m := unsafe { c }
	m.present = colbuf_alloc(bitmap_bytes(m.len))
	for i, ok in present {
		bit_set(m.present.p, i, ok)
	}
	m.absent = n
	return m
}

// column_absent is the sealed column of `n` rows that every record reads absent (design D1 (a): a
// record is the map of its present keys, so a chunk over it holds records without its key) — the
// right fields of a left join's unmatched rows (cx-core-code#164, columnar.md §6.1).
pub fn column_absent(n int) &Column {
	mut c := &Column{
		kind:   .null_col
		len:    n
		absent: n
		sealed: true
	}
	c.present = colbuf_alloc(bitmap_bytes(n))
	return c
}

// column_of_text_repeated is the sealed column of `n` rows that each read the string `s`: a
// dictionary of the one entry and `n` one-byte indices, all 0 — an unpivot's name column, written
// once per chunk with no string per row (cx-core-code#165, table.md §3.2).
pub fn column_of_text_repeated(s string, n int) &Column {
	mut d := &Column{
		kind:   .utf8
		stype:  .string_type
		len:    1
		nbytes: s.len
		sealed: true
	}
	d.data = colbuf_alloc(8)
	d.bytes = colbuf_alloc(s.len)
	unsafe {
		&i32(d.data.p)[1] = i32(s.len)
		if s.len > 0 {
			vmemcpy(d.bytes.p, s.str, s.len)
		}
	}
	mut c := &Column{
		kind:   .dict
		stype:  .string_type
		width:  1
		len:    n
		dict:   d
		sealed: true
	}
	c.data = colbuf_alloc(n)
	return c
}

// column_of_floats is the sealed float column of `v`.
pub fn column_of_floats(v []f64) &Column {
	n := v.len
	mut c := &Column{
		kind:   .float64
		stype:  .float_type
		len:    n
		sealed: true
	}
	c.data = colbuf_alloc(n * 8)
	if n > 0 {
		unsafe { vmemcpy(c.data.p, v.data, n * 8) }
	}
	return c
}

// column_of_decimals is the sealed decimal column of the signed mantissas `m` at `scale`: each cell
// the decimal m[i] / 10^scale, written as its two's-complement 128 bits (the low word, then the sign
// word) — the cell a reader's decimal128 column holds (cx-core-code#163 lever 13: a selection's
// computed decimal, q14's revenue).
pub fn column_of_decimals(m []i64, scale i32) &Column {
	n := m.len
	mut c := &Column{
		kind:   .decimal128
		stype:  .decimal_type
		scale:  scale
		len:    n
		sealed: true
	}
	c.data = colbuf_alloc(n * 16)
	for i, x in m {
		unsafe {
			&u64(c.data.p)[2 * i] = u64(x)
			&u64(c.data.p)[2 * i + 1] = if x < 0 { ~u64(0) } else { u64(0) }
		}
	}
	return c
}

// column_of_bools is the sealed bool column of `v`, one bit a row (cx-core-code#163 lever 13: a
// selection's computed truth, q14's promo).
pub fn column_of_bools(v []bool) &Column {
	n := v.len
	mut c := &Column{
		kind:   .boolean
		stype:  .bool_type
		len:    n
		sealed: true
	}
	c.data = colbuf_alloc(bitmap_bytes(n))
	for i, x in v {
		bit_set(c.data.p, i, x)
	}
	return c
}

// gather_field is the sealed column of field `field` of the list's records at `rows` (at most
// chunk_rows_max of them, each a record of the list), in that order: the cells the records read,
// with no node per cell. A dictionary column whose rows all read one dictionary (a list's chunks
// share theirs, design §4.1) keeps it, its indices copied; text read through two dictionaries is
// written as plain text; a decimal128 column whose chunks agree on one scale keeps it, its cells
// copied (cx-core-code#163). none when the field's columns are of a kind it does not gather (a
// nested list, a struct, a union, nodes, a null-only column), the chunks disagree on the field's
// kind, or its decimal chunks on their scale.
pub fn (l &ShapedRecordList) gather_field(field int, rows []int) ?&Column {
	return l.gather_field_by(field, rows, l.indexed_cursor(rows.len))
}

// gather_field_by is gather_field through `cursor`, a cursor over this list (indexed_cursor): the
// gathers of one join's chunks share one cursor's table, built once per side, where each gather
// built its own (a 1e7-record side's table of 39,063 entries, twice per column of each of 138
// chunks, cx-core-code#164). A cursor over another list is not used: the list builds its own.
pub fn (l &ShapedRecordList) gather_field_by(field int, rows []int, cursor ListCursor) ?&Column {
	n := rows.len
	if n > chunk_rows_max || l.chunks.len == 0 {
		return none
	}
	// the kind every chunk the rows read agrees on
	mut kind := ColKind.null_col
	mut stype := ScalarType.string_type
	mut dict := &Column(unsafe { nil })
	mut one_dict := true
	mut gaps := false
	mut iw := 1 // the widest width the rows' integer chunks hold their values at
	mut dscale := i32(-1) // the scale the rows' decimal128 chunks agree on
	// each chunk the rows read is checked once: a join's matches read the chunks in any order, and a
	// dictionary check per change of chunk compared the dictionaries once per row (cx-core-code#164)
	// once every chunk is checked the rest of the rows can change nothing: a join's right side reads every
	// chunk within its first rows, and walking the rest found each row's chunk for nothing — a cursor
	// call per row of every gathered column (cx-core-code#164)
	mut checked := []bool{len: l.chunks.len}
	mut unchecked := 0 // the chunks that hold a row and are not checked yet
	for k in 0 .. l.chunks.len {
		if l.starts[k + 1] > l.starts[k] {
			unchecked++
		}
	}
	c0 := if voidptr(cursor.l) == voidptr(l) { cursor } else { l.indexed_cursor(n) }
	// a row's chunk is found through the cursor's table in the loops themselves (chunk_at), and its column
	// read from `cols`: a cursor call and a column lookup per row read were two fifths of a join's gathers
	// over rows in no order (cx-core-code#164)
	idx := c0.index
	sh := c0.shift
	mut w0 := 0 // the width of the rows' integer or dictionary chunks, when they agree (one_w)
	mut one_w := true
	mut k_lo := 0
	mut k_hi := 0
	for r in rows {
		if r >= k_lo && r < k_hi {
			continue
		}
		k := chunk_at(l.starts, idx, sh, r)
		k_lo = l.starts[k]
		k_hi = l.starts[k + 1]
		if checked[k] {
			continue
		}
		checked[k] = true
		unchecked--
		ch := l.chunks[k]
		if !ch.is_records() || field >= ch.col_count() {
			return none
		}
		c := ch.col(field)
		ok := c.kind in [.integer, .float64, .boolean, .utf8, .dict, .decimal128]
		if !ok {
			return none
		}
		// a decimal128 field's chunks agree on one scale, or no one column holds them
		if c.kind == .decimal128 {
			if dscale < 0 {
				dscale = c.scale
			} else if c.scale != dscale {
				return none
			}
		}
		ek := if c.kind == .dict { ColKind.utf8 } else { c.kind }
		if kind == .null_col {
			kind = ek
			stype = c.stype
		} else if kind != ek || stype != c.stype {
			return none
		}
		if c.valid.cap != 0 || c.present.cap != 0 {
			gaps = true
		}
		if c.kind == .integer && c.width > iw {
			iw = c.width
		}
		if c.kind == .integer || c.kind == .dict {
			if w0 == 0 {
				w0 = c.width
			} else if c.width != w0 {
				one_w = false
			}
		}
		if c.kind == .dict {
			d := c.dict
			if isnil(dict) {
				dict = d
			} else if voidptr(d) != voidptr(dict) {
				if d.len > dict.len && dict_prefix_of(dict, d) {
					dict = d
				} else if !dict_prefix_of(d, dict) {
					one_dict = false
				}
			}
		} else if c.kind == .utf8 {
			one_dict = false
		}
		if unchecked == 0 {
			break
		}
	}
	if kind == .null_col {
		if n == 0 {
			return &Column{
				kind:   .null_col
				sealed: true
			}
		}
		return none
	}
	mut s := &Column{
		kind:   kind
		stype:  stype
		len:    n
		sealed: true
	}
	cols := gather_cols(l, field, checked)
	// the chunk of the last row read: rows in one chunk (a run of a join's left side, every row of
	// a one-chunk side) read their column with no cursor call (cx-core-code#164)
	mut c_lo := 0
	mut c_hi := 0
	mut src := &Column(unsafe { nil })
	if gaps {
		s.valid = colbuf_alloc(bitmap_bytes(n))
		s.present = colbuf_alloc(bitmap_bytes(n))
		unsafe {
			vmemset(s.valid.p, 0xff, s.valid.cap)
			vmemset(s.present.p, 0xff, s.present.cap)
		}
	}
	match kind {
		.integer {
			// the cells are written at the widest width of the rows' chunks — the rows of one chunk of
			// that width as one typed loop (cx-core-code#164) — then narrowed when the gathered values fit
			// a narrower width (an integer column is held at the narrowest width that holds its values);
			// the values' bounds are read as they are written
			s.width = iw
			s.data = colbuf_alloc(n * iw)
			mut lo := i64(0)
			mut hi := i64(0)
			mut i := 0
			if !gaps && one_w && w0 == iw {
				// every chunk at one width: one typed loop over the rows, in order or not
				gather_scatter(s.data.p, iw, rows, l.starts, idx, sh, cols)
				lo, hi = int_bounds(s.data.p, iw, n)
				i = n
			}
			for i < n {
				r := rows[i]
				if r < c_lo || r >= c_hi {
					k := chunk_at(l.starts, idx, sh, r)
					c_lo = l.starts[k]
					c_hi = l.starts[k + 1]
					src = cols[k]
				}
				if !gaps && src.width == iw {
					e := gather_span(rows, i, c_lo, c_hi)
					lo, hi = gather_ints(s.data.p, src.data.p, iw, rows, i, e, c_lo, lo, hi)
					i = e
					continue
				}
				j := r - c_lo
				if !gaps || s.gather_gap(src, j, i) {
					x := src.int_at(j)
					s.int_put(i, x)
					if x < lo {
						lo = x
					}
					if x > hi {
						hi = x
					}
				}
				i++
			}
			w := int_width(lo, hi)
			if w < iw {
				mut d := colbuf_alloc(n * w)
				for k in 0 .. n {
					x := s.int_at(k)
					unsafe {
						match w {
							1 { &i8(d.p)[k] = i8(x) }
							2 { &i16(d.p)[k] = i16(x) }
							else { &i32(d.p)[k] = i32(x) }
						}
					}
				}
				s.data = d
				s.width = w
			}
		}
		.float64 {
			s.data = colbuf_alloc(n * 8)
			mut i := 0
			if !gaps {
				gather_scatter(s.data.p, 8, rows, l.starts, idx, sh, cols)
				i = n
			}
			for i < n {
				r := rows[i]
				if r < c_lo || r >= c_hi {
					k := chunk_at(l.starts, idx, sh, r)
					c_lo = l.starts[k]
					c_hi = l.starts[k + 1]
					src = cols[k]
				}
				if !gaps {
					e := gather_span(rows, i, c_lo, c_hi)
					gather_words(s.data.p, src.data.p, 8, rows, i, e, c_lo)
					i = e
					continue
				}
				j := r - c_lo
				if s.gather_gap(src, j, i) {
					unsafe {
						&f64(s.data.p)[i] = &f64(src.data.p)[j]
					}
				}
				i++
			}
		}
		.decimal128 {
			// each cell's 16 bytes (two's-complement 128 bits) copied as two words, at the one scale
			s.scale = dscale
			s.data = colbuf_alloc(n * 16)
			for i, r in rows {
				if r < c_lo || r >= c_hi {
					k := chunk_at(l.starts, idx, sh, r)
					c_lo = l.starts[k]
					c_hi = l.starts[k + 1]
					src = cols[k]
				}
				j := r - c_lo
				if gaps && !s.gather_gap(src, j, i) {
					continue
				}
				unsafe {
					&u64(s.data.p)[2 * i] = &u64(src.data.p)[2 * j]
					&u64(s.data.p)[2 * i + 1] = &u64(src.data.p)[2 * j + 1]
				}
			}
		}
		.boolean {
			s.data = colbuf_alloc(bitmap_bytes(n))
			for i, r in rows {
				if r < c_lo || r >= c_hi {
					k := chunk_at(l.starts, idx, sh, r)
					c_lo = l.starts[k]
					c_hi = l.starts[k + 1]
					src = cols[k]
				}
				j := r - c_lo
				if gaps && !s.gather_gap(src, j, i) {
					continue
				}
				if bit_get(src.data.p, j) {
					bit_set(s.data.p, i, true)
				}
			}
		}
		.utf8 {
			if one_dict && !isnil(dict) {
				w := if dict.len <= 256 {
					1
				} else if dict.len <= 65536 {
					2
				} else {
					4
				}
				s.kind = .dict
				s.width = w
				s.dict = dict
				s.data = colbuf_alloc(n * w)
				mut i := 0
				if !gaps && one_w && w0 == w {
					gather_scatter(s.data.p, w, rows, l.starts, idx, sh, cols)
					i = n
				}
				for i < n {
					r := rows[i]
					if r < c_lo || r >= c_hi {
						k := chunk_at(l.starts, idx, sh, r)
						c_lo = l.starts[k]
						c_hi = l.starts[k + 1]
						src = cols[k]
					}
					// every chunk's dictionary is a prefix of `dict`: its indices are `dict`'s
					if !gaps && src.width == w {
						e := gather_span(rows, i, c_lo, c_hi)
						gather_words(s.data.p, src.data.p, w, rows, i, e, c_lo)
						i = e
						continue
					}
					j := r - c_lo
					if !gaps || s.gather_gap(src, j, i) {
						ix := src.idx_at(j)
						unsafe {
							match w {
								1 { s.data.p[i] = u8(ix) }
								2 { &u16(s.data.p)[i] = u16(ix) }
								else { &u32(s.data.p)[i] = u32(ix) }
							}
						}
					}
					i++
				}
			} else {
				// plain text: the bytes the rows read are counted first, so each buffer is allocated once
				// at its size (no doubling, no sealed copy), then a run of consecutive rows of one plain
				// chunk is copied as one range of its bytes
				mut total := 0
				for r in rows {
					if r < c_lo || r >= c_hi {
						k := chunk_at(l.starts, idx, sh, r)
						c_lo = l.starts[k]
						c_hi = l.starts[k + 1]
						src = cols[k]
					}
					j := r - c_lo
					if gaps && !(src.is_present(j) && src.is_valid(j)) {
						continue
					}
					total += if src.kind == .dict {
						src.dict.str_at(src.idx_at(j)).len
					} else {
						unsafe { int(&i32(src.data.p)[j + 1] - &i32(src.data.p)[j]) }
					}
				}
				s.width = 8
				s.data = colbuf_alloc((n + 1) * 4)
				s.bytes = colbuf_alloc(total)
				offs := unsafe { &i32(s.data.p) }
				mut at := 0
				mut i := 0
				for i < n {
					r := rows[i]
					if r < c_lo || r >= c_hi {
						k := chunk_at(l.starts, idx, sh, r)
						c_lo = l.starts[k]
						c_hi = l.starts[k + 1]
						src = cols[k]
					}
					j := r - c_lo
					if !gaps && src.kind == .utf8 {
						m := gather_run(rows, i, c_hi)
						so := unsafe { &i32(src.data.p) }
						base := unsafe { so[j] }
						size := unsafe { int(so[j + m] - base) }
						if size > 0 {
							unsafe { vmemcpy(&u8(s.bytes.p) + at, &u8(src.bytes.p) + base, size) }
						}
						for t in 0 .. m {
							unsafe {
								offs[i + t + 1] = i32(at) + so[j + t + 1] - base
							}
						}
						at += size
						i += m
						continue
					}
					if !gaps || s.gather_gap(src, j, i) {
						str := if src.kind == .dict { src.dict.str_at(src.idx_at(j)) } else { src.str_at(j) }
						if str.len > 0 {
							unsafe { vmemcpy(&u8(s.bytes.p) + at, str.str, str.len) }
						}
						at += str.len
					}
					unsafe {
						offs[i + 1] = i32(at)
					}
					i++
				}
				s.nbytes = at
			}
		}
		else {
			return none
		}
	}
	if gaps && s.nulls == 0 && s.absent == 0 {
		s.valid = ColBuf{}
		s.present = ColBuf{}
	}
	return s
}

// gather_run is the length of the run of consecutive records that starts at rows[i] and stays
// below c_hi (the end of rows[i]'s chunk): rows i .. i+m-1 read one chunk's cells j .. j+m-1.
@[inline]
fn gather_run(rows []int, i int, c_hi int) int {
	r := rows[i]
	mut m := 1
	for i + m < rows.len && rows[i + m] == r + m && r + m < c_hi {
		m++
	}
	return m
}

// gather_span is the end of the rows from rows[i] on that read the chunk whose records are
// c_lo .. c_hi - 1: rows i .. e - 1 all read it.
@[direct_array_access; inline]
fn gather_span(rows []int, i int, c_lo int, c_hi int) int {
	mut e := i + 1
	for e < rows.len {
		r := rows[e]
		if r < c_lo || r >= c_hi {
			break
		}
		e++
	}
	return e
}

// chunk_at is the index of the chunk that holds record r of a list whose chunks start at `starts`,
// through a cursor's table `index` of the chunk at every 2^shift-th record (indexed_cursor), then
// past the chunks that end at or before r; an empty table walks from the first chunk.
@[direct_array_access; inline]
fn chunk_at(starts []int, index []int, shift int, r int) int {
	mut k := if index.len > 0 { index[r >> shift] } else { 0 }
	for r >= starts[k + 1] {
		k++
	}
	return k
}

// gather_cols is the column of field `field` of each chunk a gather's rows read (checked), nil for
// the others: the gather reads a row's column with no call.
fn gather_cols(l &ShapedRecordList, field int, checked []bool) []&Column {
	mut cols := []&Column{len: l.chunks.len, init: &Column(unsafe { nil })}
	for k, on in checked {
		if on {
			cols[k] = l.chunks[k].col(field)
		}
	}
	return cols
}

// gather_scatter copies the w-byte cell (w 1, 2, 4 or 8) of each of `rows` — records of a list whose
// chunks start at `starts`, each chunk's column in `cols` holding its cells at width w — to the
// data at `d`, in the rows' order, in or out of chunk order: one typed loop, the chunk found only
// when a row leaves the last one's (chunk_at), no call per cell (cx-core-code#164).
@[direct_array_access]
fn gather_scatter(d &u8, w int, rows []int, starts []int, index []int, shift int, cols []&Column) {
	mut c_lo := 0
	mut c_hi := 0
	mut sp := &u8(unsafe { nil })
	unsafe {
		match w {
			1 {
				for t, r in rows {
					if r < c_lo || r >= c_hi {
						k := chunk_at(starts, index, shift, r)
						c_lo = starts[k]
						c_hi = starts[k + 1]
						sp = cols[k].data.p
					}
					d[t] = sp[r - c_lo]
				}
			}
			2 {
				dd := &u16(d)
				for t, r in rows {
					if r < c_lo || r >= c_hi {
						k := chunk_at(starts, index, shift, r)
						c_lo = starts[k]
						c_hi = starts[k + 1]
						sp = cols[k].data.p
					}
					dd[t] = &u16(sp)[r - c_lo]
				}
			}
			4 {
				dd := &u32(d)
				for t, r in rows {
					if r < c_lo || r >= c_hi {
						k := chunk_at(starts, index, shift, r)
						c_lo = starts[k]
						c_hi = starts[k + 1]
						sp = cols[k].data.p
					}
					dd[t] = &u32(sp)[r - c_lo]
				}
			}
			else {
				dd := &u64(d)
				for t, r in rows {
					if r < c_lo || r >= c_hi {
						k := chunk_at(starts, index, shift, r)
						c_lo = starts[k]
						c_hi = starts[k + 1]
						sp = cols[k].data.p
					}
					dd[t] = &u64(sp)[r - c_lo]
				}
			}
		}
	}
}

// int_bounds is the least and greatest of the n integer cells of width w at `d`, each widened to
// take in zero (a gather's bounds start at zero).
@[direct_array_access]
fn int_bounds(d &u8, w int, n int) (i64, i64) {
	mut lo := i64(0)
	mut hi := i64(0)
	unsafe {
		match w {
			1 {
				p := &i8(d)
				for t in 0 .. n {
					x := i64(p[t])
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
			2 {
				p := &i16(d)
				for t in 0 .. n {
					x := i64(p[t])
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
			4 {
				p := &i32(d)
				for t in 0 .. n {
					x := i64(p[t])
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
			else {
				p := &i64(d)
				for t in 0 .. n {
					x := p[t]
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
		}
	}
	return lo, hi
}

// gather_words copies the w-byte cells (w 1, 2, 4 or 8) of rows i .. e - 1, each a record of the
// chunk whose first record is `base` and whose column's data is at `sp`, to rows i .. e - 1 of the
// data at `d`: one typed loop, no call per cell or per run (cx-core-code#164).
@[direct_array_access]
fn gather_words(d &u8, sp &u8, w int, rows []int, i int, e int, base int) {
	unsafe {
		match w {
			1 {
				for t in i .. e {
					d[t] = sp[rows[t] - base]
				}
			}
			2 {
				dd := &u16(d)
				ss := &u16(sp)
				for t in i .. e {
					dd[t] = ss[rows[t] - base]
				}
			}
			4 {
				dd := &u32(d)
				ss := &u32(sp)
				for t in i .. e {
					dd[t] = ss[rows[t] - base]
				}
			}
			else {
				dd := &u64(d)
				ss := &u64(sp)
				for t in i .. e {
					dd[t] = ss[rows[t] - base]
				}
			}
		}
	}
}

// gather_ints is gather_words for integer cells of width w, answering lo and hi widened to the
// values written.
@[direct_array_access]
fn gather_ints(d &u8, sp &u8, w int, rows []int, i int, e int, base int, lo0 i64, hi0 i64) (i64, i64) {
	gather_words(d, sp, w, rows, i, e, base)
	mut lo := lo0
	mut hi := hi0
	unsafe {
		match w {
			1 {
				p := &i8(d)
				for t in i .. e {
					x := i64(p[t])
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
			2 {
				p := &i16(d)
				for t in i .. e {
					x := i64(p[t])
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
			4 {
				p := &i32(d)
				for t in i .. e {
					x := i64(p[t])
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
			else {
				p := &i64(d)
				for t in i .. e {
					x := p[t]
					lo = if x < lo { x } else { lo }
					hi = if x > hi { x } else { hi }
				}
			}
		}
	}
	return lo, hi
}

// int_put writes x to row i of an integer column at its width.
@[inline]
fn (mut c Column) int_put(i int, x i64) {
	unsafe {
		match c.width {
			1 { &i8(c.data.p)[i] = i8(x) }
			2 { &i16(c.data.p)[i] = i16(x) }
			4 { &i32(c.data.p)[i] = i32(x) }
			else { &i64(c.data.p)[i] = x }
		}
	}
}

// gather_gap copies row j of `c`'s presence and validity into row i of the gathered column `s`,
// counting its absent and null rows; false when the row holds no value (its slot stays zero).
fn (mut s Column) gather_gap(c &Column, j int, i int) bool {
	if !c.is_present(j) {
		bit_set(s.present.p, i, false)
		bit_set(s.valid.p, i, false)
		s.absent++
		return false
	}
	if !c.is_valid(j) {
		bit_set(s.valid.p, i, false)
		s.nulls++
		return false
	}
	return true
}

// chunk_index answers the index of the chunk that holds record i.
pub fn (l &ShapedRecordList) chunk_index(i int) int {
	mut lo := 0
	mut hi := l.chunks.len - 1
	for lo < hi {
		mid := (lo + hi + 1) / 2
		if l.starts[mid] <= i {
			lo = mid
		} else {
			hi = mid - 1
		}
	}
	return lo
}

// column_of_lists is the sealed list column whose row i holds the child's rows offs[i] ..
// offs[i+1] (each row an array of them, as a list column reads).
pub fn column_of_lists(offs []int, child &Column) &Column {
	n := offs.len - 1
	mut c := &Column{
		kind:   .list
		stype:  .invalid_type
		len:    n
		sealed: true
		child:  child
	}
	c.data = colbuf_alloc((n + 1) * 4)
	for i, o in offs {
		unsafe {
			&i32(c.data.p)[i] = i32(o)
		}
	}
	return c
}

// ListCursor finds the chunk of each record of a run that mostly moves forward (a gather's rows):
// the chunk of the last record, its successor, else a search.
pub struct ListCursor {
	l &ShapedRecordList
	// index[b] is the chunk of record b << shift (indexed_cursor); empty for a cursor that searches
	index []int
	shift int
mut:
	k int
}

// indexed_cursor is a cursor over the list for `n` reads in no order (a join's matches,
// cx-core-code#164): it finds a record's chunk through a table of the chunk at every 2^shift-th
// record, then steps past the chunks that end before it — one step at most when every chunk holds
// 2^shift records or more, as a reader's chunks of chunk_rows_max do. The table holds at most
// max(4096, n) entries, so its cost is bounded by the reads it serves.
pub fn (l &ShapedRecordList) indexed_cursor(n int) ListCursor {
	nc := l.chunks.len
	if nc < 2 {
		return ListCursor{
			l: l
		}
	}
	total := l.starts[nc]
	bound := if n > 4096 { n } else { 4096 }
	mut sh := 12
	for (total >> sh) > bound {
		sh++
	}
	nb := (total >> sh) + 1
	mut ix := []int{len: nb}
	mut k := 0
	for b in 0 .. nb {
		i := b << sh
		for k + 1 < nc && l.starts[k + 1] <= i {
			k++
		}
		ix[b] = k
	}
	return ListCursor{
		l:     l
		index: ix
		shift: sh
	}
}

// cursor is a ListCursor over the list, at its first chunk.
pub fn (l &ShapedRecordList) cursor() ListCursor {
	return ListCursor{
		l: l
	}
}

@[inline]
pub fn (mut c ListCursor) at(i int) (&Chunk, int) {
	st := c.l.starts
	if c.index.len > 0 {
		mut k := c.index[i >> c.shift]
		for i >= st[k + 1] {
			k++
		}
		c.k = k
		return c.l.chunks[k], i - st[k]
	}
	if i < st[c.k] || i >= st[c.k + 1] {
		if c.k + 2 < st.len && i >= st[c.k + 1] && i < st[c.k + 2] {
			c.k++
		} else {
			c.k = c.l.chunk_index(i)
		}
	}
	return c.l.chunks[c.k], i - st[c.k]
}

// dict_prefix_of reports whether dictionary `a`'s entries are dictionary `b`'s first entries, in
// order: two chunks of one list read one dictionary (design §4.1) through views of its buffers,
// and a view taken before the dictionary grew is a prefix of a later one, its indices the same.
pub fn dict_prefix_of(a &Column, b &Column) bool {
	if a.len > b.len {
		return false
	}
	if a.data.p == b.data.p && a.bytes.p == b.bytes.p {
		return true
	}
	if a.len == 0 {
		return true
	}
	if unsafe { vmemcmp(a.data.p, b.data.p, (a.len + 1) * 4) } != 0 {
		return false
	}
	nb := int(unsafe { &i32(a.data.p)[a.len] })
	return nb == 0 || unsafe { vmemcmp(a.bytes.p, b.bytes.p, nb) } == 0
}

// dict_union is one dictionary over dictionaries that separate builders read — a CSV file's byte
// ranges loaded on several cores (§4.4, cx-core-code#168): dicts[0]'s entries first, in order, then
// each later dictionary's entries the union does not hold yet, in order; and, per dictionary, the
// union's index of each of its entries. A column read through dicts[0] (or through a view of a
// prefix of it) reads the union as it is (dict_prefix_of); a column read through another is
// re-indexed by column_over_dict, so every chunk of the list reads one dictionary (§4.1).
pub fn dict_union(dicts []&Column) (&Column, [][]int) {
	mut u := Column{
		kind:  .utf8
		stype: if dicts.len > 0 { dicts[0].stype } else { ScalarType.string_type }
	}
	u.data.grow(0, 8)
	mut at := map[string]int{}
	mut maps := [][]int{cap: dicts.len}
	mut n := 0
	for d in dicts {
		mut m := []int{len: d.len}
		for e in 0 .. d.len {
			str := d.str_at(e)
			ix := at[str] or {
				u.utf8_push(n, str)
				at[str.clone()] = n
				n++
				n - 1
			}
			m[e] = ix
		}
		maps << m
	}
	return &Column{
		kind:   .utf8
		stype:  u.stype
		len:    n
		width:  8
		data:   colbuf_copy(u.data, (n + 1) * 4)
		bytes:  colbuf_copy(u.bytes, u.nbytes)
		nbytes: u.nbytes
		sealed: true
	}, maps
}

// column_over_dict is dictionary column `c` read through dictionary `d`: its row i's index is
// remap[c's index at i] (dict_union's map of c's dictionary). The validity and presence bitmaps
// are c's. none when c is not a dictionary column or an index falls outside remap.
pub fn column_over_dict(c &Column, d &Column, remap []int) ?&Column {
	if c.kind != .dict || isnil(c.dict) || d.kind != .utf8 {
		return none
	}
	n := c.len
	w := if d.len <= 256 {
		1
	} else if d.len <= 65536 {
		2
	} else {
		4
	}
	mut s := &Column{
		kind:    .dict
		stype:   c.stype
		width:   w
		len:     n
		dict:    d
		valid:   c.valid
		present: c.present
		nulls:   c.nulls
		absent:  c.absent
		sealed:  true
	}
	s.data = colbuf_alloc(n * w)
	for i in 0 .. n {
		x := c.idx_at(i)
		if x >= remap.len {
			if c.is_valid(i) && c.is_present(i) {
				return none
			}
			continue // a null or absent row's index reads no entry
		}
		ix := remap[x]
		unsafe {
			match w {
				1 { s.data.p[i] = u8(ix) }
				2 { &u16(s.data.p)[i] = u16(ix) }
				else { &u32(s.data.p)[i] = u32(ix) }
			}
		}
	}
	return s
}

// column_of_tuples is the sealed column whose row i is the sequence (parts[0][i], parts[1][i], …):
// a list column read as sequences over a dense union whose children are the parts, item j of a row
// read from part j at the row. none when the parts differ in length or are more than a union holds.
pub fn column_of_tuples(parts []&Column) ?&Column {
	k := parts.len
	if k == 0 || k > union_kids_max {
		return none
	}
	n := parts[0].len
	for p in parts {
		if p.len != n {
			return none
		}
	}
	mut u := &Column{
		kind:   .dense_union
		stype:  .invalid_type
		len:    n * k
		sealed: true
		kids:   parts.clone()
	}
	u.data = colbuf_alloc(n * k)
	u.offs = colbuf_alloc(n * k * 4)
	for i in 0 .. n {
		for j in 0 .. k {
			unsafe {
				u.data.p[i * k + j] = u8(j)
				&i32(u.offs.p)[i * k + j] = i32(i)
			}
		}
	}
	mut c := &Column{
		kind:   .list
		stype:  .invalid_type
		len:    n
		sealed: true
		child:  u
		seq:    true
	}
	c.data = colbuf_alloc((n + 1) * 4)
	for i in 0 .. n + 1 {
		unsafe {
			&i32(c.data.p)[i] = i32(i * k)
		}
	}
	return c
}
