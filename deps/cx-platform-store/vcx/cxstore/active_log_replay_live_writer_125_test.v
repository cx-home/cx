module cxstore

import os
import rand

// https://github.com/cx-home/v/issues/125 V11 beside https://github.com/cx-home/cx-platform-store/issues/211:
// an open walks the active log through a window and, when bytes follow the last whole record,
// looks at them a second time to tell a torn tail from damage. A read-only open may run beside
// a live writer, and the writer may act between the two looks. Neither thing it does is damage:
// (1) it seals the log and a new one takes the path — the second look read the NEW log at the
// old log's offset; (2) it finishes the record the walk stopped at, whole records after it —
// the second look found the record whole, and whole records after `good`. Both refused the open
// as "damage to committed records". Each is made here between the two looks, by hand.

fn rlw_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_live_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// rlw_log — a log of `n` objects of `size` bytes, one flush each; answers its path and the
// offset each flush ended at
fn rlw_log(dir string, n int, size int) (string, []int) {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.seed_index() or { panic(err) }
	mut ends := []int{}
	for _ in 0 .. n {
		b.put_object(rand.bytes(size) or { panic(err) }) or { panic(err) }
		b.flush_segment() or { panic(err) }
		ends << int(os.file_size(b.active_path()))
	}
	return b.active_path(), ends
}

// rlw_tail — the second look of a read-only open ('' or its refusal)
fn rlw_tail(dir string, path string, good int, mut w LogWindow) string {
	mut b := open_pack_object_backend(dir)
	b.set_read_only(true)
	b.active_replay_tail(path, good, mut w) or { return err.msg() }
	return ''
}

fn test_a_log_replaced_between_the_two_looks_is_not_damage() {
	dir, other := rlw_dir('old'), rlw_dir('new')
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(other) or {}
	}
	path, ends := rlw_log(dir, 3, 700)
	good := ends.last()
	// an append in progress: its head and 60,000 of its bytes
	mut old := os.read_bytes(path) or { panic(err) }
	old << [u8(0), 0, 0, 32, 0, 1, 0, 0]
	old << []u8{len: 60000, init: 0x41}
	os.write_file_array(path, old) or { panic(err) }
	mut w := log_window(path, []u8{}) or { panic('window') }
	defer {
		w.close()
	}
	assert w.whole_at(good) < 0
	// the writer seals that log; a new one, longer than `good`, takes its path
	npath, nends := rlw_log(other, 9, 901)
	assert nends.last() > good && nends.last() < old.len && good !in nends
	os.mv(npath, path) or { panic(err) }
	assert rlw_tail(dir, path, good, mut w) == ''
}

fn test_a_record_finished_between_the_two_looks_is_not_damage() {
	dir := rlw_dir('fin')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, ends := rlw_log(dir, 4, 700)
	whole := os.read_bytes(path) or { panic(err) }
	good := ends[1]
	// the third record's bytes are not all there yet; the fourth's are
	mut part := whole.clone()
	for i in good + 200 .. good + 300 {
		part[i] = 0
	}
	os.write_file_array(path, part) or { panic(err) }
	mut w := log_window(path, []u8{}) or { panic('window') }
	defer {
		w.close()
	}
	assert w.whole_at(good) < 0
	// the writer finishes it, in the same file
	os.write_file_array(path, whole) or { panic(err) }
	assert rlw_tail(dir, path, good, mut w) == ''
}

// the rule both looks are for stands: a bad record with whole records after it, nothing
// changing, is damage, and a read-only open refuses it too
fn test_a_bad_record_before_whole_ones_still_refuses_a_read_only_open() {
	dir := rlw_dir('bad')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, ends := rlw_log(dir, 4, 700)
	good := ends[1]
	mut d := os.read_bytes(path) or { panic(err) }
	d[good + 250] ^= 0x55
	os.write_file_array(path, d) or { panic(err) }
	mut w := log_window(path, []u8{}) or { panic('window') }
	defer {
		w.close()
	}
	assert rlw_tail(dir, path, good, mut w).contains('damage to committed records')
	assert os.read_bytes(path) or { panic(err) } == d
}
