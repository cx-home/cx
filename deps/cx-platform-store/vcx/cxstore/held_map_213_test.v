// vtest retry: 0
@[has_globals]
module cxstore

import os
import rand
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/213 piece A: background appends through a shared map of the
// space zeroed ahead of the log. What must hold beside what active_log_zero_*_213_test.v says of the zeros:
// the bytes are the ones pwrite leaves; a commit with a flush of its own writes by pwrite, after the mapped
// bytes before it were handed to the file system; a close, a give-back and a rotation leave no map and no
// zeros; a flusher's pass owes exactly what was appended since the one before.

fn hmt_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_hmap213_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn hmt_open(dir string, mapped bool) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.set_level(.background)
	b.seed_index() or { panic(err) }
	b.set_map_ahead(mapped)
	b.set_zero_ahead(2 << 20)
	return b
}

fn hmt_put(mut b PackObjectBackend, v []u8) {
	b.put_object(v) or { panic(err) }
	b.flush_segment() or { panic(err) }
}

fn hmt_zero(mut b PackObjectBackend) {
	mut z := b.zero_ahead_take()
	if z != unsafe { nil } {
		z.run()
	}
}

// the records of a log, without its 16-byte header (its generation is random)
fn hmt_body(dir string, n i64) []u8 {
	return os.read_bytes(os.join_path(dir, pack_active_name)) or { panic(err) }[pack_active_hdr2..int(n)]
}

fn test_the_log_is_the_bytes_pwrite_leaves_213() {
	$if !macos {
		return
	}
	rand.seed([u32(213), u32(1)])
	mut vs := [][]u8{}
	for i in 0 .. 400 {
		// short ones, and some with a body written from where it lies (a cut)
		vs << rand.bytes(if i % 50 == 49 { 100_000 } else { 1 + rand.intn(1500) or { 0 } }) or { panic(err) }
	}
	mut bodies := [][]u8{}
	for mapped in [false, true] {
		dir := hmt_dir('same${mapped}')
		mut b := hmt_open(dir, mapped)
		p0 := g_held_map_puts
		for i, v in vs {
			hmt_put(mut b, v)
			if i % 10 == 0 {
				hmt_zero(mut b)
			}
		}
		puts := g_held_map_puts - p0
		println('held map 213: mapped ${mapped}, ${puts} of ${vs.len} appends through the map')
		assert if mapped { puts > 200 && puts < 390 } else { puts == 0 }
		for v in vs {
			assert (b.get_object(object_name(v)) or { panic('read beside the map') }) == v
		}
		end := b.log_end()
		bodies << hmt_body(dir, end)
		b.active_log_give_back()
		assert b.active_log.map == unsafe { nil }
		assert os.file_size(os.join_path(dir, pack_active_name)) == end, 'the zeros stayed'
		w := rand.bytes(900) or { panic(err) }
		hmt_put(mut b, w) // and the log goes on
		b.release()
		mut c := open_pack_object_backend(dir)
		c.seed_index() or { panic(err) }
		for v in vs {
			assert (c.get_object(object_name(v)) or { panic('after the reopen') }) == v
		}
		assert (c.get_object(object_name(w)) or { panic('the last') }) == w
		c.release()
		os.rmdir_all(dir) or {}
	}
	assert bodies[0] == bodies[1]
}

fn test_a_flush_of_its_own_covers_the_mapped_bytes_before_it_213() {
	$if !macos {
		return
	}
	dir := hmt_dir('strong')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := hmt_open(dir, true)
	hmt_put(mut b, rand.bytes(500) or { panic(err) })
	hmt_zero(mut b)
	for _ in 0 .. 20 {
		hmt_put(mut b, rand.bytes(500) or { panic(err) })
	}
	assert b.active_log.map != unsafe { nil }
	assert b.active_log.synced < b.active_log.size, 'the mapped appends are owed'
	for lvl in [Durability.barrier, Durability.full] {
		hmt_put(mut b, rand.bytes(500) or { panic(err) })
		b.set_level(lvl)
		before := b.active_log.size
		p0 := g_held_map_puts
		hmt_put(mut b, rand.bytes(500) or { panic(err) })
		assert g_held_map_puts == p0, 'a ${lvl} append went through the map'
		assert b.active_log.synced >= before, '${lvl}: ${b.active_log.synced} of ${before} bytes handed over before its flush'
		b.set_level(.background)
	}
	// a flusher's pass: what it owes, and nothing the next time
	hmt_put(mut b, rand.bytes(500) or { panic(err) })
	d := b.log_map_due()
	assert d.hi == b.active_log.size && d.lo < d.hi
	assert d.run()
	b.log_map_done(d)
	e := b.log_map_due()
	assert e.map == unsafe { nil }, 'the next pass owes ${e.lo}..${e.hi}'
	// appended while a pass syncs: still owed after it
	hmt_put(mut b, rand.bytes(500) or { panic(err) })
	f := b.log_map_due()
	hmt_put(mut b, rand.bytes(500) or { panic(err) })
	assert f.run()
	b.log_map_done(f)
	assert b.active_log.synced == f.hi && f.hi < b.active_log.size
	// a pass whose log was closed under it
	g := b.log_map_due()
	b.active_log.close()
	assert b.active_log.map == unsafe { nil }
	assert g.run()
	b.log_map_done(g)
	b.release()
}

// the owner's own last flush (a stop of the flusher) with a leader's append whose place is taken and whose
// bytes are not all copied: it is settled, so what counts as handed over was written
fn test_the_last_flush_settles_a_leaders_append_213() {
	$if !macos {
		return
	}
	dir := hmt_dir('lead')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := hmt_open(dir, true)
	hmt_put(mut b, rand.bytes(500) or { panic(err) })
	hmt_zero(mut b)
	hmt_put(mut b, rand.bytes(500) or { panic(err) }) // (takes the map)
	b.set_defer_sync(true)
	b.set_leadio(true)
	v := rand.bytes(500) or { panic(err) }
	hmt_put(mut b, v)
	mut io := b.leadio_pending()
	assert io != unsafe { nil } && io.map != unsafe { nil }, 'no deferred append through the map'
	// its leader is in the middle of the copy
	assert leadio_claim(mut io)
	t := spawn fn (mut io LeadIo) {
		time.sleep(40 * time.millisecond)
		io.write_now(false)
	}(mut io)
	b.log_map_settle()
	assert stdatomic.load_u64(&io.state) == 2, 'the flush did not wait for the append it counts'
	assert b.active_log.synced == b.active_log.size
	t.wait()
	assert b.leadio_pending() == unsafe { nil }
	assert (b.get_object(object_name(v)) or { panic('the deferred append') }) == v
	b.release()
}

// a read-only open beside the live writer reads every append acknowledged before it began
fn test_a_read_only_open_beside_a_mapped_writer_213() {
	$if !macos {
		return
	}
	dir := hmt_dir('beside')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := hmt_open(dir, true)
	rand.seed([u32(7), u32(213)])
	mut vs := [][]u8{}
	for _ in 0 .. 6000 {
		vs << rand.bytes(200 + rand.intn(600) or { 0 }) or { panic(err) }
	}
	acked := &u64(unsafe { malloc_noscan(8) })
	unsafe {
		*acked = 0
	}
	p0 := g_held_map_puts
	t := spawn fn (mut b PackObjectBackend, vs [][]u8, acked &u64) {
		for i, v in vs {
			hmt_put(mut b, v)
			stdatomic.store_u64(acked, u64(i + 1))
			if i % 20 == 0 {
				hmt_zero(mut b)
			}
			if i % 50 == 0 {
				time.sleep(500 * time.microsecond)
			}
		}
	}(mut b, vs, acked)
	mut opens, mut least := 0, 0
	for {
		n := int(stdatomic.load_u64(acked))
		if n == 0 {
			continue
		}
		mut r := open_pack_object_backend(dir)
		r.set_read_only(true)
		r.set_active_seal(1 << 20)
		r.seed_index() or { panic('read-only open beside ${n} appends: ${err.msg()}') }
		for i := n - 1; i >= 0 && i > n - 40; i-- {
			assert (r.get_object(object_name(vs[i])) or { panic('append ${i} of ${n} acknowledged is not there') }) == vs[i]
		}
		r.release()
		opens++
		if n == vs.len {
			break
		}
		least = n
	}
	t.wait()
	println('held map 213: ${opens} read-only opens beside a writer (the last at ${least} of ${vs.len} appends), ${g_held_map_puts - p0} through the map')
	assert opens > 3 && g_held_map_puts - p0 > 3000
	b.release()
}
