module cxstore

import os
import rand

// https://github.com/cx-home/cx-platform-store/issues/213, https://github.com/cx-home/cx-platform-store/issues/177:
// a power loss, played. Commits since the last device flush are in the page cache; the device may hold any
// version of each 4,096-byte block written since then, in any mix. Whatever mix is left, the open must take
// the log (never "damage to committed records"), hold every record the flush covered, and hold a prefix
// of what was written after it. Logs with zeros written ahead and logs without are both played.
// And logs appended to through a map of the zeros (piece A, held_map.v): there a block's version may hold
// a PART of an append, its first 8 bytes missing (they are stored last), any other of its bytes there or not.
// Only an append in one block goes that way: test_a_block_holding_half_an_append_... plays each.

const zpl_blk = 4096

fn zpl_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_zpl213_${tag}_${os.getpid()}')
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

fn zpl_play(seed u32, ahead bool, mapped bool) (int, int) {
	rand.seed([seed, u32(213)])
	dir := zpl_dir('w')
	lost := zpl_dir('l')
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(lost) or {}
	}
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	if ahead {
		b.set_map_ahead(mapped)
		b.set_zero_ahead(2 << 20)
	}
	mut vs := [][]u8{}
	max := [300, 1500, 9000][int(seed % 3)]
	for _ in 0 .. 1 + rand.intn(30) or { 0 } {
		vs << zpl_put(mut b, 1 + rand.intn(max) or { 0 })
	}
	if ahead {
		mut z := b.zero_ahead_take()
		if z != unsafe { nil } {
			z.run()
		}
	}
	// the device flush: from here on, what each append left in the cache
	path := b.active_path()
	flushed := vs.len
	mut images := [os.read_bytes(path) or { panic(err) }]
	for _ in 0 .. 1 + rand.intn(20) or { 0 } {
		at := int(b.log_end())
		p0 := g_held_map_puts
		vs << zpl_put(mut b, 1 + rand.intn(max) or { 0 })
		im := os.read_bytes(path) or { panic(err) }
		if g_held_map_puts > p0 { // (one past the zeros is a write call's: whole in its page)
			// the append half copied: its first 8 bytes not stored, a span of the rest missing
			end := int(b.log_end())
			for _ in 0 .. 3 {
				mut part := im.clone()
				x := at + 8 + rand.intn(end - at - 8) or { 0 }
				// copied up to x, or (a copy in another order) all but a span
				y := if rand.intn(2) or { 0 } == 0 { end } else { x + rand.intn(end - x + 1) or { 0 } }
				for i in at .. at + 8 {
					part[i] = 0
				}
				for i in x .. y {
					part[i] = 0
				}
				images << part
			}
		}
		images << im
	}
	b.release()
	n := images.last().len
	mut d := []u8{len: n}
	for at := 0; at < n; at += zpl_blk {
		// mostly what was written last: a block lost here and there is what leaves whole records after it
		im := if rand.intn(8) or { 0 } > 0 { images.last() } else { images[rand.intn(images.len) or { 0 }] }
		end := if at + zpl_blk < n { at + zpl_blk } else { n }
		for i in at .. end {
			d[i] = if i < im.len { im[i] } else { u8(0) }
		}
	}
	os.write_file_array(os.join_path(lost, pack_active_name), d) or { panic(err) }
	mut c := zpl_open(lost)
	c.seed_index() or { panic('seed ${seed} ahead ${ahead} mapped ${mapped}: the open refused: ${err.msg()}') }
	mut have := 0
	for have < vs.len {
		got := c.get_object(object_name(vs[have])) or { break }
		assert got == vs[have]
		have++
	}
	assert have >= flushed, 'seed ${seed} ahead ${ahead} mapped ${mapped}: ${have} records, ${flushed} were flushed'
	for i in have .. vs.len {
		if _ := c.get_object(object_name(vs[i])) {
			assert false, 'seed ${seed} ahead ${ahead} mapped ${mapped}: record ${i} is there, ${have} is not'
		}
	}
	// the log goes on
	w := zpl_put(mut c, 700)
	c.release()
	mut e := zpl_open(lost)
	e.seed_index() or { panic(err) }
	assert (e.get_object(object_name(w)) or { panic('the record after the loss') }) == w
	assert have == 0 || (e.get_object(object_name(vs[have - 1])) or { panic('last kept') }) == vs[have - 1]
	e.release()
	return have - flushed, vs.len - flushed
}

fn test_whatever_blocks_a_power_loss_leaves_the_log_opens_with_what_was_flushed() {
	for how in ['map', 'zeros', 'plain'] {
		if how == 'map' {
			$if !macos {
				continue
			}
		}
		mut kept, mut made := 0, 0
		puts0 := g_held_map_puts
		n := if how == 'map' { 400 } else { 150 }
		for s in 0 .. n {
			k, m := zpl_play(u32(s), how != 'plain', how == 'map')
			kept += k
			made += m
		}
		println('power loss 213: ${how}, ${n} logs, ${kept} of ${made} unflushed records kept, every flushed one; ${g_held_map_puts - puts0} appends through the map')
		assert if how == 'map' { g_held_map_puts - puts0 > 1000 } else { g_held_map_puts == puts0 }
	}
}

// Every append of a mapped log in turn: one block of the file is left as it was in the middle of that
// append's copy, and every other block as the last append left it. For an append in one block that is the
// block with its lengths missing. For one across a block's edge it would be the NEXT block, half copied, with
// the append's lengths there (design-store216c, 12-17): the open refuses that log, so no such append may go
// through the map. The same for 8 bytes of lengths across an edge.
fn test_a_block_holding_half_an_append_is_an_unfinished_flush() {
	$if !macos {
		return
	}
	rand.seed([u32(5), u32(213)])
	dir := zpl_dir('each')
	lost := zpl_dir('eachl')
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(lost) or {}
	}
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	b.set_map_ahead(true)
	b.set_zero_ahead(2 << 20)
	mut vs := [][]u8{}
	mut from := []int{}
	mut mapped := []bool{}
	vs << zpl_put(mut b, 600)
	from << 0
	mapped << false
	mut z := b.zero_ahead_take()
	assert z != unsafe { nil }
	z.run()
	mut across, mut lens_across := 0, 0
	for i in 0 .. 110 {
		from << int(b.log_end())
		p0 := g_held_map_puts
		// each 8th ends 4 bytes before a block's edge, so the next one's lengths lie across it
		here := int(b.log_end()) % zpl_blk
		size := if i % 8 == 7 && zpl_blk - here > 60 { zpl_blk - here - 44 - 4 } else { 300 + rand.intn(500) or { 0 } }
		vs << zpl_put(mut b, size)
		mapped << g_held_map_puts > p0
		a, e := from.last(), int(b.log_end())
		if a / zpl_blk != (e - 1) / zpl_blk {
			across++
			if a % zpl_blk > zpl_blk - 8 {
				lens_across++
			}
			assert !mapped.last(), 'an append at ${a}..${e}, across a block edge, went through the map'
		}
	}
	last := os.read_bytes(b.active_path()) or { panic(err) }
	ends := from[1..].clone()
	total := int(b.log_end())
	b.release()
	mut played := 0
	for k in 1 .. vs.len {
		if !mapped[k] {
			continue
		}
		at := from[k]
		end := if k < ends.len { ends[k] } else { total }
		blk := at / zpl_blk * zpl_blk
		for cut in [at + 8, at + 8 + (end - at - 8) / 2, end] {
			mut d := last.clone()
			for i in at .. at + 8 {
				d[i] = 0
			}
			for i in cut .. blk + zpl_blk {
				d[i] = 0
			}
			os.rmdir_all(lost) or {}
			os.mkdir_all(lost) or { panic(err) }
			os.write_file_array(os.join_path(lost, pack_active_name), d) or { panic(err) }
			mut c := zpl_open(lost)
			c.seed_index() or { panic('append ${k} at ${at}..${end}, copied to ${cut}: the open refused: ${err.msg()}') }
			for i in 0 .. k {
				assert (c.get_object(object_name(vs[i])) or { panic('append ${k}: record ${i} is gone') }) == vs[i]
			}
			assert c.get_object(object_name(vs[k])) or { []u8{} } == []u8{}, 'append ${k} is there'
			c.release()
			played++
		}
	}
	println('power loss 213: each append of a mapped log cut in its copy, ${played} logs open; ${across} appends across a block edge, ${lens_across} with their lengths across it, none through the map')
	assert played > 200 && across > 8 && lens_across > 3
}

// The other side of that rule: zeros over a record's lengths are damage when the rest of the block is not
// what one unfinished append leaves. Each record of a log that starts in a block another record runs out of
// is played, its lengths gone and then its first 512 bytes: committed records, so the open refuses and
// leaves the log.
fn test_zeroed_lengths_before_another_append_are_damage() {
	rand.seed([u32(6), u32(213)])
	dir := zpl_dir('dmg')
	lost := zpl_dir('dmgl')
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(lost) or {}
	}
	mut b := zpl_open(dir)
	b.seed_index() or { panic(err) }
	mut from := []int{}
	for _ in 0 .. 60 {
		zpl_put(mut b, 300 + rand.intn(500) or { 0 })
		from << int(b.log_end())
	}
	b.release()
	whole := os.read_bytes(os.join_path(dir, pack_active_name)) or { panic(err) }
	mut played := 0
	for i in 0 .. from.len - 1 {
		at, end := from[i], from[i + 1]
		blk := (at / zpl_blk + 1) * zpl_blk
		// in one block, and not its last record: the one that runs out of the block follows it
		if end >= blk || blk >= whole.len || from.contains(blk) {
			continue
		}
		for n in [8, 512] {
			mut d := whole.clone()
			for j in at .. at + n {
				if j < blk {
					d[j] = 0
				}
			}
			if at + n >= blk {
				continue // zero to the block's end: the block's older form (#214)
			}
			path := os.join_path(lost, pack_active_name)
			os.write_file_array(path, d) or { panic(err) }
			mut c := zpl_open(lost)
			mut msg := ''
			c.seed_index() or { msg = err.msg() }
			c.release()
			assert msg.contains('damage to committed records'), 'record ${i} at ${at}..${end}, ${n} bytes zero: the open answered "${msg}"'
			assert os.read_bytes(path) or { panic(err) } == d
			played++
		}
	}
	println('power loss 213: damage, ${played} logs with a record\'s first bytes zero before another append, every one refused')
	assert played > 60
}

// lengths across a block's edge: no mapped append starts within 7 bytes of one, so 8 zero bytes there are
// damage whatever follows them
fn test_zeroed_lengths_across_a_block_edge_are_damage() {
	rand.seed([u32(7), u32(213)])
	dir := zpl_dir('edge')
	defer {
		os.rmdir_all(dir) or {}
	}
	for s in 1 .. 8 {
		os.rmdir_all(dir) or {}
		os.mkdir_all(dir) or { panic(err) }
		mut b := zpl_open(dir)
		b.seed_index() or { panic(err) }
		for _ in 0 .. 5 {
			zpl_put(mut b, 700)
		}
		// 44 bytes of a record are not its object's: 8 of lengths, 32 of key, 4 of crc
		zpl_put(mut b, 2 * zpl_blk - s - int(b.log_end()) - 44)
		at := int(b.log_end())
		assert at == 2 * zpl_blk - s
		for _ in 0 .. 5 {
			zpl_put(mut b, 700)
		}
		path := b.active_path()
		b.release()
		mut d := os.read_bytes(path) or { panic(err) }
		for i in at .. at + 8 {
			d[i] = 0
		}
		assert !pack_active_unborn(d, at), 'lengths ${s} bytes before a block edge'
		os.write_file_array(path, d) or { panic(err) }
		mut c := zpl_open(dir)
		mut msg := ''
		c.seed_index() or { msg = err.msg() }
		c.release()
		if s < 4 {
			assert msg.contains('damage to committed records'), '${s} bytes before a block edge: the open answered "${msg}"'
			assert os.read_bytes(path) or { panic(err) } == d
		} else {
			// zero to the block's end from 4 bytes or more: the block's older form (#214), cut and kept
			assert msg == '' && (os.ls(dir) or { []string{} }).any(it.contains('.cut-')), '${s} bytes: ${msg}'
		}
	}
}
