module cxstore

import os
import rand

// https://github.com/cx-home/cx-platform-store/issues/216: the bytes an open cuts from an unfinished
// flush are kept in `<log>.cut-<generation>-<offset>`. A cut does not change the generation, so a second
// unfinished flush at the same offset has the same name, and its open wrote over the first one's bytes,
// the only copy of those records.

const kct_blk = 4096

fn kct_open(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.set_level(.nosync)
	return b
}

fn kct_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx_kept216_${tag}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return dir
}

fn kct_sides(dir string) []string {
	mut s := (os.ls(dir) or { []string{} }).filter(it.contains('.cut-')).map(os.join_path(dir, it))
	s.sort()
	return s
}

fn kct_put(mut b PackObjectBackend, n int) ([][]u8, []int) {
	mut vs := [][]u8{}
	mut ends := []int{}
	for _ in 0 .. n {
		v := rand.bytes(700) or { panic(err) }
		b.put_object(v) or { panic(err) }
		b.flush_segment() or { panic(err) }
		vs << v
		ends << int(os.file_size(b.active_path()))
	}
	return vs, ends
}

// kct_lose — a power loss: zeros from `from` to its block's end, whole records after. The bytes an open
// will cut
fn kct_lose(path string, from int) []u8 {
	mut d := os.read_bytes(path) or { panic(err) }
	for i in from .. (from / kct_blk + 1) * kct_blk {
		d[i] = 0
	}
	os.write_file_array(path, d) or { panic(err) }
	return d[from..].clone()
}

fn kct_has(mut b PackObjectBackend, vs [][]u8, what string) {
	for i, v in vs {
		got := b.get_object(object_name(v)) or {
			assert false, '${what}: record ${i} is lost'
			return
		}
		assert got == v, what
	}
}

// kct_log — a closed log, its path, and the first end past two blocks with the records up to it
fn kct_log(dir string) (string, int, [][]u8) {
	mut b := kct_open(dir)
	b.seed_index() or { panic(err) }
	vs, ends := kct_put(mut b, 20)
	path := b.active_path()
	b.release()
	k := ends.index(ends.filter(it >= 2 * kct_blk + 100)[0])
	return path, ends[k], vs[..k + 1]
}

fn test_two_unfinished_flushes_at_one_offset_keep_the_bytes_of_both() {
	dir := kct_dir('two')
	defer {
		os.rmdir_all(dir) or {}
	}
	path, at, vs := kct_log(dir)
	mut cut := [][]u8{}
	for round in 0 .. 3 {
		cut << kct_lose(path, at)
		mut b := kct_open(dir)
		b.seed_index() or { panic('round ${round}: ${err.msg()}') }
		assert os.file_size(path) == u64(at), 'round ${round}: the log is cut at the same offset'
		kct_has(mut b, vs, 'round ${round}')
		// the next flushes start where the cut was, in the same generation
		kct_put(mut b, 10 + round)
		b.release()
	}
	sides := kct_sides(dir)
	kept := sides.map(os.read_bytes(it) or { panic(err) })
	for i, c in cut {
		assert c in kept, 'the bytes cut in round ${i} (${c.len} B) are in no kept file: ${sides.map(os.file_name(it))} of ${kept.map(it.len)} B'
	}
	assert sides.len == cut.len, '${sides}'
}

// an open that stops before the log is cut, and the one after it, cut the same bytes: one file, whole,
// also when the first copy reached the disk in part
fn test_the_same_cut_again_keeps_one_whole_file() {
	for part in [false, true] {
		dir := kct_dir('again')
		path, at, vs := kct_log(dir)
		cut := kct_lose(path, at)
		mut b := kct_open(dir)
		b.cut_stop = 1
		mut stopped := false
		b.seed_index() or { stopped = true }
		b.release()
		assert stopped
		mut sides := kct_sides(dir)
		assert sides.len == 1
		if part {
			os.write_file_array(sides[0], cut[..cut.len / 2]) or { panic(err) }
		}
		mut c := kct_open(dir)
		c.seed_index() or { panic(err) }
		kct_has(mut c, vs, 'part ${part}')
		c.release()
		sides = kct_sides(dir)
		assert sides.len == 1, 'part ${part}: ${sides}'
		assert os.read_bytes(sides[0]) or { panic(err) } == cut, 'part ${part}'
		assert os.file_size(path) == u64(at)
		os.rmdir_all(dir) or {}
	}
}
