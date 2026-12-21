module cxstore

import os

// cx-platform-store#17: the write path's durable appends hold their file open
// and fsync THEIR descriptor. V's os.open_append leaves File.fd = 0, so the
// `C.fsync(f.fd)` after it synced stdin: the active log's and the manifest's
// receipts were page-cache receipts, and every append paid an open + close.

fn ha_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cxstore_held_append_${os.getpid()}_${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn test_an_append_opens_once_and_fsyncs_its_own_descriptor() {
	dir := ha_dir('own')
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'log')
	os.write_file(p, 'H') or { panic(err) }
	mut h := HeldAppend{}
	for i in 0 .. 100 {
		assert h.append_string(p, '${i},', true) or { panic(err) }
	}
	assert h.fd_now() > 2, 'the held descriptor is a standard stream (${h.fd_now()})'
	st := os.stat(p) or { panic(err) }
	mut fst := C.stat{}
	assert unsafe { C.fstat(h.fd_now(), &fst) } == 0
	assert u64(fst.st_ino) == st.inode, 'the fsynced descriptor is not the log'
	assert h.opens == 1, 'opened ${h.opens} times for 100 appends'
	assert h.syncs == 100
	got := os.read_file(p) or { panic(err) }
	assert got.starts_with('H0,1,2,') && got.ends_with('98,99,')
	h.close()
	assert h.fd_now() == -1
}

fn test_a_file_renamed_over_is_reopened_never_written_unlinked() {
	dir := ha_dir('rename')
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'log')
	os.write_file(p, '') or { panic(err) }
	mut h := HeldAppend{}
	assert h.append_string(p, 'old,', true) or { panic(err) }
	os.write_file(p + '.tmp', 'fresh:') or { panic(err) }
	os.mv(p + '.tmp', p) or { panic(err) }
	// the store's replacing steps say so (the root lock keeps other writers out)
	held_replaced()
	assert h.append_string(p, 'new,', true) or { panic(err) }
	assert (os.read_file(p) or { panic(err) }) == 'fresh:new,'
	assert h.opens == 2
	h.close()
}

// cx-platform-store#17: an unchanged replacement generation costs no system
// call — the held descriptor's size is its own appends' — and the offset each
// append landed at is still exact.
fn test_appends_between_replacements_skip_the_fstat_and_keep_the_offset() {
	dir := ha_dir('gen')
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'log')
	os.write_file(p, 'HDR') or { panic(err) }
	mut h := HeldAppend{}
	mut ats := []i64{}
	for i in 0 .. 5 {
		assert h.append_string(p, 'r${i};', false) or { panic(err) }
		ats << h.appended_at()
	}
	assert ats == [i64(3), 6, 9, 12, 15]
	assert h.gen == held_gen_now(), 'a held descriptor read its size under another generation'
	assert h.opens == 1
	h.close()
}

fn test_a_missing_file_answers_false_and_writes_nothing() {
	dir := ha_dir('missing')
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'log')
	mut h := HeldAppend{}
	assert !(h.append_string(p, 'x', true) or { panic(err) })
	assert !os.exists(p)
	os.write_file(p, '') or { panic(err) }
	assert h.append_string(p, 'x', true) or { panic(err) }
	os.rm(p) or { panic(err) }
	held_replaced()
	assert !(h.append_string(p, 'y', true) or { panic(err) })
	assert h.fd_now() == -1
}

fn test_the_active_log_is_held_open_and_fsynced_per_flush() {
	dir := ha_dir('active')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(4096)
	for i in 0 .. 300 {
		b.put_object('obj-${i}'.bytes()) or { panic(err) }
		b.flush_segment() or { panic(err) }
	}
	assert b.active_log.opens == 1, 'the active log was opened ${b.active_log.opens} times for 300 flushes'
	assert b.active_log.syncs == 300
	assert b.active_log.fd_now() > 2
	b.release()
	assert b.active_log.fd_now() == -1
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(4096)
	got := r.load_objects() or { panic(err) }
	assert got.len == 300
	assert got[object_name('obj-299'.bytes()).hex()] == 'obj-299'.bytes()
}

fn test_a_seal_resets_the_log_and_the_next_flush_appends_to_the_new_one() {
	dir := ha_dir('seal')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(8)
	for i in 0 .. 20 {
		b.put_object('s-${i}'.bytes()) or { panic(err) }
		b.flush_segment() or { panic(err) }
	}
	// 20 flushes, a seal at 8 and at 16: the log holds the last 4
	assert b.active_count() == 4
	b.release()
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(8)
	got := r.load_objects() or { panic(err) }
	assert got.len == 20
}

// cx-platform-store#17: reopen_packs keeps a held reader whose file is still
// the one on disk — its checked footer blocks stay checked — and opens fresh
// a path whose file was replaced.
fn test_reopen_keeps_a_held_pack_whose_file_is_unchanged() {
	dir := ha_dir('reopen')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	for i in 0 .. 3 {
		b.put_object('seg-${i}'.bytes()) or { panic(err) }
		b.flush_segment() or { panic(err) }
	}
	assert b.packs.len == 3
	first := voidptr(b.packs[0].rd.data.data)
	b.reopen_packs()
	assert b.packs.len == 3
	assert voidptr(b.packs[0].rd.data.data) == first, 'an unchanged pack is kept, not remapped'
	// replace the first pack's file (same path, new inode)
	p0 := b.packs[0].path
	bytes := os.read_bytes(p0) or { panic(err) }
	os.write_file_array(p0 + '.tmp', bytes) or { panic(err) }
	os.mv(p0 + '.tmp', p0) or { panic(err) }
	b.reopen_packs()
	assert b.packs.len == 3
	mut found := false
	for r in b.packs {
		if r.path == p0 {
			found = true
			assert voidptr(r.rd.data.data) != first, 'a replaced file is opened fresh'
		}
	}
	assert found
	b.release()
}

// #784 S0: a read of a not-yet-sealed object preads on the log's held
// descriptor (no open + close per read) while no held file was replaced, and
// falls back to the path after a replacement.
fn test_the_held_descriptor_answers_positioned_reads_until_a_replacement() {
	dir := ha_dir('pread')
	defer {
		os.rmdir_all(dir) or {}
	}
	p := os.join_path(dir, 'log')
	os.write_file(p, 'H') or { panic(err) }
	mut h := HeldAppend{}
	if _ := h.read_fd_on(p) {
		assert false, 'nothing held yet'
	}
	assert h.append_string(p, 'abcdef', true) or { panic(err) }
	fd := h.read_fd_on(p) or { panic('the live held descriptor answers no read') }
	assert fd == h.fd_now()
	$if !windows {
		got := active_log_pread_fd(fd, 3, 3) or { panic('pread on the held descriptor failed') }
		assert got.bytestr() == 'cde'
	}
	if _ := h.read_fd_on(os.join_path(dir, 'other')) {
		assert false, 'another path'
	}
	held_replaced()
	if _ := h.read_fd_on(p) {
		assert false, 'a replacement since the last check'
	}
	assert h.opens == 1
	h.close()
}
