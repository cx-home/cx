module arrow

import cx
import os

fn test_a_list_exported_and_imported_back_reads_the_same_buffers() {
	line := zc_round_trip_check(150000) or { panic(err.msg()) }
	assert line.contains('150000 records')
	assert line.contains(' 0 widened')
}

fn test_imported_arrays_are_released_once_their_columns_are_collected() {
	release_check := zc_release_check() or { panic(err.msg()) }
	assert release_check.starts_with('release:')
}

// cx-core-data#100: a dropped import is released though the collector has since handed its
// columns' slots to other live objects — a slot's alloc bit is not the column's identity.
fn test_an_import_whose_column_slots_now_hold_other_columns_is_released() {
	line := zc_release_probe(true, false) or { panic(err.msg()) }
	assert line.starts_with('release:')
}

// ... and the check still reports a list that something really keeps.
fn test_an_import_a_root_keeps_is_reported_left() {
	$if vgc ? {
		if line := zc_release_probe(false, true) {
			assert false, 'a rooted list read as released: ${line}'
		} else {
			assert err.msg().contains('left after the list was collected'), err.msg()
		}
	}
}

// cx-core-data#100 (design-data100a S2): the dropped import's column slots refilled by columns over
// the SAME buffer (the exporter's list kept: export is in place, so a host can hand the same table
// again) — a buffer address is not the column's identity either. Control: a fill over another buffer.
@[noinline]
fn zc_twin_import_drop(l &cx.ShapedRecordList) usize {
	mut stream := C.ArrowArrayStream{}
	export_list(l, &stream) or { panic(err.msg()) }
	l2 := import_stream(&stream) or { panic(err.msg()) }
	if l2.len() != l.len() {
		panic('twin: ${l2.len()} records')
	}
	return ~usize(l2.chunks[0].col(0).values_ptr())
}

@[noinline]
fn zc_twin_fill(n int, data voidptr) []&cx.Column {
	mut out := []&cx.Column{cap: n}
	for _ in 0 .. n {
		out << cx.column_over(cx.ColumnOver{
			kind:   .integer
			stype:  .int_type
			width:  8
			rows:   1
			data:   data
			data_n: 8
		})
	}
	return out
}

fn zc_twin_run(same bool) (int, int) {
	l := zc_check_list(70000)
	gc_collect()
	release_collected()
	bi := held_arrays()
	be := held_exports()
	p := zc_twin_import_drop(l)
	zc_churn()
	gc_collect()
	other := []i64{len: 1}
	fill := if same { zc_twin_fill(4096, voidptr(~p)) } else { zc_twin_fill(4096, other.data) }
	release_collected()
	ai := held_arrays()
	ae := held_exports()
	zc_keep(fill)
	if l.len() != 70000 || other.len != 1 {
		panic('twin keep')
	}
	return ai - bi, ae - be
}

fn test_an_import_whose_slots_hold_columns_over_another_buffer_is_released() {
	$if vgc ? {
		li, le := zc_twin_run(false)
		assert li == 0 && le == 0, 'left: ${li} imported arrays, ${le} exported holds'
	}
}

fn test_an_import_whose_slots_hold_columns_over_its_own_buffer_is_released() {
	$if vgc ? {
		li, le := zc_twin_run(true)
		assert li == 0 && le == 0, 'left: ${li} imported arrays, ${le} exported holds'
	}
}

// cx-core-data#100 (design-data100c): the collector frees a column's whole span and the allocator
// carves it again for another size class. The column's address is then inside a live object that
// is no column, and bytes of the old column past that object still read. The registry believes
// only the first word of an allocated scan slot: its present occupant wrote it. Entries made by
// hand, so the cases do not wait on the collector's timing.
const zc_hand_stamp = usize(0x9E3779B97F4A7C15) * 77

fn zc_hand_entry(addr usize, stamp usize) ZcImport {
	return ZcImport{
		seq:   999999
		cols:  [~addr]
		marks: [~stamp]
	}
}

fn test_a_noscan_slot_holding_old_stamp_bytes_is_not_the_column() {
	$if vgc ? {
		mut buf := []u8{len: 1024}
		for w in 0 .. 1024 / 8 {
			unsafe {
				*(&usize(voidptr(&u8(buf.data) + w * 8))) = zc_hand_stamp
			}
		}
		alive := zc_import_alive(zc_hand_entry(usize(buf.data), zc_hand_stamp))
		assert buf.len == 1024
		assert !alive, 'a noscan buffer read as the dropped column'
	}
}

fn test_a_scan_slot_with_old_stamp_bytes_past_its_first_word_is_not_the_column() {
	$if vgc ? {
		mut buf := []voidptr{len: 128}
		for w in 1 .. 128 {
			buf[w] = voidptr(zc_hand_stamp)
		}
		alive := zc_import_alive(zc_hand_entry(usize(buf.data), zc_hand_stamp))
		assert buf.len == 128
		assert !alive, 'a scan buffer with stale bytes read as the dropped column'
	}
}

fn test_a_live_column_is_still_left() {
	$if vgc ? {
		one := []i64{len: 1}
		c := cx.column_over(cx.ColumnOver{
			kind:   .integer
			stype:  .int_type
			width:  8
			rows:   1
			data:   one.data
			data_n: 8
		})
		a := usize(voidptr(c))
		alive := zc_import_alive(zc_hand_entry(a, cx.column_over_mark_at(a)))
		assert c.len() == 1 && one.len == 1
		assert alive, 'a live column read as collected'
	}
}

fn test_a_list_written_as_an_ipc_file_maps_back_in_place() {
	path := os.join_path(os.temp_dir(), 'cx-zc-ipc-${os.getpid()}.arrow')
	defer {
		os.rm(path) or {}
	}
	line := zc_ipc_check(path, 140000) or { panic(err.msg()) }
	assert line.contains('140000 records')
}

fn test_an_ipc_file_of_an_unmapped_type_is_refused_by_name() {
	path := os.join_path(os.temp_dir(), 'cx-zc-ipc-bad-${os.getpid()}.arrow')
	defer {
		os.rm(path) or {}
	}
	os.write_file(path, 'ARROW1\0\0not a file ARROW1') or { panic(err) }
	map_ipc_file(path) or {
		assert err.msg().starts_with('arrow ipc:')
		return
	}
	assert false
}
