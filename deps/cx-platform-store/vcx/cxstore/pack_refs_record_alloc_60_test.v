module cxstore

import os

// cx-platform-store#60 (store-put12, 11-25): every put flushes, and the flush
// framed its refs record by packing the lines into a buffer of their own
// (digest_pack: a fresh []u8 the size of the lines) and copying that into the
// append buffer. The packed form is built in a buffer the backend keeps.

fn prr_refs(i int) string {
	h := '0'.repeat(60) + '${1000 + i}'
	return 'D\tsha2-256:${h}\t${h}\nA\t${h}\tsha2-256:${h}\n'
}

fn test_a_flush_packs_its_refs_record_without_a_buffer_of_its_own() {
	dir := os.join_path(os.vtmp_dir(), 'cx_prr60_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.active_text_refs = false // a v4 log: the refs record is packed
	k := 2000
	mut all := []string{cap: k}
	for i in 0 .. k {
		all << prr_refs(i)
	}
	// each flush frames into an append buffer of its own, sized up front
	// (active_flush_rl); a buffer is not reused across the reads, since V's
	// clear() drops one that was sliced (the record's crc reads a slice)
	mut warm := []u8{cap: 4096}
	b.put_refs_record(mut warm, all[0])
	mut spent := u64(0)
	for i in 0 .. k {
		mut buf := []u8{cap: 4096}
		a0 := gc_total_allocated()
		b.put_refs_record(mut buf, all[i])
		a1 := gc_total_allocated()
		spent += a1 - a0
		assert buf == pack_active_refs_record(all[i], false)
	}
	per := spent / u64(k)
	// before: the packed lines in a buffer of their own (cap = the text, 282 B)
	assert per <= 16, 'framing a put\'s refs record allocated ${per} B beside the append buffer'
	// a v2 log's text record is the lines themselves, and still allocates nothing
	b.active_text_refs = true
	mut buf := []u8{cap: 4096}
	t0 := gc_total_allocated()
	b.put_refs_record(mut buf, all[1])
	t1 := gc_total_allocated()
	assert buf == pack_active_refs_record(all[1], true)
	assert t1 - t0 <= 16
}
