module arrow

import cx

// zerocopy_check.v — the round trip cx-core-data#78 closes on: a list exported and imported back
// reads the same buffers (pointer equality across the boundary), answers the same records, and
// the producer's arrays are released once the imported columns are collected. The arrow module's
// test (zerocopy_test.v) and cx-core-code's data-bin-arrow runner both run it.

fn zc_check_list(rows int) &cx.ShapedRecordList {
	sh := cx.mk_map_shape_strings(['id', 'k', 'v', 'f', 'u', 'b']) or { panic('shape') }
	mut b := cx.new_record_list_builder()
	for i in 0 .. rows {
		b.push_record(cx.mk_shaped_map(sh, [cx.mk_int(i64(i % 97)),
			cx.mk_string('k${i % 10}'), cx.mk_int(i64(i) * 1000003),
			cx.mk_float(f64(i) * 0.25), cx.mk_string('u-${i}'),
			cx.mk_bool(i % 3 == 0)]))
	}
	return b.finish()
}

// zc_round_trip_check answers a line of what it checked, or the first difference.
pub fn zc_round_trip_check(rows int) !string {
	l := zc_check_list(rows)
	mut stream := C.ArrowArrayStream{}
	copies := export_list(l, &stream)!
	l2 := import_stream(&stream)!
	if l2.len() != l.len() || l2.chunks.len != l.chunks.len {
		return error('round trip: ${l2.len()} records in ${l2.chunks.len} chunks, not ${l.len()} in ${l.chunks.len}')
	}
	mut same := 0
	for k, ch in l.chunks {
		ch2 := l2.chunks[k]
		for j in 0 .. ch.col_count() {
			a := ch.col(j)
			c := ch2.col(j)
			if !c.is_foreign() {
				return error('round trip: chunk ${k} field ${j} is not read over the producer\'s buffers')
			}
			if a.kind() == .dict {
				da := a.dictionary() or { return error('no dictionary') }
				dc := c.dictionary() or { return error('the import lost the dictionary') }
				if da.values_ptr() != dc.values_ptr() || da.bytes_ptr() != dc.bytes_ptr() {
					return error('round trip: chunk ${k} field ${j}: the dictionary was copied')
				}
			}
			if a.width() == c.width() || a.kind() !in [cx.ColKind.integer, .dict] {
				if a.values_ptr() != c.values_ptr() {
					return error('round trip: chunk ${k} field ${j} (${a.kind()}): a copy, not the producer\'s buffer')
				}
				same++
			}
			if a.kind() == .utf8 && a.bytes_ptr() != c.bytes_ptr() {
				return error('round trip: chunk ${k} field ${j}: the bytes were copied')
			}
		}
		for i in [0, ch.rows / 2, ch.rows - 1] {
			ra := cx.cx_node_canonical(ch.record(i))!
			rb := cx.cx_node_canonical(ch2.record(i))!
			if ra != rb {
				return error('round trip: chunk ${k} record ${i}: ${rb} is not ${ra}')
			}
		}
	}
	held := held_arrays()
	return 'zero-copy round trip: ${l.len()} records, ${l.chunks.len} chunks, ${same} buffers read in place, ${copies} widened, ${held} imported arrays held'
}

// zc_release_check drops an imported list and answers whether its arrays (and the exporter's
// holds) are released once it is collected.
pub fn zc_release_check() !string {
	return zc_release_probe(false, false)
}

// zc_release_probe is zc_release_check with two hooks for its test (cx-core-data#100): `reuse`
// makes columns after the collection and keeps them while the check judges, so the dropped
// columns' slots can hold other live objects; `pin` roots the dropped list, which the check must
// still report as left.
fn zc_release_probe(reuse bool, pin bool) !string {
	$if !vgc ? {
		return 'release: not probed (no collector in this build: imported arrays are kept)'
	}
	// imports dropped before this check are released first, and the check judges the arrays this
	// import added, by name: a count of every held import let an older one, released in the same
	// pass, stand in for one of this import's left held
	gc_collect()
	release_collected()
	before := zc_held_ids()
	before_exports := held_exports()
	pinned := zc_import_and_drop(70000, pin)
	mine := zc_held_ids().filter(it !in before)
	// the collector roots the blocks its allocator is still carving (the per-thread cursors), and
	// the newest import's last columns sit in them until more is allocated: move past them first
	zc_churn()
	gc_collect()
	fill := if reuse { zc_fill_columns(4096) } else { []&cx.Column{} }
	release_collected()
	held := zc_held_ids()
	left := mine.filter(it in held)
	after_exports := held_exports()
	zc_keep(fill)
	if pinned != 0 {
		zc_unroot(voidptr(~pinned))
	}
	if mine.len == 0 {
		return error('release: the import added no held array to judge')
	}
	if left.len > 0 || after_exports > before_exports {
		return error('release: ${left.len} imported arrays and ${after_exports - before_exports} exported holds left after the list was collected')
	}
	return 'release: ${mine.len} imported arrays released once their columns were collected'
}

// zc_held_ids names each held import by its number (an array's address is reused once freed).
fn zc_held_ids() []u64 {
	zc_init()
	g_zc_mu.@lock()
	defer {
		g_zc_mu.unlock()
	}
	return g_zc_imports.map(it.seq)
}

// zc_churn allocates and drops objects of each small size class and columns, so no allocator
// cursor still points into the blocks the dropped import was carved from.
@[noinline]
fn zc_churn() {
	mut n := 0
	for size in [8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 384, 512, 768, 1024, 2048] {
		for _ in 0 .. 64 {
			b := []u8{len: size}
			n += b.len
		}
	}
	for _ in 0 .. 64 {
		c := cx.column_over(cx.ColumnOver{
			kind:  .integer
			stype: .int_type
			width: 8
		})
		n += c.len()
	}
	if n < 0 {
		panic('zc_churn')
	}
}

// zc_import_and_drop imports `rows` records and drops them. With `pin` it roots the imported list
// first and answers its address complemented (no word on the stack reads as a pointer to it).
@[noinline]
fn zc_import_and_drop(rows int, pin bool) usize {
	l := zc_check_list(rows)
	mut stream := C.ArrowArrayStream{}
	export_list(l, &stream) or { return 0 }
	l2 := import_stream(&stream) or { return 0 }
	if l2.len() != rows {
		panic('import_and_drop: ${l2.len()} records')
	}
	if pin {
		zc_root(l2)
		return ~usize(voidptr(l2))
	}
	return 0
}

// zc_fill_columns makes `n` one-row columns over one buffer: as many objects of a column's size
// as the collector has slots to give, so the slots a dropped import's columns had are reused.
@[noinline]
fn zc_fill_columns(n int) []&cx.Column {
	buf := []i64{len: 1}
	mut out := []&cx.Column{cap: n}
	for _ in 0 .. n {
		out << cx.column_over(cx.ColumnOver{
			kind:   .integer
			stype:  .int_type
			width:  8
			rows:   1
			data:   buf.data
			data_n: 8
		})
	}
	return out
}

// zc_keep holds `cols` live up to this call.
@[noinline]
fn zc_keep(cols []&cx.Column) {
	if cols.len < 0 {
		panic('zc_keep')
	}
}

// zc_ipc_check writes a list as an Arrow IPC file, maps it back and answers what it checked: the
// records are the list's, and the columns read the mapping in place.
pub fn zc_ipc_check(path string, rows int) !string {
	l := zc_check_list(rows)
	size := write_ipc_file(l, path)!
	m := map_ipc_file(path)!
	if m.len() != l.len() {
		return error('ipc: ${m.len()} records mapped, not ${l.len()}')
	}
	mut checked := 0
	for k, ch in l.chunks {
		ch2 := m.chunks[k]
		for j in 0 .. ch2.col_count() {
			if !ch2.col(j).is_foreign() {
				return error('ipc: chunk ${k} field ${j} is not read in place')
			}
		}
		for i in [0, ch.rows / 3, ch.rows - 1] {
			ra := cx.cx_node_canonical(ch.record(i))!
			rb := cx.cx_node_canonical(ch2.record(i))!
			if ra != rb {
				return error('ipc: chunk ${k} record ${i}: ${rb} is not ${ra}')
			}
			checked++
		}
	}
	return 'ipc: ${l.len()} records written (${size} bytes) and mapped back in place, ${checked} records compared'
}
