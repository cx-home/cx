module cxstore

import os

// pack_foldlean_2037_test.v — cx-private#2037 P28X slice M5 step (A)
// (CX_2037_FOLDLEAN=1): a segment fold streams its merge through buffers its
// driver holds (FoldScratch) — no per-object record or entry allocation.
// W2's post-adopt burst read 0.75 KB an object for each seg-fold; a unit
// fold of 50,000 objects allocated ~1.2 KB an object, ~0.95 KB of it the two
// fresh entry copies a held pack's descriptor read gives each object
// (CX_2037_PACKFD, default on). With the switch the driver's second fold
// allocates <= 0.1 KB an object, and its merged segment is byte-identical to
// the switch-off fold's (descriptor-read and mapped sources alike).

fn fl_doc(i int, tag string) []u8 {
	return '{"id":"${tag}-${i}","kind":"order","n":${i},"body":"${'abcdefghij'.repeat(5 + i % 50)}"}'.bytes()
}

fn fl_segment(mut be PackObjectBackend, tag string, n int) {
	for i in 0 .. n {
		be.put_object(fl_doc(i, tag)) or { panic(err) }
	}
	be.flush_segment() or { panic(err) }
}

fn fl_with_tmp(plan FoldPlan, tmp string, packfd bool) FoldPlan {
	return FoldPlan{
		...plan
		tmp:    tmp
		packfd: packfd
	}
}

fn test_foldlean_a_held_fold_allocates_under_a_tenth_of_a_kb_an_object() {
	dir := os.join_path(os.temp_dir(), 'cx_foldlean_2037_${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	os.unsetenv('CX_2037_FOLDLEAN')
	mut be := open_pack_object_backend(os.join_path(dir, 'be'))
	assert be.packfd, 'CX_2037_PACKFD is default on: W2 folds read their sources by descriptor'
	fl_segment(mut be, 'a', 25000)
	fl_segment(mut be, 'b', 25000)
	fl_segment(mut be, 'c', 25000)
	fl_segment(mut be, 'd', 25000)
	assert be.segs.len == 4
	warm := be.fold_plan_of(be.segs[0].idx, be.segs[1].idx)
	plan := be.fold_plan_of(be.segs[2].idx, be.segs[3].idx)

	// switch OFF: the base's fold — the shape the red reads
	off_tmp := os.join_path(dir, 'off')
	a0 := gc_thread_allocated()
	n_off := fold_perform(fl_with_tmp(plan, off_tmp, true)) or { panic(err) }
	off_b := gc_thread_allocated() - a0
	assert n_off == 50000
	off_per := off_b / u64(n_off)
	eprintln('foldlean off: ${n_off} objs, ${off_b / 1024} KB, ${off_per} B an object')
	assert off_per > 500, 'the switch-off fold no longer reads its W2 shape (${off_per} B an object)'

	// switch ON: the driver's held scratch, warmed by a first fold
	os.setenv('CX_2037_FOLDLEAN', '1', true)
	defer {
		os.unsetenv('CX_2037_FOLDLEAN')
	}
	mut sc := FoldScratch{}
	w0 := gc_thread_allocated()
	n_w := fold_perform_held(fl_with_tmp(warm, os.join_path(dir, 'warm'), true), mut sc) or {
		panic(err)
	}
	w_b := gc_thread_allocated() - w0
	assert n_w == 50000
	on_tmp := os.join_path(dir, 'on')
	b0 := gc_thread_allocated()
	n_on := fold_perform_held(fl_with_tmp(plan, on_tmp, true), mut sc) or { panic(err) }
	on_b := gc_thread_allocated() - b0
	assert n_on == n_off
	on_per := on_b / u64(n_on)
	eprintln('foldlean on: first fold ${w_b / 1024} KB (${w_b / u64(n_w)} B an object), held fold ${on_b / 1024} KB, ${on_per} B an object')
	assert on_per <= 100, 'a held fold allocates ${on_per} B an object (bar <= 100)'

	// the merged segment is byte-identical on/off
	off_bytes := os.read_bytes(off_tmp) or { panic(err) }
	on_bytes := os.read_bytes(on_tmp) or { panic(err) }
	assert off_bytes.len == on_bytes.len
	assert off_bytes == on_bytes

	// mapped sources (CX_2037_PACKFD=0): the same bytes through the held scratch
	map_tmp := os.join_path(dir, 'mapped')
	n_map := fold_perform_held(fl_with_tmp(plan, map_tmp, false), mut sc) or { panic(err) }
	assert n_map == n_off
	map_bytes := os.read_bytes(map_tmp) or { panic(err) }
	assert map_bytes == off_bytes
	// and the merged pack reads back every object
	r := open_pack(on_tmp) or { panic(err) }
	assert int(r.count) == n_off
	assert r.get(object_name(fl_doc(7, 'c'))) or { []u8{} } == fl_doc(7, 'c')
	assert r.get(object_name(fl_doc(24999, 'd'))) or { []u8{} } == fl_doc(24999, 'd')
	be.release()
}
