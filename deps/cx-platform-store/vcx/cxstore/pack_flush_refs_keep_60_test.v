module cxstore

import os

// cx-platform-store#60 cut 8 (store-put16, 11-25): after cut 7 a put's flush
// still allocated 581 B for a 682 B append. A probe of active_flush_rl's
// pieces (box-d3, sp16/p8.log) put 233 B on the log index's growth (live,
// not garbage) and 347 B on one line: `b.active_refs << refs`. V's `<<` of a
// string variable clones it (cgen infix.v, needs_clone), so the log kept a
// copy of the refs text (~282 B) and the caller's own text (store_refs_blob:
// a fresh buffer per put, never written again) became garbage at once. The
// log keeps the caller's text itself.

fn prk_obj(i int, j int) []u8 {
	return '[o put=${i} part=${j} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()
}

fn prk_refs(i int) string {
	h := '0'.repeat(58) + '${100000 + i}'
	return 'D\tsha2-256:${h}\t${h}\nA\t${h}\tsha2-256:${h}\n'
}

fn test_a_flush_keeps_the_callers_refs_text_not_a_copy() {
	dir := os.join_path(os.vtmp_dir(), 'cx_prk60_${os.getpid()}')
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
			b.put_object(prk_obj(-1 - i, j)) or { panic(err) }
		}
		b.flush_with_refs(prk_refs(1000000 + i)) or { panic(err) }
	}
	k := 2000
	mut refs := []string{cap: k}
	for i in 0 .. k {
		refs << prk_refs(i)
	}
	mut spent := u64(0)
	mut copies := 0
	for i in 0 .. k {
		for j in 0 .. 3 {
			b.put_object(prk_obj(i, j)) or { panic(err) }
		}
		a0 := gc_total_allocated()
		b.flush_with_refs(refs[i]) or { panic(err) }
		spent += gc_total_allocated() - a0
		kept := b.active_refs.last()
		if rec_arena_on() {
			// cx-private#2037 P22X step 3 (CX_2037_LEANAPP=1): the log keeps the text in its
			// record arena, outside the collector — a copy by design, never a collector one
			// (the bytes the collector spends are bounded below as without the switch)
			if kept.str == refs[i].str || kept != refs[i] {
				copies++
			}
		} else if kept.str != refs[i].str {
			copies++
		}
	}
	per := spent / u64(k)
	assert copies == 0, '${copies} of ${k} flushes kept a copy of the refs text, not the caller\'s'
	// left: the log index's chunks (~233 B for three objects) and the refs
	// list's doubling (~65 B), both live. Before: 581 B (cut 7's GREEN).
	assert per <= 340, 'a put\'s flush allocated ${per} B'
	// the log reads back every refs record after the reopen
	b.release()
	mut r := open_pack_object_backend(dir)
	r.set_active_seal(1 << 20)
	r.seed_index() or { panic(err) }
	assert r.active_refs.len == 64 + k, 'refs records ${r.active_refs.len}'
	assert r.active_refs[64 + k / 2] == refs[k / 2]
	assert r.active_refs[64 + k - 1] == refs[k - 1]
	r.release()
}
