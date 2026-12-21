module cxstore

import os

// https://github.com/cx-home/cx-platform-store/issues/197: active_write_segment reads the
// active log through one window (SealLogWindow, seal_window bytes, as seal_write does since
// cx-platform-store#194), not mapped whole. The segment it writes holds every object of the
// log byte-equal — objects inside a window, objects that straddle one, and an object larger
// than the window — and after the log is reset each reads back from the segment, also after
// a reopen.

fn asw_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_segwin_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn asw_obj(i int, n int) []u8 {
	mut b := []u8{cap: n + 16}
	b << '[o i=${i}]'.bytes()
	for k in 0 .. n {
		b << u8((i * 37 + k * 11) & 0xff)
	}
	return b
}

fn test_a_segment_from_the_log_read_through_a_window_197() {
	d := asw_dir('w')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := open_pack_object_backend(d)
	be.set_active_seal(64 << 20)
	be.seed_index() or { panic(err) }
	mut keys := [][]u8{}
	mut want := [][]u8{}
	// 300 objects of 1.5 KB to 4.5 KB (several windows, some straddling one), then one of
	// 600 KB (past the window), then 20 more
	for i in 0 .. 321 {
		n := if i == 300 { 600 * 1024 } else { 1500 + (i * 97) % 3000 }
		o := asw_obj(i, n)
		keys << be.put_object(o) or { panic(err) }
		want << o
		if i % 40 == 39 {
			be.flush_with_refs_lin('', 'V\tdocs\tinsert\t${i}\n') or { panic(err) }
		}
	}
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\tend\n') or { panic(err) }
	assert be.active.len() == keys.len
	be.active_write_segment() or { panic(err) }
	be.active_reset() or { panic(err) }
	assert be.active.len() == 0
	for i, k in keys {
		got := be.get_object(k) or { panic('object ${i} not in the segment') }
		assert got == want[i], 'object ${i} differs'
	}
	re := open_pack_object_backend(d)
	for i, k in keys {
		got := re.get_object(k) or { panic('object ${i} not found after a reopen') }
		assert got == want[i], 'object ${i} differs after a reopen'
	}
}
