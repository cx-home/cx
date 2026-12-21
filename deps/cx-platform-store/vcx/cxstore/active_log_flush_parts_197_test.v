module cxstore

import os
import hash.crc32

// https://github.com/cx-home/cx-platform-store/issues/197: a flush past its kept buffer
// (pack_active_keep_flush) frames its large objects' records in the buffer and writes
// their bodies from the pending objects (HeldAppend.append_parts), each record's crc
// continued over its body (crc32_ieee_more). A journal run seal's commit puts MBs of
// run blobs: copied into a buffer the size of the flush, a rotation's foreground seal
// allocated ~2 MB in its flush, and the journal append row's peak was set there.

fn afp_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_fparts_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn afp_body(tag int, n int) []u8 {
	mut b := []u8{cap: n}
	for k in 0 .. n {
		b << u8((tag * 131 + k * 7 + (k >> 9)) & 0xff)
	}
	return b
}

fn afp_open(dir string) &PackObjectBackend {
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(64 << 20)
	be.set_runs_on(true)
	be.seed_index() or { panic(err) }
	return be
}

fn test_crc32_ieee_more_continues_197() {
	msg := afp_body(5, 100_003)
	for cut in [0, 1, 7, 8, 31, 32, 4096, 50_001, 100_003] {
		got := crc32_ieee_more(crc32_ieee(msg[..cut]), msg[cut..])
		assert got == crc32.sum(msg), 'continued at ${cut}'
		assert crc32_ieee_soft_more(crc32_ieee_soft(msg[..cut]), msg[cut..]) == crc32.sum(msg), 'soft continued at ${cut}'
	}
	assert crc32_ieee_more(0, msg) == crc32.sum(msg)
}

fn test_a_bulk_flush_writes_large_bodies_in_place_197() {
	d := afp_dir('bulk')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := afp_open(d)
	mut names := [][]u8{}
	mut bodies := [][]u8{}
	// 32 objects of 64 KB (2 MB) between small ones, and a run record
	for i in 0 .. 32 {
		big := afp_body(i, 64 * 1024 + i)
		names << be.put_object(big) or { panic(err) }
		bodies << big
		small := afp_body(1000 + i, 200 + i)
		names << be.put_object(small) or { panic(err) }
		bodies << small
	}
	be.run_stage(afp_body(77, 5000)) or { panic(err) }
	a0 := gc_thread_allocated()
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t1\n') or { panic(err) }
	used := gc_thread_allocated() - a0
	assert used < 512 * 1024, 'a 2 MB flush allocated ${used} B (its bodies copied into the flush buffer)'
	for i, h in names {
		got := be.get_object(h) or { panic('object ${i} not found after the flush') }
		assert got == bodies[i], 'object ${i} read back wrong'
	}
	assert be.run_count() == 1
	// the log reads back from disk: every record's crc checks
	be2 := afp_open(d)
	for i, h in names {
		got := be2.get_object(h) or { panic('object ${i} not found after a reopen') }
		assert got == bodies[i], 'object ${i} read back wrong after a reopen'
	}
	assert be2.run_count() == 1
}

// the journal append's commits run deferred (P24X, CX_2037_LEADIO on by default): the
// group-commit leader writes the append after the op-lock, and its large bodies go from
// the pending objects too (a rotation's seal commits on that path)
fn test_a_deferred_bulk_flush_writes_large_bodies_in_place_197() {
	d := afp_dir('lead')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := afp_open(d)
	// the log first (a missing log's append is not deferred: append_place refuses it)
	be.put_object(afp_body(9, 64)) or { panic(err) }
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t0\n') or { panic(err) }
	be.set_defer_sync(true)
	be.set_leadio(true)
	mut names := [][]u8{}
	mut bodies := [][]u8{}
	for i in 0 .. 32 {
		big := afp_body(50 + i, 64 * 1024 + 3 * i)
		names << be.put_object(big) or { panic(err) }
		bodies << big
		small := afp_body(2000 + i, 100 + i)
		names << be.put_object(small) or { panic(err) }
		bodies << small
	}
	a0 := gc_thread_allocated()
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t1\n') or { panic(err) }
	used := gc_thread_allocated() - a0
	assert used < 512 * 1024, 'a deferred 2 MB flush allocated ${used} B (its bodies copied into the flush buffer)'
	mut io := be.leadio_pending()
	assert io != unsafe { nil }, 'the flush was not deferred'
	assert leadio_write(mut io), 'the leader write failed'
	be.leadio_settle() or { panic(err) }
	for i, h in names {
		got := be.get_object(h) or { panic('object ${i} not found after the settle') }
		assert got == bodies[i], 'object ${i} read back wrong'
	}
	be2 := afp_open(d)
	for i, h in names {
		got := be2.get_object(h) or { panic('object ${i} not found after a reopen') }
		assert got == bodies[i], 'object ${i} read back wrong after a reopen'
	}
}
