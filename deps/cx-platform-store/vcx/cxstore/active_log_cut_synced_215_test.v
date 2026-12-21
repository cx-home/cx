module cxstore

import os
import rand

// https://github.com/cx-home/cx-platform-store/issues/215: the open's cut of the log, and a power
// loss played between its steps. The open stops after a step (`cut_stop`), and each file the cut wrote
// and did not flush is left empty, as a power loss may leave it. The next open must hold every flushed
// record, and the cut bytes of an unfinished flush must be in their file once the log no longer has
// them. Before, neither the new log nor the kept bytes were flushed: a loss after the rename left the
// log's name on an empty file, the old log gone.

const zct_blk = 4096

fn zct_open(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.set_level(.nosync)
	return b
}

fn zct_sides(dir string) []string {
	return (os.ls(dir) or { []string{} }).filter(it.contains('.cut-')).map(os.join_path(dir, it))
}

// zct_log — a closed log of 20 records that the next open cuts: its path, the records, each one's
// end, the last record the cut keeps, and the file's bytes
fn zct_log(dir string, unfinished bool) (string, [][]u8, []int, int, []u8) {
	mut b := zct_open(dir)
	b.seed_index() or { panic(err) }
	path := b.active_path()
	mut vs := [][]u8{}
	mut ends := []int{}
	for _ in 0 .. 20 {
		v := rand.bytes(700) or { panic(err) }
		b.put_object(v) or { panic(err) }
		b.flush_segment() or { panic(err) }
		vs << v
		ends << int(os.file_size(path))
	}
	b.release()
	mut d := os.read_bytes(path) or { panic(err) }
	mut k := 19
	if unfinished {
		// the block of record k + 1 left at its older form, whole records after it
		k = ends.index(ends.filter(it >= 2 * zct_blk + 100)[0])
		for i in ends[k] .. (ends[k] / zct_blk + 1) * zct_blk {
			d[i] = 0
		}
	} else {
		d << [u8(0), 0, 0, 32, 0, 0, 2, 188, 9, 9]
	}
	os.write_file_array(path, d) or { panic(err) }
	return path, vs, ends, k, d
}

fn zct_dir() string {
	dir := os.join_path(os.temp_dir(), 'cx_cut215_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

// zct_whole — the next open holds every flushed record, the log ends at the last, and an unfinished
// flush's cut bytes are in their file
fn zct_whole(dir string, what string, path string, vs [][]u8, ends []int, k int, d []u8, unfinished bool) {
	mut e := zct_open(dir)
	e.seed_index() or { panic('${what}: the next open: ${err.msg()}') }
	for i in 0 .. k + 1 {
		assert (e.get_object(object_name(vs[i])) or { panic('${what}: record ${i} is lost') }) == vs[i]
	}
	e.release()
	assert os.file_size(path) == u64(ends[k]), what
	if unfinished {
		sides := zct_sides(dir)
		assert sides.len == 1, what
		assert os.read_bytes(sides[0]) or { panic(err) } == d[ends[k]..], '${what}: the kept bytes'
	}
}

// zct_play — a log cut at an open that stops after step `stop` (0: runs through)
fn zct_play(stop int, unfinished bool) {
	what := 'stop ${stop}, unfinished flush ${unfinished}'
	dir := zct_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	path, vs, ends, k, d := zct_log(dir, unfinished)
	mut c := zct_open(dir)
	c.cut_stop = stop
	sync_by_file_begin()
	mut stopped := false
	c.seed_index() or { stopped = err.msg().contains('stopped at step') }
	synced := sync_by_file_end().keys()
	c.release()
	assert stopped == (stop > 0), what
	if stop == 0 {
		assert synced.any(it.ends_with(' ' + sync_file_class(dir))), '${what}: the directory was not flushed: ${synced}'
	}
	// the power loss
	if !synced.any(it.contains('.cut-')) {
		for s in zct_sides(dir) {
			os.write_file(s, '') or { panic(err) }
		}
	}
	if !synced.any(it.ends_with(' ' + pack_active_name + '.tmp')) {
		written := if stop == 2 { path + '.tmp' } else { path }
		if stop != 1 {
			os.write_file(written, '') or { panic(err) }
		}
	}

	zct_whole(dir, what, path, vs, ends, k, d, unfinished)
}

// zct_short — a write of the cut comes out a byte short (a full disk; `short`: 1 the kept bytes, 2 the
// new log). The open refuses and leaves the log as it was
fn zct_short(short int, unfinished bool) {
	what := 'short ${short}, unfinished flush ${unfinished}'
	dir := zct_dir()
	defer {
		os.rmdir_all(dir) or {}
	}
	path, vs, ends, k, d := zct_log(dir, unfinished)
	mut c := zct_open(dir)
	c.cut_short = short
	mut msg := ''
	c.seed_index() or { msg = err.msg() }
	c.release()
	if msg == '' {
		// what the next open has to work with, said before it fails
		eprintln('${what}: the open took a short file: the log is ${os.file_size(path)} B, its records end at ${ends[k]}')
	} else {
		assert os.read_bytes(path) or { panic(err) } == d, '${what}: the log is not left as it was'
		assert !os.exists(path + '.tmp'), what
	}
	zct_whole(dir, what, path, vs, ends, k, d, unfinished)
	assert msg.contains('bytes'), '${what}: the open did not refuse: "${msg}"'
}

fn test_a_short_write_of_a_torn_tails_cut_refuses_the_open_and_keeps_the_log() {
	zct_short(2, false)
}

fn test_a_short_write_of_an_unfinished_flushs_cut_refuses_the_open_and_keeps_the_log() {
	zct_short(1, true)
	zct_short(2, true)
}

fn test_a_power_loss_between_the_steps_of_a_torn_tails_cut_loses_no_flushed_record() {
	for stop in [2, 3, 0] {
		zct_play(stop, false)
	}
}

fn test_a_power_loss_between_the_steps_of_an_unfinished_flushs_cut_loses_no_flushed_record() {
	for stop in [1, 2, 3, 0] {
		zct_play(stop, true)
	}
}
