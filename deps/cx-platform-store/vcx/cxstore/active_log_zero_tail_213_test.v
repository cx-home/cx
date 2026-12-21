module cxstore

import os
import rand

// https://github.com/cx-home/cx-platform-store/issues/213: at `background` the store's flusher writes zeros
// past the active log's end, and commits overwrite them (a write into space never written before waits
// for the device flush beside it; one into space written before does not). The file's length is then no
// longer the log's end. These are the rules that follow: what an open does with the zeros, what a power
// loss may leave between records, what a reader beside the writer may see, and how the writer and the
// zeroing share the file.

fn zat_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_zah213_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn zat_open(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.seed_index() or { panic(err) }
	return b
}

fn zat_put(mut b PackObjectBackend, size int) []u8 {
	v := rand.bytes(size) or { panic(err) }
	b.put_object(v) or { panic(err) }
	b.flush_segment() or { panic(err) }
	return v
}

// zat_log — a closed log of `n` objects of `size` bytes, one flush each: path, ends, objects
fn zat_log(dir string, n int, size int) (string, []int, [][]u8) {
	mut b := zat_open(dir)
	mut ends := []int{}
	mut vs := [][]u8{}
	for _ in 0 .. n {
		vs << zat_put(mut b, size)
		ends << int(os.file_size(b.active_path()))
	}
	p := b.active_path()
	b.release()
	return p, ends, vs
}

fn zat_zero_tail(path string, n int) {
	mut d := os.read_bytes(path) or { panic(err) }
	d << []u8{len: n}
	os.write_file_array(path, d) or { panic(err) }
}

fn zat_has_all(mut b PackObjectBackend, vs [][]u8) bool {
	for v in vs {
		got := b.get_object(object_name(v)) or { return false }
		if got != v {
			return false
		}
	}
	return true
}

fn zat_sides(dir string) int {
	return (os.ls(dir) or { []string{} }).filter(it.contains('.cut-')).len
}

// ── what an open does with the zeros ───────────────────────────────────────

fn test_a_writable_open_takes_the_zeros_off_and_appends_go_on_after_the_last_record() {
	dir := zat_dir('tail')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, ends, mut vs := zat_log(dir, 5, 700)
	zat_zero_tail(path, 1 << 20)
	ino := os.stat(path) or { panic(err) }.inode
	mut b := zat_open(dir)
	assert os.file_size(path) == u64(ends.last())
	// cut in place: the records are not written again to take zeros off
	assert os.stat(path) or { panic(err) }.inode == ino
	assert zat_sides(dir) == 0
	assert zat_has_all(mut b, vs)
	vs << zat_put(mut b, 700)
	b.release()
	mut c := zat_open(dir)
	assert zat_has_all(mut c, vs)
	c.release()
}

fn test_a_read_only_open_leaves_the_zeros() {
	dir := zat_dir('ro')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, ends, vs := zat_log(dir, 5, 700)
	zat_zero_tail(path, 300000)
	mut b := open_pack_object_backend(dir)
	b.set_read_only(true)
	b.set_active_seal(1 << 20)
	b.seed_index() or { panic(err) }
	assert zat_has_all(mut b, vs)
	assert os.file_size(path) == u64(ends.last() + 300000)
}

// ── what a power loss may leave ────────────────────────────────────────────

// a block's older durable form: records up to one flush, then the zeros it was made with. The block
// after it was written later and reached the device; this one's newer form did not.
fn test_a_block_left_at_its_older_form_is_an_unfinished_flush() {
	dir := zat_dir('stale')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, ends, vs := zat_log(dir, 30, 700)
	mut d := os.read_bytes(path) or { panic(err) }
	// the first record that starts in block 2, zero from there to the block's end: under 4,096 bytes,
	// so no whole zero block lies in the bad span
	k := ends.index(ends.filter(it >= 2 * 4096 + 100)[0])
	good := ends[k]
	stop := (good / 4096 + 1) * 4096
	assert stop - good < 4096 && stop - good > 64
	for i in good .. stop {
		d[i] = 0
	}
	d << []u8{len: 50000}
	os.write_file_array(path, d) or { panic(err) }
	mut b := zat_open(dir)
	assert zat_has_all(mut b, vs[..k + 1])
	assert os.file_size(path) == u64(good)
	assert zat_sides(dir) == 1, 'the bytes cut are kept'
	b.release()
}

fn test_damage_to_a_committed_record_still_refuses_with_zeros_after_the_log() {
	dir := zat_dir('damage')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, ends, _ := zat_log(dir, 30, 700)
	mut d := os.read_bytes(path) or { panic(err) }
	d[ends[10] + 300] ^= 0x55
	d << []u8{len: 50000}
	os.write_file_array(path, d) or { panic(err) }
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	mut msg := ''
	b.seed_index() or { msg = err.msg() }
	assert msg.contains('damage to committed records'), msg
	assert os.read_bytes(path) or { panic(err) } == d
}
