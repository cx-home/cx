module cxstore

import os

// active_log_index_test.v — cx-platform-store#17: the active log's in-memory
// index is each object's key bytes and its place in the log file, in a few
// buffers the whole log shares, found through one table of indices. It held a
// key array of its own a object, a hex string of the key and a map slot for
// it — about 200 bytes of collector heap an object in three allocations, 3.3 MB
// for a full 16,384-object log and as much again for the log sealing beside
// it: the largest steady share of the live set of the issue's sixteen writers
// on one store, which the collector's goal then doubles.

fn ali_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx_active_index_${tag}_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn ali_live() i64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size) - i64(u.free_bytes)
}

fn ali_put(mut be PackObjectBackend, round int, n int) [][]u8 {
	mut keys := [][]u8{cap: n}
	for i in 0 .. n {
		keys << be.put_object('[o r=${round} i=${i}]'.bytes()) or { panic(err) }
	}
	be.flush_with_refs('') or { panic(err) }
	return keys
}

// the heap one object adds to the active log's index (a log of 16,384 objects
// past a warm-up of 512; the keys the test keeps are counted out)
const ali_objects = 16384

const ali_bound = i64(96)

fn test_the_active_logs_index_holds_under_96_bytes_an_object() {
	dir := ali_dir('bound')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	_ := ali_put(mut be, 0, 512)
	mut kept := [][]u8{cap: ali_objects}
	keep0 := ali_live()
	for i in 0 .. ali_objects {
		kept << object_name('[o r=1 i=${i}]'.bytes())
	}
	keep1 := ali_live()
	for r in 1 .. 1 + ali_objects / 256 {
		_ := ali_put(mut be, 1000 + r, 256)
	}
	after := ali_live()
	assert be.active_count() == 512 + ali_objects
	per := (after - keep1) / i64(ali_objects)
	eprintln('active log index: ${per} B an object (the kept keys ${(keep1 - keep0) / i64(ali_objects)} B, out)')
	assert per < ali_bound, 'the active log holds ${per} bytes of heap an object (bound ${ali_bound})'
	assert kept.len == ali_objects
}

// the index answers every object it holds, from the log, from a log sealing
// in the background, and from a reopen's replay; a key it does not hold misses
fn test_the_active_logs_index_answers_its_objects_through_a_seal_and_a_reopen() {
	dir := ali_dir('answers')
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	mut keys := [][]u8{}
	for r in 0 .. 8 {
		keys << ali_put(mut be, r, 300)
	}
	assert be.active_count() == 2400
	for i, k in keys {
		assert be.has_object(k), 'object ${i} not held'
		got := be.get_object(k) or { panic('object ${i} unreadable from the log') }
		assert object_name(got) == k
	}
	assert !be.has_object(object_name('absent'.bytes()))
	assert be.get_object(object_name('absent'.bytes())) == none
	// a duplicate put is deduped by the index
	_ := be.put_object('[o r=3 i=7]'.bytes()) or { panic(err) }
	be.flush_with_refs('') or { panic(err) }
	assert be.active_count() == 2400
	// the log rotates out: its objects answer from the sealing log, then from the segment
	spec := be.seal_rotate() or { panic(err) }
	assert be.active_count() == 0
	late := ali_put(mut be, 99, 50)
	for i, k in keys {
		got := be.get_object(k) or { panic('object ${i} unreadable from the sealing log') }
		assert object_name(got) == k
	}
	seal_write(spec) or { panic(err) }
	be.seal_adopt(spec) or { panic(err) }
	for i, k in keys {
		got := be.get_object(k) or { panic('object ${i} unreadable from the sealed segment') }
		assert object_name(got) == k
	}
	be.release()
	mut be2 := open_pack_object_backend(dir)
	be2.set_active_seal(1 << 20)
	be2.seed_index() or { panic(err) }
	assert be2.active_count() == late.len
	for i, k in late {
		got := be2.get_object(k) or { panic('late object ${i} unreadable after the reopen') }
		assert object_name(got) == k
	}
	for i, k in keys {
		assert be2.has_object(k), 'object ${i} lost at the reopen'
	}
	be2.release()
}
