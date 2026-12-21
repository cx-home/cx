module cxstore

import os

// cx-platform-store#16 (PERF-EVID follow-up): the put path's dedup probe never
// lists the store directory. Every new object is a miss, and the miss-refresh
// of is_durable (discover_packs: exists + opendir + readdir + close) ran once
// per staged object — on a 40,000-append journal ~35 % of the writer's main
// thread, all of it system time.

fn put_scan_dir(name string) string {
	d := os.join_path(os.temp_dir(), 'cxstore_put_scan_${os.getpid()}_${name}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn test_a_put_of_a_new_object_lists_no_directory() {
	dir := put_scan_dir('new')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	for s in 0 .. 3 {
		for i in 0 .. 50 {
			b.put_object('seg-${s}-obj-${i}'.bytes()) or { panic(err) }
		}
		b.flush_segment() or { panic(err) }
	}
	before := b.dir_scan_count()
	for i in 0 .. 2000 {
		b.put_object('fresh-${i}'.bytes()) or { panic(err) }
	}
	assert b.dir_scan_count() == before, 'the put path listed the directory ${b.dir_scan_count() - before} times for 2000 new objects'
	assert b.pending_count() == 2000
	// a durable object is still deduplicated from the held-open set
	b.put_object('seg-1-obj-7'.bytes()) or { panic(err) }
	assert b.pending_count() == 2000, 'a flushed object was staged again'
	b.flush_segment() or { panic(err) }
	mut r := open_pack_object_backend(dir)
	got := r.load_objects() or { panic(err) }
	assert got.len == 150 + 2000
	assert got[object_name('fresh-1999'.bytes()).hex()] == 'fresh-1999'.bytes()
}

fn test_a_pack_another_process_wrote_costs_a_duplicate_never_a_loss() {
	dir := put_scan_dir('other')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut a := open_pack_object_backend(dir)
	a.put_object('first'.bytes()) or { panic(err) }
	a.flush_segment() or { panic(err) }
	// a second writer (another process's backend) makes `shared` durable
	mut o := open_pack_object_backend(dir)
	o.load_objects() or { panic(err) }
	o.put_object('shared'.bytes()) or { panic(err) }
	o.flush_segment() or { panic(err) }
	// the first writer does not see it on the put path: it stages it again
	a.put_object('shared'.bytes()) or { panic(err) }
	a.flush_segment() or { panic(err) }
	// but a lookup still finds it (the miss-refresh is the read path's)
	assert a.has_object(object_name('shared'.bytes()))
	mut r := open_pack_object_backend(dir)
	got := r.load_objects() or { panic(err) }
	assert got[object_name('shared'.bytes()).hex()] == 'shared'.bytes()
	assert got[object_name('first'.bytes()).hex()] == 'first'.bytes()
}
