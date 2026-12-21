module cxstore

import os

// cx-platform-store#60 cut 9 (store-put16, 11-25): staging an object put its
// hex name into pending_set, and V's map clones a string key on insert, so
// every staged object (a put-doc stages three, plus an alias name) left a
// ~65 B copy of a name the caller already holds; flush then clears the set.
// A put's staged list is a handful of objects: the backend looks them up by
// a scan of the list's own keys, and builds the set only for a bulk flush.

fn psk_obj(i int, j int) []u8 {
	return '[o stage=${i} part=${j} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()
}

fn test_staging_a_put_s_objects_copies_no_name() {
	dir := os.join_path(os.vtmp_dir(), 'cx_psk60_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.active_text_refs = false
	b.defer_sync = true
	for i in 0 .. 64 {
		for j in 0 .. 3 {
			b.put_object(psk_obj(-1 - i, j)) or { panic(err) }
		}
		b.flush_with_refs('') or { panic(err) }
	}
	k := 2000
	mut objs := [][]u8{cap: 3 * k}
	mut names := [][]u8{cap: 3 * k}
	mut hexes := []string{cap: 3 * k}
	for i in 0 .. k {
		for j in 0 .. 3 {
			o := psk_obj(i, j)
			h := object_name(o)
			objs << o
			names << h
			hexes << h.hex()
		}
	}
	mut spent := u64(0)
	for i in 0 .. k {
		a0 := gc_total_allocated()
		for j in 0 .. 3 {
			x := i * 3 + j
			b.put_digest(names[x], hexes[x], objs[x]) or { panic(err) }
		}
		// staged objects are found again before the flush (dedup + reads)
		assert b.has_object(names[i * 3 + 1])
		b.put_digest(names[i * 3], hexes[i * 3], objs[i * 3]) or { panic(err) }
		spent += gc_total_allocated() - a0
		assert b.pending.len == 3, 'a re-staged object was staged twice'
		b.flush_with_refs('') or { panic(err) }
	}
	per := spent / u64(k)
	// has_object's own hex (~65 B) stays; three staged names copied were ~200 B more
	assert per <= 96, 'staging a put\'s three objects allocated ${per} B'
	// a bulk flush (past the scan) still dedups by the set
	for x in 0 .. 40 {
		b.put_object(psk_obj(-1000 - x, 0)) or { panic(err) }
		b.put_object(psk_obj(-1000 - x, 0)) or { panic(err) }
	}
	assert b.pending.len == 40
	assert b.has_object(object_name(psk_obj(-1000 - 3, 0)))
	assert b.object_count() == 3 * (64 + k) + 40
	b.flush_with_refs('') or { panic(err) }
	b.release()
}
