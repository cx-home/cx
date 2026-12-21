module cxstore

import os

// https://github.com/cx-home/cx-platform-store/issues/197: a flush keeps its append buffer
// for the next one up to pack_active_keep_flush (256 KB), so a journal page's flush (its
// run record: about 210 KB at 1,000 records) allocates no append buffer of its own. With the 64 KB bound of the refs and lineage packs, each page's flush
// allocated its buffer again (about 210 B a record on the journal append row). A bulk
// flush past the bound is still its own (not kept).

fn afk_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_log_fkeep_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn afk_body(tag u8, n int) []u8 {
	mut b := []u8{cap: n}
	b << u8(1)
	for k in 1 .. n {
		b << u8((int(tag) * 131 + k * 7) & 0xff)
	}
	return b
}

fn afk_open(dir string) &PackObjectBackend {
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(64 << 20)
	be.set_runs_on(true)
	be.seed_index() or { panic(err) }
	return be
}

fn test_a_page_sized_flush_keeps_its_buffer_197() {
	d := afk_dir('page')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := afk_open(d)
	// https://github.com/cx-home/cx-platform-store/issues/212: the run's body is written from
	// where it lies, so the buffer kept is the records' frames alone
	be.run_stage(afk_body(1, 210_000)) or { panic(err) }
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t1\n') or { panic(err) }
	assert be.flush_buf.cap < 32 * 1024, 'a page-sized flush copied its body (${be.flush_buf.cap} B kept)'
	at := be.flush_buf.data
	be.run_stage(afk_body(2, 200_000)) or { panic(err) }
	a0 := gc_thread_allocated()
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t2\n') or { panic(err) }
	used := gc_thread_allocated() - a0
	assert be.flush_buf.data == at, 'the next page-sized flush allocated its buffer again'
	assert used < 32 * 1024, 'the next page-sized flush allocated ${used} B'
	// both runs read back
	assert be.run_count() == 2
	be2 := afk_open(d)
	assert be2.run_count() == 2
}

fn test_a_bulk_flush_is_not_kept_197() {
	d := afk_dir('bulk')
	defer {
		os.rmdir_all(d) or {}
	}
	mut be := afk_open(d)
	be.run_stage(afk_body(3, 600_000)) or { panic(err) }
	be.flush_with_refs_lin('', 'V\tdocs\tinsert\t1\n') or { panic(err) }
	assert be.flush_buf.cap <= 256 * 1024, 'a bulk flush left its buffer (${be.flush_buf.cap} B)'
}
