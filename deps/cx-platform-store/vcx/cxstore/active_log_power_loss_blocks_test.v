module cxstore

import os
import rand

// https://github.com/cx-home/cx-platform-store/issues/214: a power loss, played
// against the rule of https://github.com/cx-home/cx-platform-store/issues/177. At
// `background` and `none` the commits since the last device flush are in the page cache, and the
// device may hold any version of each 4,096-byte block written since then, in any mix. Whatever mix is
// left, the open must take the log (never "damage to committed records"), hold every record the flush
// covered, and hold a prefix of what was written after it. A block left at its older form reads zeros from
// the first record it lacks to its end: under 4,096 of them, so the bad span held no whole zero block and
// the open refused a store that had lost nothing it promised (33 of these 400 logs).

const zpl_blk = 4096

fn zpl_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_plb_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn zpl_open(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.set_level(.nosync) // the device is played below
	return b
}

fn zpl_put(mut b PackObjectBackend, size int) []u8 {
	v := rand.bytes(size) or { panic(err) }
	b.put_object(v) or { panic(err) }
	b.flush_segment() or { panic(err) }
	return v
}

fn zpl_play(seed u32) (int, int) {
	rand.seed([seed, u32(213)])
	dir := zpl_dir('w')
	lost := zpl_dir('l')
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(lost) or {}
	}
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	mut vs := [][]u8{}
	max := [300, 1500, 9000][int(seed % 3)]
	for _ in 0 .. 1 + rand.intn(30) or { 0 } {
		vs << zpl_put(mut b, 1 + rand.intn(max) or { 0 })
	}
	// the device flush: from here on, what each append left in the cache
	path := b.active_path()
	flushed := vs.len
	mut images := [os.read_bytes(path) or { panic(err) }]
	for _ in 0 .. 1 + rand.intn(20) or { 0 } {
		vs << zpl_put(mut b, 1 + rand.intn(max) or { 0 })
		images << os.read_bytes(path) or { panic(err) }
	}
	b.release()
	n := images.last().len
	mut d := []u8{len: n}
	for at := 0; at < n; at += zpl_blk {
		im := images[rand.intn(images.len) or { 0 }]
		end := if at + zpl_blk < n { at + zpl_blk } else { n }
		for i in at .. end {
			d[i] = if i < im.len { im[i] } else { u8(0) }
		}
	}
	os.write_file_array(os.join_path(lost, pack_active_name), d) or { panic(err) }
	mut c := zpl_open(lost)
	c.seed_index() or { panic('seed ${seed}: the open refused: ${err.msg()}') }
	mut have := 0
	for have < vs.len {
		got := c.get_object(object_name(vs[have])) or { break }
		assert got == vs[have]
		have++
	}
	assert have >= flushed, 'seed ${seed}: ${have} records, ${flushed} were flushed'
	for i in have .. vs.len {
		if _ := c.get_object(object_name(vs[i])) {
			assert false, 'seed ${seed}: record ${i} is there, ${have} is not'
		}
	}
	// the log goes on
	w := zpl_put(mut c, 700)
	c.release()
	mut e := zpl_open(lost)
	e.seed_index() or { panic(err) }
	assert (e.get_object(object_name(w)) or { panic('the record after the loss') }) == w
	assert have == 0
		|| (e.get_object(object_name(vs[have - 1])) or { panic('last kept') }) == vs[have - 1]
	e.release()
	return have - flushed, vs.len - flushed
}

fn test_whatever_blocks_a_power_loss_leaves_the_log_opens_with_what_was_flushed() {
	mut kept, mut made := 0, 0
	for s in 0 .. 400 {
		k, m := zpl_play(u32(s))
		kept += k
		made += m
	}
	println('power loss blocks: 400 logs, ${kept} of ${made} unflushed records kept, every flushed one')
}

// one such block by itself: zero from a record's start to its block's end, whole records after it
fn test_a_block_left_at_its_older_form_is_cut_and_its_bytes_are_kept() {
	dir := zpl_dir('one')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	mut vs := [][]u8{}
	mut ends := []int{}
	for _ in 0 .. 30 {
		vs << zpl_put(mut b, 700)
		ends << int(os.file_size(b.active_path()))
	}
	path := b.active_path()
	b.release()
	mut d := os.read_bytes(path) or { panic(err) }
	k := ends.index(ends.filter(it >= 2 * zpl_blk + 100)[0])
	good := ends[k]
	stop := (good / zpl_blk + 1) * zpl_blk
	assert stop - good > 64 && stop - good < zpl_blk
	for i in good .. stop {
		d[i] = 0
	}
	os.write_file_array(path, d) or { panic(err) }
	mut c := zpl_open(dir)
	c.seed_index() or { panic(err) }
	for v in vs[..k + 1] {
		assert (c.get_object(object_name(v)) or { panic('a record before the block') }) == v
	}
	assert os.file_size(path) == u64(good)
	sides := (os.ls(dir) or { []string{} }).filter(it.contains('.cut-'))
	assert sides.len == 1
	assert os.read_bytes(os.join_path(dir, sides[0])) or { panic(err) } == d[good..]
	c.release()
}

// one byte of it not zero: damage, and the open refuses
fn test_a_bad_record_with_a_byte_left_in_the_block_still_refuses() {
	dir := zpl_dir('byte')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	mut ends := []int{}
	for _ in 0 .. 30 {
		zpl_put(mut b, 700)
		ends << int(os.file_size(b.active_path()))
	}
	path := b.active_path()
	b.release()
	mut d := os.read_bytes(path) or { panic(err) }
	good := ends.filter(it >= 2 * zpl_blk + 100)[0]
	stop := (good / zpl_blk + 1) * zpl_blk
	for i in good .. stop {
		d[i] = 0
	}
	d[stop - 1] = 7
	os.write_file_array(path, d) or { panic(err) }
	mut c := zpl_open(dir)
	mut msg := ''
	c.seed_index() or { msg = err.msg() }
	assert msg.contains('damage to committed records'), msg
	assert os.read_bytes(path) or { panic(err) } == d
}

// zpl_log — a log whose record `rec(i)` starts `s` bytes before the end of its third block, whole
// object records before and after it: the log's bytes, the record's start, and the objects before it.
// The healthy log opens (asserted here), so what a test then does to it is all that is wrong with it.
fn zpl_log(dir string, s int, rec []u8) ([]u8, int, [][]u8) {
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	mut before := [][]u8{}
	for _ in 0 .. 10 {
		before << zpl_put(mut b, 700)
	}
	path := b.active_path()
	b.release()
	mut d := os.read_bytes(path) or { panic(err) }
	good := 3 * zpl_blk - s
	pad := rand.bytes(good - d.len - 44) or { panic(err) } // 8 of lengths, 32 of key, 4 of crc
	before << pad
	d << pack_active_record(KeyedPayload{ key: object_name(pad), blob: pad })
	assert d.len == good
	d << rec
	for _ in 0 .. 10 {
		v := rand.bytes(700) or { panic(err) }
		d << pack_active_record(KeyedPayload{ key: object_name(v), blob: v })
	}
	os.write_file_array(path, d) or { panic(err) }
	mut c := zpl_open(dir)
	c.seed_index() or { panic('the healthy log, ${s} bytes: ${err.msg()}') }
	c.release()
	assert os.read_bytes(path) or { panic(err) } == d
	return d, good, before
}

fn zpl_object() []u8 {
	v := rand.bytes(700) or { panic(err) }
	return pack_active_record(KeyedPayload{ key: object_name(v), blob: v })
}

fn zpl_refuses(dir string, d []u8, what string) {
	path := os.join_path(dir, pack_active_name)
	os.write_file_array(path, d) or { panic(err) }
	mut c := zpl_open(dir)
	mut msg := ''
	c.seed_index() or { msg = err.msg() }
	assert msg.contains('damage to committed records'), '${what}: the open answered "${msg}"'
	assert os.read_bytes(path) or { panic(err) } == d, '${what}: the log changed'
	assert !(os.ls(dir) or { []string{} }).any(it.contains('.cut-')), what
}

// A record's lengths are big-endian, so an object record starts with three zero bytes. One that starts
// in the last 1 to 3 bytes of a block is zero to the block's end when nothing is wrong: a byte flipped
// elsewhere in it is damage, not a block at its older form (which reads the same there).
fn test_a_damaged_object_record_that_starts_at_a_blocks_end_refuses() {
	for s in 1 .. 4 {
		dir := zpl_dir('obj${s}')
		mut d, good, _ := zpl_log(dir, s, zpl_object())
		d[good + 300] ^= 1
		zpl_refuses(dir, d, 'an object record ${s} bytes before a block end')
		os.rmdir_all(dir) or {}
	}
}

// a refs record's key length is 0: zero to the block's end from up to 7 bytes before it
fn test_a_damaged_refs_record_that_starts_at_a_blocks_end_refuses() {
	lines := 'R a/b 0123456789abcdef\n'.repeat(4)
	for s in 1 .. 8 {
		dir := zpl_dir('refs${s}')
		mut d, good, _ := zpl_log(dir, s, pack_active_refs_record(lines, false))
		d[good + 30] ^= 1
		zpl_refuses(dir, d, 'a refs record ${s} bytes before a block end')
		os.rmdir_all(dir) or {}
	}
}

// the power loss that reads most like it: an object record, 4 bytes or more of it in a block left at
// its older form. Nothing flushed is lost, and the open cuts it
fn test_an_object_record_that_starts_at_the_end_of_an_older_block_is_cut() {
	for s in 4 .. 12 {
		dir := zpl_dir('old${s}')
		mut d, good, before := zpl_log(dir, s, zpl_object())
		for i in good .. good + s {
			d[i] = 0
		}
		path := os.join_path(dir, pack_active_name)
		os.write_file_array(path, d) or { panic(err) }
		mut c := zpl_open(dir)
		c.seed_index() or { panic('${s} bytes: ${err.msg()}') }
		for v in before {
			assert (c.get_object(object_name(v)) or { panic('a record before the block') }) == v
		}
		assert os.file_size(path) == u64(good)
		sides := (os.ls(dir) or { []string{} }).filter(it.contains('.cut-'))
		assert sides.len == 1
		assert os.read_bytes(os.join_path(dir, sides[0])) or { panic(err) } == d[good..]
		c.release()
		os.rmdir_all(dir) or {}
	}
}
