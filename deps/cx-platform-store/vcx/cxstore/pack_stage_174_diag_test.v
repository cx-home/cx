module cxstore

import cx
import os

// pack_stage_174_diag_test.v — https://github.com/cx-home/cx-platform-store/issues/174 (census
// only): what put-doc's flush of the 12,000-child [index] allocates in the pack backend — the
// sink's objects staged (persist_objects_from) and the flush that writes them
// (flush_with_refs_lin). CX_T174_OUT=<file> gets the line.

fn test_pack_stage_and_flush_of_a_large_index_174() {
	$if !vgc ? {
		return
	}
	n := 12000
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	doc := cx.parse(sb.bytestr()) or { panic('index parse: ${err}') }
	dir := os.join_path(os.vtmp_dir(), 'cx_pst174_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut be := open_pack_object_backend(dir)
	be.set_active_seal(1 << 20)
	be.defer_sync = true
	mut sink := ObjectSink{}
	store_document(mut sink, doc, default_fanout)
	gc_collect()
	mut a0 := gc_total_allocated()
	mut ob := ObjectBackend(be)
	upto := persist_objects_from(mut ob, sink, 0) or { panic(err) }
	a_stage := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	be.flush_with_refs_lin('', '') or { panic(err) }
	a_flush := gc_total_allocated() - a0
	ms_stage := f64(a_stage) / 1e6
	ms_flush := f64(a_flush) / 1e6
	line := 'PACK-174 n=${n} objects=${upto} stage ${ms_stage:.2f} MB (${a_stage / u64(upto)} B an object) | flush ${ms_flush:.2f} MB (${a_flush / u64(upto)} B an object)'
	println(line)
	out := os.getenv('CX_T174_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
	// the stage keeps an index over the staged keys, sized once (114 B an object at 12,389);
	// a bulk flush writes its bodies in place through writev (191 B an object): a hex name
	// a staged object and a buffer holding every small body were 432 + 414 B an object
	$if !windows {
		assert a_stage <= u64(upto) * 160, 'stage ${a_stage / u64(upto)} B an object > 160'
		assert a_flush <= u64(upto) * 240, 'flush ${a_flush / u64(upto)} B an object > 240'
	}
}
