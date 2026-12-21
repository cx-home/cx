module cxstore

import os

// https://github.com/cx-home/cx-platform-store/issues/212: a flush writes every body of
// pack_active_cut_min bytes or more from where it lies, a staged run's (a journal page's
// record) as an object's (a run seal's blob), at any flush size. A flush of 64 to 256 KB
// copied them into the backend's flush buffer, which then stayed that large: 207 KB after the
// run seal of a 12,000-record sync run, beside the blob itself.

fn afc_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_fcut_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn afc_body(tag int, n int) []u8 {
	mut b := []u8{cap: n}
	b << u8(1)
	for k in 1 .. n {
		b << u8((tag * 131 + k * 7 + (k >> 9)) & 0xff)
	}
	return b
}

fn afc_open(dir string) &PackObjectBackend {
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(64 << 20)
	be.set_runs_on(true)
	be.seed_index() or { panic(err) }
	return be
}

fn afc_log(dir string) []u8 {
	return os.read_bytes(os.join_path(dir, pack_active_name)) or { panic(err) }
}

// the same flush, one record framed whole after another: what the log must hold
fn afc_framed(key []u8, blob []u8, small_key []u8, small []u8, run []u8) []u8 {
	mut b := []u8{}
	pack_active_put_record(mut b, KeyedPayload{ key: key, blob: blob })
	pack_active_put_record(mut b, KeyedPayload{ key: small_key, blob: small })
	pack_active_put_run_record(mut b, run)
	return b
}

fn afc_flush(defer_it bool, tag string) {
	d := afc_dir(tag)
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := afc_open(d)
	be.put_object(afc_body(9, 64)) or { panic(err) }
	be.run_stage(afc_body(8, 400)) or { panic(err) }
	be.flush_with_refs_lin('', '') or { panic(err) }
	if defer_it {
		be.set_defer_sync(true)
		be.set_leadio(true)
	}
	before := afc_log(d).len
	blob := afc_body(1, 160_000)
	small := afc_body(2, 300)
	run := afc_body(3, 42_000)
	hb := be.put_object(blob) or { panic(err) }
	hs := be.put_object(small) or { panic(err) }
	kb := be.pending[0].key.clone()
	ks := be.pending[1].key.clone()
	be.run_stage(run) or { panic(err) }
	a0 := gc_thread_allocated()
	be.flush_with_refs_lin('', '') or { panic(err) }
	used := gc_thread_allocated() - a0
	if defer_it {
		mut io := be.leadio_pending()
		assert io != unsafe { nil }, 'the flush was not deferred'
		assert leadio_write(mut io), 'the leader write failed'
		be.leadio_settle() or { panic(err) }
	}
	println('flush-cut 212 ${tag}: a 202 KB flush allocated ${used} B, flush buffer kept ${be.flush_buf.cap} B')
	log := afc_log(d)
	assert log[before..] == afc_framed(kb, blob, ks, small, run), 'the log does not hold the framed records'
	assert (be.get_object(hb) or { panic('blob') }) == blob
	assert (be.get_object(hs) or { panic('small') }) == small
	be2 := afc_open(d)
	assert (be2.get_object(hb) or { panic('blob, reopened') }) == blob
	assert (be2.get_object(hs) or { panic('small, reopened') }) == small
	assert be2.run_count() == 2
	assert be.flush_buf.cap < 32 * 1024, 'the flush buffer kept is ${be.flush_buf.cap} B: the bodies were copied into it'
	assert used < 32 * 1024, 'the flush allocated ${used} B: its bodies copied'
}

fn test_a_seal_sized_flush_copies_no_body_212() {
	afc_flush(false, 'now')
}

fn test_a_deferred_flush_copies_no_body_212() {
	afc_flush(true, 'lead')
}

fn test_a_page_flush_after_a_page_flush_allocates_no_body_212() {
	d := afc_dir('page')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := afc_open(d)
	mut most := u64(0)
	for i in 0 .. 6 {
		be.run_stage(afc_body(i, 200_000 + i)) or { panic(err) }
		a0 := gc_thread_allocated()
		be.flush_with_refs_lin('', '') or { panic(err) }
		used := gc_thread_allocated() - a0
		if i > 0 && used > most {
			most = used
		}
	}
	assert most < 32 * 1024, 'a page flush allocated ${most} B'
	assert be.flush_buf.cap < 32 * 1024, 'the flush buffer kept is ${be.flush_buf.cap} B'
	be2 := afc_open(d)
	assert be2.run_count() == 6
}
