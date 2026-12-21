module cxstore

import os

// cx-private#2037 P22X (CX_2037_RESOFF=1): a deferred append (CX_2037_LEADIO's
// group-commit leader) takes its bytes' place in the active log under the
// store's op-lock, and that place-taking also made the log's block reservation
// (fcntl F_PREALLOCATE + fstat) whenever one was due: on W2 64 writers 30 s
// (box-2 READ 2) 146 of them, 0.107 s of the leader's 0.269 s f-log-append,
// 24 over 1 ms. With the switch on, the reservation is owed by the append and
// made by the writer of its bytes, after the lock is let go, before the write:
// no reservation is made under the lock on a flush loop, the log still owns
// blocks past its end, a kill between the reservation and the write reopens
// the records fsynced before it, and a reservation that fails is counted and
// the write goes on.

fn ro_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_resoff_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn ro_obj(i int, j int) []u8 {
	return '[o put=${i} part=${j} text="${'amber basin cedar delta ember fjord grove heath '.repeat(40)}"]'.bytes()
}

fn ro_backend(dir string) &PackObjectBackend {
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.set_log_reserve(pack_active_reserve)
	b.active_text_refs = false
	b.defer_sync = true
	b.set_leadio(true)
	return b
}

// ro_flush — one leader take: objects staged and flushed under the (here
// notional) op-lock, then the deferred bytes written as the leader writes them
// once it lets the lock go. Answers the reservations made under the lock.
fn ro_flush(mut b PackObjectBackend, i int, write bool) u64 {
	for j in 0 .. 8 {
		b.put_object(ro_obj(i, j)) or { panic(err) }
	}
	l0, _, _ := res_counts()
	b.flush_with_refs_lin('N\tentry-${i}\t${'0'.repeat(58)}${100000 + i}\n', '') or { panic(err) }
	l1, _, _ := res_counts()
	mut io := b.leadio_pending()
	if io == unsafe { nil } {
		// the log's first append creates it, written in place (not deferred;
		// its reservation is the creating append's own, counted apart)
		assert i == 0, 'flush ${i}: the append was not deferred'
		return 0
	}
	if write {
		assert leadio_write(mut io), 'flush ${i}: the deferred write failed: ${io.err}'
	}
	return l1 - l0
}

fn ro_owned(path string) (i64, i64) {
	mut f := os.open(path) or { panic(err) }
	defer {
		f.close()
	}
	mut st := C.stat{}
	assert unsafe { C.fstat(f.fd, &st) } == 0
	return i64(st.st_size), i64(st.st_blocks) * 512
}

fn test_a_deferred_append_reserves_the_log_off_the_op_lock_2037() {
	$if !macos {
		return
	}
	resoff_set(1)
	defer {
		resoff_set(0)
	}
	dir := ro_dir('off')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := ro_backend(dir)
	_, o0, f0 := res_counts()
	mut locked := u64(0)
	for i in 0 .. 400 {
		locked += ro_flush(mut b, i, true)
	}
	_, o1, f1 := res_counts()
	b.leadio_settle() or { panic(err) }
	size, owned := ro_owned(os.join_path(dir, pack_active_name))
	println('pack_resoff_2037 resoff=${resoff_on()} log ${size} B owned ${owned} B reservations under the lock ${locked} off it ${o1 - o0} failed ${f1 - f0}')
	assert locked == 0, '${locked} reservations (fcntl + fstat) made under the op-lock in 400 deferred appends'
	assert size > 2 * pack_active_reserve, 'the loop wrote ${size} B: too few to need reservations'
	assert owned >= size, 'the log owns ${owned} B for its ${size} B'
	assert o1 - o0 >= 2, 'reservations made off the lock: ${o1 - o0}'
	// the reservations keep the log at most a reservation or two ahead of its end, as
	// the ones made under the lock did (it owned 8.3 MB for 6.4 MB on box-2), not each
	// a reservation past the last whatever the file already owned
	assert owned - size <= 2 * pack_active_reserve, 'the log owns ${owned} B for its ${size} B: ${owned - size} B reserved past its end'
	b.release()
}

// a kill after the leader's reservation and before its write: the copy of the
// store's directory at that moment reopens with every record written before
fn test_a_kill_between_the_reservation_and_the_write_reopens_whole_2037() {
	$if !macos {
		return
	}
	resoff_set(1)
	defer {
		resoff_set(0)
	}
	dir := ro_dir('kill')
	kdir := dir + '_k'
	defer {
		os.rmdir_all(dir) or {}
		os.rmdir_all(kdir) or {}
	}
	mut b := ro_backend(dir)
	mut i := 0
	mut io := &LeadIo(unsafe { nil })
	for i < 400 {
		ro_flush(mut b, i, false)
		io = b.leadio_pending()
		if io == unsafe { nil } {
			i++
			continue
		}
		if io.reserve > 0 {
			break
		}
		assert leadio_write(mut io)
		i++
	}
	assert i < 400 && io.reserve > 0, 'no deferred append owed a reservation'
	logp := os.join_path(dir, pack_active_name)
	size0, _ := ro_owned(logp)
	assert held_reserve_owed(io.fd, io.reserve, false)
	size1, owned1 := ro_owned(logp)
	assert size1 == size0, 'the reservation changed the log size ${size0} -> ${size1}'
	assert owned1 >= size1 + io.reserve / 2
	os.cp_all(dir, kdir, true) or { panic(err) }
	mut r := open_pack_object_backend(kdir)
	r.set_active_seal(1 << 20)
	r.seed_index() or { panic(err) }
	assert r.active_refs.len == i, 'reopened refs records ${r.active_refs.len}, written ${i}'
	assert r.active.len() == 8 * i, 'reopened objects ${r.active.len()}, written ${8 * i}'
	r.release()
	assert leadio_write(mut io)
	b.release()
}

// a reservation that fails off the lock is counted, and the append is written,
// acknowledged and read back as without it
fn test_a_failed_reservation_off_the_lock_is_counted_not_fatal_2037() {
	$if !macos {
		return
	}
	resoff_set(1)
	resoff_fail_set(true)
	defer {
		resoff_set(0)
		resoff_fail_set(false)
	}
	dir := ro_dir('fail')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := ro_backend(dir)
	_, _, f0 := res_counts()
	for i in 0 .. 200 {
		ro_flush(mut b, i, true)
	}
	b.leadio_settle() or { panic(err) }
	_, _, f1 := res_counts()
	b.release()
	assert f1 - f0 >= 1, 'no failed reservation counted'
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(1 << 20)
	r.seed_index() or { panic(err) }
	assert r.active_refs.len == 200
	assert r.active.len() == 8 * 200
	r.release()
}
