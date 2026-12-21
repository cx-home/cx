module cxstore

import os

// https://github.com/cx-home/cx-platform-store/issues/207: a compaction's checkpoint renames a
// file (held_replaced), and from then until the next append the log's held descriptor does not
// answer reads. A read into the caller's buffer fell back to active_get there: a fresh
// allocation an object, so the pack write of a compaction before the log seals held a copy of
// each live blob until the next collection (65,638 B each, 8 of them at cb200's peak).

fn test_a_held_read_of_the_log_uses_the_callers_buffer_after_a_rename_207() {
	$if windows {
		return
	}
	d := os.join_path(os.temp_dir(), 'cx_log_heldread_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := open_pack_object_backend(d)
	be.set_active_seal(64 << 20)
	be.seed_index() or { panic(err) }
	mut keys := [][]u8{}
	mut want := [][]u8{}
	for i in 0 .. 4 {
		// the first is the longest: the buffer it sizes fits the others
		b := []u8{len: 60_000 - i * 1000, init: u8((index * 7 + i * 131) & 0xff)}
		keys << be.put_object(b) or { panic(err) }
		want << b
	}
	be.flush_with_refs('') or { panic(err) }
	assert be.active.len() == 4, 'the objects are not in the active log: the test does not read the path'
	mut held := []u8{}
	for replaced in [false, true] {
		if replaced {
			held_replaced()
		}
		first := be.get_object_load(keys[0], mut held) or { panic('read 0') }
		assert first == want[0]
		at := held.data
		for i in 0 .. 4 {
			got := be.get_object_load(keys[i], mut held) or { panic('read ${i}') }
			assert got == want[i], 'object ${i} reads other bytes (after a rename: ${replaced})'
			assert got.data == at, 'object ${i} was read into a fresh buffer (after a rename: ${replaced})'
		}
	}
}
