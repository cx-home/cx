module code

import cx

// ── §5.2 resample over a shaped record list's columns (cx-core-code#167) ──
//
// table_resample_columns answers resample over a shaped record list from its columns: each row's
// bucket index floor(instant / every) read off its on: text, its partition from one int column
// (or none), the buckets of every partition numbered densely (partition slot × bucket span), each
// bucket's :mean summed in row order and its :count, then the answer's columns — the partition,
// the bucket start, one column per aggregate — in the partitions' first-appearance order, each
// one's buckets in time order: what table_resample answers over the records (table.md §5.2). No
// record is built and no node made per cell; a bucket start is the records' own (table_bucket of
// the bucket's first row), one per distinct bucket.
//
// It answers none outside that reading, and table_resample reads the records: an on: column that is
// not a datetime written YYYY-MM-DDTHH:MM:SSZ in every row (years 1700–2199), a fill rule, an
// aggregate other than :mean of a float column and :count, a partition of more than one column or
// of anything but ints, absent or null cells in a column it reads, a name the answer repeats, a
// partition span over four times the rows, or more buckets than four times the rows.

const table_res_max_cells = i64(1) << 28

struct TResScan {
mut:
	bail bool
	bmin i64 = max_i64
	bmax i64 = min_i64
	gmin i64 = max_i64
	gmax i64 = min_i64
}

// table_res_digits reads the two digits at t[i], t[i + 1]; -1 when either is not a digit.
@[direct_array_access; inline]
fn table_res_digits(t string, i int) i64 {
	a := t[i]
	b := t[i + 1]
	if a < `0` || a > `9` || b < `0` || b > `9` {
		return -1
	}
	return i64(a - `0`) * 10 + i64(b - `0`)
}

// table_res_instant is the instant of a datetime written exactly YYYY-MM-DDTHH:MM:SSZ, as
// parse_datetime_iso and TDateTime.instant_ns read it; none for any other text.
@[direct_array_access; inline]
fn table_res_instant(t string) ?i64 {
	if t.len != 20 || t[4] != `-` || t[7] != `-` || t[10] != `T` || t[13] != `:` || t[16] != `:`
		|| t[19] != `Z` {
		return none
	}
	y1 := table_res_digits(t, 0)
	y2 := table_res_digits(t, 2)
	mo := table_res_digits(t, 5)
	d := table_res_digits(t, 8)
	h := table_res_digits(t, 11)
	mi := table_res_digits(t, 14)
	s := table_res_digits(t, 17)
	if y1 < 0 || y2 < 0 || mo < 1 || mo > 12 || d < 1 || h < 0 || h > 23 || mi < 0 || mi > 59
		|| s < 0 || s > 59 {
		return none
	}
	y := y1 * 100 + y2
	if y < 1700 || y > 2199 || d > time_days_in_month(y, mo) {
		return none
	}
	return days_from_civil(y, mo, d) * ns_per_day + h * ns_per_hour + mi * ns_per_min + s * ns_per_s
}

// table_res_clock is the time of day of a datetime written exactly YYYY-MM-DDTHH:MM:SSZ whose date
// part has been read already; none for any other text.
@[direct_array_access; inline]
fn table_res_clock(t string) ?i64 {
	if t.len != 20 || t[10] != `T` || t[13] != `:` || t[16] != `:` || t[19] != `Z` {
		return none
	}
	h := table_res_digits(t, 11)
	mi := table_res_digits(t, 14)
	s := table_res_digits(t, 17)
	if h < 0 || h > 23 || mi < 0 || mi > 59 || s < 0 || s > 59 {
		return none
	}
	return h * ns_per_hour + mi * ns_per_min + s * ns_per_s
}

// table_res_scan writes each row of chunks k_lo .. k_hi's bucket index at the row's index in
// `out`, and the range of the bucket indexes and of the partition ints it saw.
fn table_res_scan(l &cx.ShapedRecordList, jo int, jp int, every i64, out &i64, k_lo int, k_hi int) TResScan {
	mut r := TResScan{}
	// the last text whose date part was read, and that date's instant: a row with the same date
	// part (its first ten bytes) reads only its time of day
	mut prev := ''
	mut pday := i64(0)
	for k in k_lo .. k_hi {
		ch := l.chunks[k]
		co := ch.col(jo)
		base := l.starts[k]
		dict := co.kind() == .dict
		d := if dict { co.dictionary() or {
				r.bail = true
				return r
			} } else { co }
		for i in 0 .. ch.rows {
			t := if dict { d.text_at(co.dict_index(i)) } else { co.text_at(i) }
			mut ns := i64(0)
			if t.len == 20 && prev.len == 20 && unsafe { vmemcmp(t.str, prev.str, 10) } == 0 {
				ns = pday + (table_res_clock(t) or {
					r.bail = true
					return r
				})
			} else {
				ns = table_res_instant(t) or {
					r.bail = true
					return r
				}
				prev = t
				pday = ns - (table_res_clock(t) or { 0 })
			}
			b := floor_div(ns, every)
			if b < r.bmin {
				r.bmin = b
			}
			if b > r.bmax {
				r.bmax = b
			}
			unsafe {
				out[base + i] = b
			}
		}
		if jp >= 0 {
			cp := ch.col(jp)
			for i in 0 .. ch.rows {
				g := cp.int_value(i)
				if g < r.gmin {
					r.gmin = g
				}
				if g > r.gmax {
					r.gmax = g
				}
			}
		}
	}
	return r
}

// table_res_cells turns each row's bucket index in `ids` into its cell ((bucket - bmin) × gspan +
// partition slot: a bucket's cells are adjacent, so a run of time-ordered rows folds into a run of
// cells), and writes, per partition slot and per bucket, the first row of chunks k_lo .. k_hi in
// it, and each chunk's least and greatest cell.
fn table_res_cells(l &cx.ShapedRecordList, jp int, gmin i64, bmin i64, gspan i64, ids &i64, first &int, bfirst &int, cmin &i64, cmax &i64, k_lo int, k_hi int) {
	for k in k_lo .. k_hi {
		ch := l.chunks[k]
		base := l.starts[k]
		mut lo := max_i64
		mut hi := min_i64
		if jp >= 0 {
			cp := ch.col(jp)
			for i in 0 .. ch.rows {
				slot := cp.int_value(i) - gmin
				unsafe {
					b := ids[base + i] - bmin
					c := b * gspan + slot
					ids[base + i] = c
					if c < lo {
						lo = c
					}
					if c > hi {
						hi = c
					}
					if first[slot] < 0 {
						first[slot] = base + i
					}
					if bfirst[b] < 0 {
						bfirst[b] = base + i
					}
				}
			}
		} else {
			for i in 0 .. ch.rows {
				unsafe {
					b := ids[base + i] - bmin
					ids[base + i] = b
					if b < lo {
						lo = b
					}
					if b > hi {
						hi = b
					}
					if first[0] < 0 {
						first[0] = base + i
					}
					if bfirst[b] < 0 {
						bfirst[b] = base + i
					}
				}
			}
		}
		unsafe {
			cmin[k] = lo
			cmax[k] = hi
		}
	}
}

// table_res_fold sums, in row order, the float column jv of the rows whose cell is in lo .. hi
// (one worker's run of cells) into sum, and counts them into cnt; a chunk with no cell in the run
// (its least and greatest cell outside it) is not read.
fn table_res_fold(l &cx.ShapedRecordList, jv int, ids &i64, sum &f64, cnt &i64, cmin &i64, cmax &i64, lo i64, hi i64) {
	for k in 0 .. l.chunks.len {
		if unsafe { cmax[k] < lo || cmin[k] >= hi } {
			continue
		}
		ch := l.chunks[k]
		base := l.starts[k]
		if jv < 0 {
			for i in 0 .. ch.rows {
				c := unsafe { ids[base + i] }
				if c >= lo && c < hi {
					unsafe {
						cnt[c]++
					}
				}
			}
			continue
		}
		cv := ch.col(jv)
		for i in 0 .. ch.rows {
			c := unsafe { ids[base + i] }
			if c < lo || c >= hi {
				continue
			}
			unsafe {
				sum[c] += cv.float_value(i)
				cnt[c]++
			}
		}
	}
}

// table_res_rows writes the answer's rows (each partition's cells that hold a row, the partitions
// in `slots` order, a partition's buckets in time order) at their index in the partition, bucket
// start and aggregate columns, each already rows long: no append per row.
@[direct_array_access]
fn table_res_rows(slots []int, nb int, gspan int, gmin i64, cnt []i64, sum []f64, didx []int, amean []bool, mut gout []i64, mut dout []i32, mut aout [][]f64, mut cout [][]i64) {
	mut o := 0
	for s in slots {
		g := gmin + i64(s)
		for b in 0 .. nb {
			cell := b * gspan + s
			c := cnt[cell]
			if c == 0 {
				continue
			}
			gout[o] = g
			dout[o] = i32(didx[b])
			for ai in 0 .. amean.len {
				if amean[ai] {
					aout[ai][o] = sum[cell] / f64(c)
				} else {
					cout[ai][o] = c
				}
			}
			o++
		}
	}
}

fn table_resample_columns(src cx.Node, on string, every i64, akeys []string, aggs []cx.Node, fill string, part []string) ?cx.Node {
	if fill != '' || part.len > 1 || every <= 0 {
		return none
	}
	m := meta_unwrap(src)
	l := m.shaped_record_list() or { return none }
	n := l.len()
	if n == 0 {
		return none
	}
	keys := table_record_keys(l)?
	jo := keys.index(on)
	jp := if part.len == 1 { keys.index(part[0]) } else { -1 }
	if jo < 0 || (part.len == 1 && (jp < 0 || part[0] == on)) {
		return none
	}
	// the aggregates: :mean of a float column, :count of any column; each name once, none of them
	// the partition's or on:'s
	mut acols := []int{}
	mut amean := []bool{}
	mut jv := -1
	for ai, col in akeys {
		if col == on || (part.len == 1 && col == part[0]) || akeys.index(col) != ai {
			return none
		}
		ag := meta_unwrap(aggs[ai])
		if !ag.is_scalar_node() {
			return none
		}
		name := cx.scalar_value_str_public(ag.scalar_value())
		j := keys.index(col)
		if j < 0 || name !in ['mean', 'count'] {
			return none
		}
		if name == 'mean' {
			if jv >= 0 && jv != j {
				return none
			}
			jv = j
		}
		acols << j
		amean << (name == 'mean')
	}
	for ch in l.chunks {
		if ch.rows == 0 {
			continue
		}
		co := ch.col(jo)
		if co.kind() !in [.utf8, .dict] || co.scalar_type() != .datetime_type || co.absent_count() != 0
			|| co.null_count() != 0 {
			return none
		}
		if jp >= 0 && !table_win_int_col(ch.col(jp)) {
			return none
		}
		for ai, j in acols {
			c := ch.col(j)
			if c.absent_count() != 0 || c.null_count() != 0 {
				return none
			}
			if amean[ai] && (c.kind() != .float64 || c.scalar_type() != .float_type) {
				return none
			}
		}
	}
	// each row's bucket index on the workers, a run of chunks each
	mut ids := []i64{len: n}
	pids := unsafe { &i64(ids.data) }
	t := fused_workers(l.chunks.len)
	mut scans := []TResScan{}
	if t <= 1 {
		scans << table_res_scan(l, jo, jp, every, pids, 0, l.chunks.len)
	} else {
		mut ths := []thread TResScan{cap: t}
		for x in 0 .. t {
			ths << spawn table_res_scan(l, jo, jp, every, pids, l.chunks.len * x / t, l.chunks.len * (x +
				1) / t)
		}
		scans = ths.wait()
	}
	mut sc := TResScan{}
	for s in scans {
		if s.bail {
			return none
		}
		if s.bmin < sc.bmin {
			sc.bmin = s.bmin
		}
		if s.bmax > sc.bmax {
			sc.bmax = s.bmax
		}
		if s.gmin < sc.gmin {
			sc.gmin = s.gmin
		}
		if s.gmax > sc.gmax {
			sc.gmax = s.gmax
		}
	}
	if jp < 0 {
		sc.gmin = 0
		sc.gmax = 0
	}
	limit := i64(4) * i64(n) + 65536
	gspan := sc.gmax - sc.gmin + 1
	nb := sc.bmax - sc.bmin + 1
	if gspan <= 0 || gspan > limit || nb <= 0 || nb > limit || gspan > table_res_max_cells / nb
		|| gspan * nb > limit {
		return none
	}
	ncells := gspan * nb
	// each row's cell, and each partition slot's first row (per worker, the least across them)
	mut firsts := [][]int{len: t, init: []int{len: int(gspan), init: -1}}
	mut bfirsts := [][]int{len: t, init: []int{len: int(nb), init: -1}}
	mut cmin := []i64{len: l.chunks.len}
	mut cmax := []i64{len: l.chunks.len}
	pcmin := unsafe { &i64(cmin.data) }
	pcmax := unsafe { &i64(cmax.data) }
	if t <= 1 {
		table_res_cells(l, jp, sc.gmin, sc.bmin, gspan, pids, unsafe { &int(firsts[0].data) },
			unsafe { &int(bfirsts[0].data) }, pcmin, pcmax, 0, l.chunks.len)
	} else {
		mut ths := []thread{cap: t}
		for x in 0 .. t {
			ths << spawn table_res_cells(l, jp, sc.gmin, sc.bmin, gspan, pids, unsafe { &int(firsts[x].data) },
				unsafe { &int(bfirsts[x].data) }, pcmin, pcmax, l.chunks.len * x / t, l.chunks.len * (x +
				1) / t)
		}
		ths.wait()
	}
	mut first := firsts[0]
	for x in 1 .. t {
		for s in 0 .. int(gspan) {
			f := firsts[x][s]
			if f >= 0 && (first[s] < 0 || f < first[s]) {
				first[s] = f
			}
		}
	}
	// each cell's sum (in row order) and count, a share of the cells per worker
	mut sum := []f64{len: if jv >= 0 { int(ncells) } else { 0 }}
	mut cnt := []i64{len: int(ncells)}
	psum := unsafe { &f64(sum.data) }
	pcnt := unsafe { &i64(cnt.data) }
	if t <= 1 {
		table_res_fold(l, jv, pids, psum, pcnt, pcmin, pcmax, 0, ncells)
	} else {
		mut ths := []thread{cap: t}
		for x in 0 .. t {
			ths << spawn table_res_fold(l, jv, pids, psum, pcnt, pcmin, pcmax, ncells * x / t,
				ncells * (x + 1) / t)
		}
		ths.wait()
	}
	// the partitions in first-appearance order
	mut slots := []int{}
	for s in 0 .. int(gspan) {
		if first[s] >= 0 {
			slots << s
		}
	}
	// the comparing closure is released after the sort (fn_release, cx-core-code#330)
	slots_cmp := fn [first] (a &int, b &int) int {
		return if first[*a] < first[*b] { -1 } else if first[*a] > first[*b] { 1 } else { 0 }
	}
	slots.sort_with_compare(slots_cmp)
	fn_release(voidptr(slots_cmp))
	// the bucket starts: table_bucket of a row of each bucket index any cell holds
	mut brow := bfirsts[0]
	for x in 1 .. t {
		for b in 0 .. int(nb) {
			f := bfirsts[x][b]
			if f >= 0 && (brow[b] < 0 || f < brow[b]) {
				brow[b] = f
			}
		}
	}
	mut didx := []int{len: int(nb), init: -1}
	mut dtexts := []string{}
	for b in 0 .. int(nb) {
		if brow[b] < 0 {
			continue
		}
		ch, i := l.chunk_of(brow[b])
		start, key := table_bucket('resample', ch.col(jo).cell(i), every) or { return none }
		if key != (sc.bmin + b) * every {
			return none
		}
		sm := meta_unwrap(start)
		if !sm.is_scalar_node() || sm.scalar_kind() != .datetime_type {
			return none
		}
		didx[b] = dtexts.len
		dtexts << cx.scalar_value_str_public(sm.scalar_value())
	}
	// the answer's rows: each partition's buckets that hold a row, in time order
	mut rows_out := 0
	for c in cnt {
		if c > 0 {
			rows_out++
		}
	}
	mut gout := []i64{len: rows_out}
	mut dout := []i32{len: rows_out}
	mut aout := [][]f64{len: akeys.len}
	mut cout := [][]i64{len: akeys.len}
	for ai in 0 .. akeys.len {
		if amean[ai] {
			aout[ai] = []f64{len: rows_out}
		} else {
			cout[ai] = []i64{len: rows_out}
		}
	}
	table_res_rows(slots, int(nb), int(gspan), sc.gmin, cnt, sum, didx, amean, mut gout, mut dout, mut
		aout, mut cout)
	// the dictionary of bucket starts and the answer's chunks
	mut offs := []i32{len: dtexts.len + 1}
	mut bytes := []u8{}
	for di, s in dtexts {
		bytes << s.bytes()
		offs[di + 1] = i32(bytes.len)
	}
	if bytes.len == 0 {
		bytes << u8(0)
	}
	dict := cx.column_over(cx.ColumnOver{
		kind:   .utf8
		stype:  .datetime_type
		rows:   dtexts.len
		data:   offs.data
		data_n: offs.len * 4
		bytes:  bytes.data
		nbytes: offs[dtexts.len]
	})
	mut names := []string{}
	if jp >= 0 {
		names << part[0]
	}
	names << on
	names << akeys
	mut chunks := []&cx.Chunk{}
	mut at := 0
	for at < rows_out {
		end := if at + cx.chunk_rows_max < rows_out { at + cx.chunk_rows_max } else { rows_out }
		mut cols := []&cx.Column{}
		if jp >= 0 {
			cols << cx.column_of_ints(gout[at..end])
		}
		dslice := dout[at..end].clone()
		cols << cx.column_over(cx.ColumnOver{
			kind:   .dict
			stype:  .datetime_type
			width:  4
			rows:   end - at
			data:   dslice.data
			data_n: dslice.len * 4
			dict:   dict
		})
		for ai in 0 .. akeys.len {
			cols << if amean[ai] {
				cx.column_of_floats(aout[ai][at..end])
			} else {
				cx.column_of_ints(cout[ai][at..end])
			}
		}
		chunks << cx.chunk_over(names, cols, end - at) or { return none }
		at = end
	}
	if chunks.len == 0 {
		return none
	}
	g_table_column_runs++
	name := if m.element_head().name == arr_marker_name { arr_marker_name } else { seq_marker_name }
	return cx.mk_shaped_record_list(name, cx.list_of_chunks(chunks))
}
