module cxstore

import os
import rand
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/213: at `background` the store's flusher writes zeros
// past the active log's end, and commits overwrite them. These are the rules by which the writer and the
// zeroing share the file (what an open does with the zeros: active_log_zero_tail_213_test.v).

fn zah_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_zah213_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn zah_open(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.seed_index() or { panic(err) }
	return b
}

fn zah_put(mut b PackObjectBackend, size int) []u8 {
	v := rand.bytes(size) or { panic(err) }
	b.put_object(v) or { panic(err) }
	b.flush_segment() or { panic(err) }
	return v
}

fn zah_has_all(mut b PackObjectBackend, vs [][]u8) bool {
	for v in vs {
		got := b.get_object(object_name(v)) or { return false }
		if got != v {
			return false
		}
	}
	return true
}

fn zah_sides(dir string) int {
	return (os.ls(dir) or { []string{} }).filter(it.contains('.cut-')).len
}

// ── the writer and the zeroing ─────────────────────────────────────────────

fn zah_zero_now(mut b PackObjectBackend) i64 {
	mut z := b.zero_ahead_take()
	if z == unsafe { nil } {
		return 0
	}
	z.run()
	return z.to - z.from
}

fn test_commits_overwrite_the_zeros_and_every_one_reopens() {
	$if !macos {
		return
	}
	dir := zah_dir('write')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := zah_open(dir)
	b.set_zero_ahead(2 << 20)
	mut vs := [][]u8{}
	for i in 0 .. 400 {
		vs << zah_put(mut b, 100 + i * 3)
		if i % 60 == 5 {
			assert zah_zero_now(mut b) > 0 || i > 5
		}
		if i == 6 {
			// the record went into the zeros: the file did not grow
			assert os.file_size(b.active_path()) > u64(b.log_end())
		}
	}
	assert zah_has_all(mut b, vs)
	path := b.active_path()
	end := b.log_end()
	// a kill here: what is on disk opens whole
	crash := zah_dir('write_crash')
	defer {
		os.rmdir_all(crash) or {}
	}
	os.cp(path, os.join_path(crash, pack_active_name)) or { panic(err) }
	mut c := zah_open(crash)
	assert zah_has_all(mut c, vs)
	assert os.file_size(c.active_path()) == u64(end)
	c.release()
	// a clean close leaves the log at its end
	b.release()
	assert os.file_size(path) == u64(end)
	mut e := zah_open(dir)
	assert zah_has_all(mut e, vs)
	e.release()
}

// the zeroing holds [from, to) while it runs; an append that would enter it waits for its end, so no
// zero lands on a record
fn test_an_append_waits_for_a_zeroing_it_would_enter() {
	$if !macos {
		return
	}
	dir := zah_dir('race')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := zah_open(dir)
	b.set_zero_ahead(2 << 20)
	mut vs := [][]u8{}
	vs << zah_put(mut b, 500)
	mut z := b.zero_ahead_take()
	assert z != unsafe { nil }
	assert z.from == b.log_end()
	done := &u64(unsafe { malloc(8) })
	unsafe {
		*done = 0
	}
	t := spawn fn (mut b PackObjectBackend, done &u64) []u8 {
		v := zah_put(mut b, 900)
		stdatomic.store_u64(done, 1)
		return v
	}(mut b, done)
	time.sleep(30 * time.millisecond)
	assert stdatomic.load_u64(done) == 0, 'the append went into bytes about to be zeroed'
	z.run()
	vs << t.wait()
	assert zah_has_all(mut b, vs)
	b.release()
	mut c := zah_open(dir)
	assert zah_has_all(mut c, vs)
	c.release()
}

// a store's flusher and its writer at once, the writer often past the zeros
fn test_a_writer_beside_the_zeroing_loses_nothing() {
	$if !macos {
		return
	}
	dir := zah_dir('both')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := zah_open(dir)
	b.set_zero_ahead(64 << 10)
	mut vs := [][]u8{}
	for i in 0 .. 300 {
		mut z := b.zero_ahead_take()
		mut th := []thread{}
		if z != unsafe { nil } {
			th << spawn z.run()
		}
		for _ in 0 .. 1 + i % 7 {
			vs << zah_put(mut b, 3000 + (i * 977) % 40000)
		}
		th.wait()
	}
	assert zah_has_all(mut b, vs)
	b.release()
	mut c := zah_open(dir)
	assert zah_has_all(mut c, vs)
	assert zah_sides(dir) == 0
	c.release()
}
