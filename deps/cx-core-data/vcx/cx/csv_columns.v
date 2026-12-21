module cx

// csv_columns.v: CSV text read straight into the columnar layout (cx-core-data#77, design
// spec/02-working/columnar.md §4.4; cx-private#1957 slice 2).
//
// The reader takes the bytes after the header and fills a RecordListBuilder a row at a time,
// each cell appended in place (push_text_row): no map, no string per cell. A large text is split
// into byte ranges at line ends and each range is read by its own thread into its own chunks;
// the ranges' lists are joined in order (concat_record_lists), so the list is the one a single
// reader makes.
//
// It reads the lines csv:rows reads off their bytes (cx-core-code's csv_rows_split_plain): a
// line with no quote byte, no CR before its end and no BOM byte at its start. Any other line
// stops the read (`fallback`), and the caller reads the text with its record reader. A line whose
// field count is not the header's is that row's item, made by the caller's `bad_row` (its
// CXER1503); a range that does not know its first row number (any range but the first, while the
// ranges run at once) stops there instead (`redo`), and is read again once the rows before it are
// counted.

// CsvPlainOpts is the dialect the plain reader reads: one delimiter byte, the quote byte that
// makes a line not plain, whether cells are trimmed and whether blank lines are skipped.
pub struct CsvPlainOpts {
pub:
	delim      u8 = `,`
	quote      u8 = `"`
	trim       bool
	skip_empty bool = true
	threads    int  = 1
	// keep[j]: column j of the header is read; empty keeps every column. A dropped column's bytes
	// are skipped (design §5.2: only the columns the plan reads are decoded).
	keep []bool
	// offsets: the answer carries each record's line start (CsvPlainRead.offs)
	offsets bool
}

// CsvBadRow makes the item of a row whose field count is not the header's: `row` is its row
// number as csv:rows counts it, `got` its fields, `want` the header's.
pub type CsvBadRow = fn (row int, got int, want int) Node

// CsvPlainRead is what a read of one byte range answers.
pub struct CsvPlainRead {
pub mut:
	list     &ShapedRecordList = unsafe { nil }
	records  int  // the records read (a bad row is one)
	fallback bool // a line that is not plain: read the text with the record reader
	redo     bool // a bad row in a range that did not know its first row number
	offs     []int // with o.offsets: each record's line start, an offset into buf
}

@[inline]
fn csv_is_space(c u8) bool {
	return c == ` ` || c == `\t` || c == `\n` || c == `\v` || c == `\f` || c == `\r`
}

// csv_plain_range reads the lines of buf[lo..hi] (lo at a line start, hi at a line start or the
// end) into a list of records of shape `sh` (the kept columns' keys). `row0` is the row number of
// the line before lo (the header's line counts as one), or -1 when it is not known.
pub fn csv_plain_range(buf &u8, lo int, hi int, sh &MapShape, nf int, o CsvPlainOpts, row0 int, bad_row CsvBadRow) CsvPlainRead {
	mut b := new_record_list_builder()
	mut offs := []int{}
	mut r := csv_plain_range_into(mut b, mut offs, buf, lo, hi, sh, nf, o, row0, bad_row)
	r.offs = offs
	r.list = b.finish()
	return r
}

// CsvLine is how csv_plain_line reads one line: a row, a blank line the dialect skips, or a line
// that is not plain (the record reader reads the text).
enum CsvLine {
	row
	skip
	stop
}

// csv_plain_line reads the line at buf[i..hi) (i < hi, at a line start) in one pass: the offset of
// the next line, the line's field count and how it reads. The line ends at its newline or at hi,
// less a CR just before that end. For a row, the kept cells' places are in xs/ys: kept cell j is
// buf[xs[j]..ys[j]), trimmed when the dialect trims (only the first nk kept cells are placed; with
// a field count other than nf the rest are stale).
@[direct_array_access; inline]
fn csv_plain_line(buf &u8, i int, hi int, nf int, o &CsvPlainOpts, mut xs []int, mut ys []int) (int, int, CsvLine) {
	nk := xs.len
	keep_all := o.keep.len == 0
	delim := o.delim
	quote := o.quote
	c0 := unsafe { buf[i] }
	if c0 == `\n` || (c0 == `\r` && (i + 1 == hi || unsafe { buf[i + 1] } == `\n`)) {
		next := if c0 == `\n` { i + 1 } else { i + 2 }
		return next, 0, if o.skip_empty { CsvLine.skip } else { CsvLine.stop }
	}
	if c0 == 0xEF || quote == delim {
		return i, 0, CsvLine.stop
	}
	mut ln := hi // the line's end, less its CR
	mut next := hi + 1
	mut k := 0 // fields so far
	mut kk := 0 // kept fields so far
	mut a := i
	mut j := i
	// a quoted field (cx-private#2047): its bytes between the quotes, [qx, qy)
	mut quoted := false
	mut qx := 0
	mut qy := 0
	mut any_quoted := false
	for {
		mut end := j == hi
		if !end {
			c := unsafe { buf[j] }
			if c == `\n` {
				end = true
				ln = j
				next = j + 1
			} else if c == `\r` {
				if j + 1 < hi && unsafe { buf[j + 1] } != `\n` {
					return i, 0, CsvLine.stop
				}
				end = true
				ln = j
				next = j + 2
			} else if c == quote {
				// a field that opens with the quote is read as csv_tokenize reads it (RFC 4180
				// §2): the bytes up to the closing quote, which the delimiter, the line's end or
				// the range's end follows. A doubled quote, a backslash (an escape under
				// escape="backslash"), a line break inside, a byte after the closing quote, an
				// unterminated field or a quote mid-field stay the record reader's
				// (cx-private#2047: TPC-H's comment columns)
				if j != a || quoted {
					return i, 0, CsvLine.stop
				}
				mut q := j + 1
				for q < hi {
					b := unsafe { buf[q] }
					if b == quote {
						break
					}
					if b == `\n` || b == `\r` || b == `\\` {
						return i, 0, CsvLine.stop
					}
					q++
				}
				if q >= hi {
					return i, 0, CsvLine.stop
				}
				if q + 1 < hi {
					b := unsafe { buf[q + 1] }
					if b != delim && b != `\n` && b != `\r` {
						return i, 0, CsvLine.stop
					}
				}
				quoted = true
				any_quoted = true
				qx = j + 1
				qy = q
				j = q + 1
				continue
			} else if c != delim {
				j++
				continue
			}
		}
		// a field ends at j
		if k < nf && (keep_all || o.keep[k]) {
			mut x := a
			mut y := j
			if quoted {
				x = qx
				y = qy
			} else if o.trim {
				for x < y && csv_is_space(unsafe { buf[x] }) {
					x++
				}
				for y > x && csv_is_space(unsafe { buf[y - 1] }) {
					y--
				}
			}
			if kk < nk {
				xs[kk] = x
				ys[kk] = y
			}
			kk++
		}
		k++
		quoted = false
		if end {
			break
		}
		a = j + 1
		j++
	}
	if k == 1 && any_quoted {
		// a one-field line that is quoted: csv:rows drops it when it is empty under
		// skip-empty-lines — the record reader's
		return i, 0, CsvLine.stop
	}
	if k == 1 && o.skip_empty && o.trim {
		// a one-cell line that is blank (all whitespace when trimmed) is skipped
		for x in i .. ln {
			if !csv_is_space(unsafe { buf[x] }) {
				return next, k, CsvLine.row
			}
		}
		return next, k, CsvLine.skip
	}
	return next, k, CsvLine.row
}

// csv_plain_range_into is csv_plain_range read into a builder the caller keeps: the records land
// in `b` (a reader's pass reads them through b.pieces() and drains `b` for its next piece, so a
// piece leaves no list behind, cx-core-data#77) and, with o.offsets, their line starts in `offs`.
// The answer's list is nil.
pub fn csv_plain_range_into(mut b RecordListBuilder, mut offs []int, buf &u8, lo int, hi int, sh &MapShape, nf int, o CsvPlainOpts, row0 int, bad_row CsvBadRow) CsvPlainRead {
	mut r := CsvPlainRead{}
	nk := sh.keys.len
	mut ps := []&u8{len: nk, init: unsafe { nil }}
	mut ns := []int{len: nk}
	mut xs := []int{len: nk}
	mut ys := []int{len: nk}
	mut i := lo
	for i < hi {
		next, k, how := csv_plain_line(buf, i, hi, nf, &o, mut xs, mut ys)
		if how == .stop {
			r.fallback = true
			break
		}
		if how == .skip {
			i = next
			continue
		}
		r.records++
		if o.offsets {
			offs << i
		}
		if k != nf {
			if row0 < 0 {
				r.redo = true
				break
			}
			b.push_item(bad_row(row0 + r.records, k, nf))
		} else {
			for j in 0 .. nk {
				ps[j] = unsafe { buf + xs[j] }
				ns[j] = ys[j] - xs[j]
			}
			b.push_text_row(sh, ps, ns)
		}
		i = next
	}
	return r
}

// CsvCells is a byte range's rows as the places of their kept cells in the text, read by
// csv_plain_cells: no string and no column is made. A load that parses a field into numbers reads
// its cells where they lie (cx-core-code#168, columnar.md §4.4).
pub struct CsvCells {
mut:
	nk    int
	n     int   // the rows read
	spans []u32 // per row, per kept cell: its first byte's offset into buf and its end's (n rows used)
}

// rows answers the rows read.
pub fn (c &CsvCells) rows() int {
	return c.n
}

// cell answers kept cell j of row i as its place in the text read: buf[x..y).
@[direct_array_access; inline]
pub fn (c &CsvCells) cell(i int, j int) (int, int) {
	at := (i * c.nk + j) * 2
	return int(c.spans[at]), int(c.spans[at + 1])
}

// csv_plain_cells reads the lines of buf[lo..hi] (lo at a line start, hi at a line start or the
// end, hi < 2^32) as csv_plain_range_into reads them, into `c`: each row's `nk` kept cells' places,
// the rows csv_plain_range_into would push, in order. A line whose field count is not the header's
// stops the read (`redo`): its row is an item, which the builder makes (csv_plain_range_into). `c`
// holds this range's rows only; its buffer serves the next range.
@[direct_array_access]
pub fn csv_plain_cells(mut c CsvCells, buf &u8, lo int, hi int, nf int, nk int, o CsvPlainOpts) CsvPlainRead {
	mut r := CsvPlainRead{}
	c.nk = nk
	c.n = 0
	if nk == 0 || i64(hi) > i64(max_u32) {
		r.fallback = true
		return r
	}
	mut xs := []int{len: nk}
	mut ys := []int{len: nk}
	w := 2 * nk
	mut at := 0
	mut i := lo
	for i < hi {
		next, k, how := csv_plain_line(buf, i, hi, nf, &o, mut xs, mut ys)
		if how == .stop {
			r.fallback = true
			break
		}
		if how == .skip {
			i = next
			continue
		}
		if k != nf {
			r.redo = true
			break
		}
		if at + w > c.spans.len {
			// room for twice the rows so far, the buffer kept for the next range
			mut grown := []u32{len: 2 * (at + w) + 1024}
			if at > 0 {
				unsafe { vmemcpy(grown.data, c.spans.data, at * 4) }
			}
			c.spans = grown
		}
		for j in 0 .. nk {
			c.spans[at] = u32(xs[j])
			c.spans[at + 1] = u32(ys[j])
			at += 2
		}
		r.records++
		i = next
	}
	c.n = r.records
	return r
}

// csv_plain_read reads buf[0..n] (the text after the header line, whose `nf` names make `sh`
// with the dropped columns left out) as csv:rows reads it, on o.threads threads. `row0` is the
// header's row number (1 with a header). An answer with `fallback` set is not the text's list.
pub fn csv_plain_read(buf &u8, n int, sh &MapShape, nf int, o CsvPlainOpts, row0 int, bad_row CsvBadRow) CsvPlainRead {
	t := if o.threads < 1 { 1 } else { o.threads }
	if t == 1 || n < t * 65536 {
		return csv_plain_range(buf, 0, n, sh, nf, o, row0, bad_row)
	}
	// the ranges, each starting after a newline
	mut cut := []int{cap: t + 1}
	cut << 0
	for k in 1 .. t {
		mut c := int(i64(n) * k / t)
		if c <= cut.last() {
			c = cut.last()
		}
		for c < n && unsafe { buf[c - 1] } != `\n` {
			c++
		}
		cut << c
	}
	cut << n
	mut ths := []thread CsvPlainRead{cap: t}
	for k in 0 .. t {
		ths << spawn csv_plain_range(buf, cut[k], cut[k + 1], sh, nf, o, if k == 0 {
			row0
		} else {
			-1
		}, bad_row)
	}
	mut parts := ths.wait()
	mut rows := row0
	for k in 0 .. t {
		if parts[k].fallback {
			return CsvPlainRead{
				fallback: true
			}
		}
		if parts[k].redo {
			parts[k] = csv_plain_range(buf, cut[k], cut[k + 1], sh, nf, o, rows, bad_row)
			if parts[k].fallback {
				return CsvPlainRead{
					fallback: true
				}
			}
		}
		rows += parts[k].records
	}
	mut ls := []&ShapedRecordList{cap: t}
	mut total := 0
	for p in parts {
		ls << p.list
		total += p.records
	}
	return CsvPlainRead{
		list:    concat_record_lists(ls)
		records: total
	}
}

// concat_record_lists is the list of ls' records in order, sharing their chunks.
pub fn concat_record_lists(ls []&ShapedRecordList) &ShapedRecordList {
	mut chunks := []&Chunk{}
	mut starts := [0]
	mut flags := u16(0)
	mut at := 0
	for l in ls {
		for k, ch in l.chunks {
			chunks << ch
			at += l.starts[k + 1] - l.starts[k]
			starts << at
		}
		flags |= l.flags
	}
	return &ShapedRecordList{
		chunks: chunks
		starts: starts
		flags:  flags
	}
}
