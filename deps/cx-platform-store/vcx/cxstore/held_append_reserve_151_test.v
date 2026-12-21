module cxstore

import os

// cx-platform-store#151 ADDENDUM 6, P13 jrn-ts-and-reserve (2): a reservation
// doubles what the log owns (64 KiB the first, at most `reserve` a step), so a
// log's growth to N bytes makes about log2(N / 64 KiB) + 1 reservations, not
// one every third of the file. The log's bytes are those of a log with no
// reservation, and the file always owns its end.

fn hr_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_hr151_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn hr_owned(path string) (i64, i64) {
	mut f := os.open(path) or { panic(err) }
	defer {
		f.close()
	}
	mut st := C.stat{}
	assert unsafe { C.fstat(f.fd, &st) } == 0
	return i64(st.st_size), i64(st.st_blocks) * 512
}

fn test_a_reservation_doubles_what_the_log_owns_151() {
	$if !macos {
		return
	}
	dir := hr_dir('dbl')
	defer {
		os.rmdir_all(dir) or {}
	}
	with := os.join_path(dir, 'with')
	without := os.join_path(dir, 'without')
	os.write_file(with, 'H') or { panic(err) }
	os.write_file(without, 'H') or { panic(err) }
	mut h := HeldAppend{
		reserve: pack_active_reserve
	}
	mut plain := HeldAppend{}
	// the 12k row's log: 60 commits of 200 records, ~24 KB a commit (1.44 MB)
	mut total := i64(1)
	for i in 0 .. 60 {
		chunk := []u8{len: 23_000 + (i * 37) % 2000, init: u8(`a` + (index + i) % 26)}
		assert h.append(with, chunk, false) or { panic(err) }
		assert plain.append(without, chunk, false) or { panic(err) }
		total += chunk.len
		size, owned := hr_owned(with)
		assert size == total
		assert owned >= size, 'owned ${owned} < size ${size} after commit ${i}'
	}
	h.close()
	plain.close()
	assert os.read_bytes(with) or { panic(err) } == os.read_bytes(without) or { panic(err) }, 'the reserved log is not byte-equal to the plain one'
	println('HR reservations=${h.reserves} for ${total} B')
	assert h.reserves >= 2 && h.reserves <= 8, '${h.reserves} reservations for ${total} B; doubling from 64 KiB makes at most 8 (store#151 ADDENDUM 6 F3)'
}
