module cxstore

import os

// cx-platform-store#17: the active log's blocks are reserved ahead of its end
// (F_PREALLOCATE on macOS; the file's size is unchanged, so the log's format
// and its torn-tail rules are too). A commit's append then lands in blocks
// the file already owns, and its F_BARRIERFSYNC has no allocation to make
// durable: on box-2 a 1.1 KB append + F_BARRIERFSYNC took p50 212-466 us into
// a growing file and 172-192 us into reserved blocks (perf-store18
// prealloc-sync.c, 2,000 commits x3).

fn ar_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_reserve_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

// ar_owned — the bytes the file's blocks hold (st_blocks are 512-byte units)
fn ar_owned(path string) (i64, i64) {
	mut f := os.open(path) or { panic(err) }
	defer {
		f.close()
	}
	mut st := C.stat{}
	assert unsafe { C.fstat(f.fd, &st) } == 0
	return i64(st.st_size), i64(st.st_blocks) * 512
}

fn test_the_active_log_owns_blocks_past_its_end() {
	$if !macos {
		return
	}
	dir := ar_dir('log')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	for round in 0 .. 3 {
		for i in 0 .. 16 {
			_ := be.put_object('[like r=${round} i=${i}]'.bytes()) or { panic(err) }
		}
		be.flush_with_refs('') or { panic(err) }
	}
	size, owned := ar_owned(os.join_path(dir, pack_active_name))
	assert size > 0 && size < 64 * 1024, 'log size ${size}'
	assert owned - size >= 32 * 1024, 'the active log owns ${owned} bytes for its ${size}: no blocks reserved ahead of its end'
	be.release()
}

// the reservation is topped up as the file grows into it: one F_PREALLOCATE
// a reservation's worth of appends, and the file always owns its end
fn test_a_held_append_tops_its_reservation_up() {
	$if !macos {
		return
	}
	dir := ar_dir('top')
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'log')
	os.write_file(p, 'H') or { panic(err) }
	mut h := HeldAppend{
		reserve: 256 * 1024
	}
	chunk := []u8{len: 4000, init: `x`}
	for _ in 0 .. 200 {
		assert h.append(p, chunk, false) or { panic(err) }
		size, owned := ar_owned(p)
		assert owned >= size, 'owned ${owned} < size ${size}'
	}
	size, owned := ar_owned(p)
	assert size == 1 + 200 * 4000
	assert owned > size, 'nothing reserved past ${size} (owned ${owned})'
	// 64 KiB, then doubling to 256 KiB, then 256 KiB at a time
	assert h.reserves >= 3 && h.reserves <= 8, '${h.reserves} reservations for 800 KB at up to 256 KiB each'
	h.close()
}

// the seal job's spare log — the next active log — is made owning blocks for
// what the log it replaces held and as much again (at most spare_reserve),
// off the commit path: a burst's next log reserves nothing while it commits
fn test_the_spare_log_owns_blocks_for_the_log_it_follows() {
	$if !macos {
		return
	}
	dir := ar_dir('spare')
	defer {
		os.rmdir_all(dir) or {}
	}
	sealing := os.join_path(dir, 'sealing')
	os.write_file(sealing, 'x'.repeat(300 * 1024)) or { panic(err) }
	spare := os.join_path(dir, 'spare')
	seal_spare_create(SealSpec{
		path:          sealing
		spare:         spare
		spare_gen:     7
		spare_reserve: 2 * 1024 * 1024
	}) or { panic(err) }
	size, owned := ar_owned(spare)
	assert size == 16, 'the spare holds only its header (${size} bytes)'
	assert owned >= 2 * 300 * 1024, 'the spare log owns ${owned} bytes: nothing reserved for the ${300 * 1024} the sealing log held'
}
