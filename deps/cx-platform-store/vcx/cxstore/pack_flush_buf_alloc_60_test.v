module cxstore

import os

// cx-platform-store#60 (store-put15, 11-25): every put flushes, and the flush
// framed its append in a buffer of its own (active_flush_rl: []u8{cap: need},
// ~970 B for a put-doc's objects and refs record) plus an array of the
// objects' offsets in it and the log's path joined twice — about 1.2 KB of
// collector heap a put that is garbage the moment the append returns. On
// b2e987a the flush's record build was 2,831 B a put (store-put15's probe on
// box-d3, the compare write shape). The append buffer, the offsets and
// the path are the backend's own, reused by every flush.

fn pfb_obj(i int, j int) []u8 {
	return '[o put=${i} part=${j} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()
}

fn pfb_refs(i int) string {
	h := '0'.repeat(58) + '${100000 + i}'
	return 'D\tsha2-256:${h}\t${h}\nA\t${h}\tsha2-256:${h}\n'
}

fn test_a_put_flush_frames_its_append_without_a_buffer_of_its_own() {
	dir := os.join_path(os.vtmp_dir(), 'cx_pfb60_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.active_text_refs = false
	b.defer_sync = true // the background store's shape: no fsync on the append
	// warm: the log exists, its index has chunks, the kept buffers are sized
	for i in 0 .. 64 {
		for j in 0 .. 3 {
			b.put_object(pfb_obj(-1 - i, j)) or { panic(err) }
		}
		b.flush_with_refs(pfb_refs(1000000 + i)) or { panic(err) }
	}
	k := 2000
	mut refs := []string{cap: k}
	for i in 0 .. k {
		refs << pfb_refs(i)
	}
	mut spent := u64(0)
	mut need := u64(0)
	mut keys := map[int][]u8{}
	for i in 0 .. k {
		for j in 0 .. 3 {
			key := b.put_object(pfb_obj(i, j)) or { panic(err) }
			if i in [0, k / 2, k - 1] {
				keys[i * 3 + j] = key
			}
		}
		for p in b.pending {
			need += u64(12 + p.key.len + p.blob.len)
		}
		a0 := gc_total_allocated()
		b.flush_with_refs(refs[i]) or { panic(err) }
		spent += gc_total_allocated() - a0
		need += u64(12 + refs[i].len)
	}
	per := spent / u64(k)
	// left (~580 B): the log index's chunks and the log's list of refs records
	// grow (amortized; live, not garbage) and the flush's pending list and set
	// are reset for the next put. Before: 1,981 B (the append buffer, the
	// offsets and the path joined twice, every flush).
	assert per <= 640, 'a put\'s flush allocated ${per} B for an append of ${need / u64(k)} B'
	// the log reads back every object and refs record the flushes framed
	b.release()
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(1 << 20)
	r.seed_index() or { panic(err) }
	assert r.active_count() == 3 * (64 + k), 'objects in the log after the reopen: ${r.active_count()}'
	for i in [0, k / 2, k - 1] {
		for j in 0 .. 3 {
			key := keys[i * 3 + j]
			got := r.get_object(key) or { panic('object ${i}/${j} unreadable after the reopen') }
			assert object_name(got) == key
		}
	}
	assert r.active_refs.len == 64 + k, 'refs records ${r.active_refs.len}'
	assert r.active_refs[64 + k / 2] == refs[k / 2]
	r.release()
}
