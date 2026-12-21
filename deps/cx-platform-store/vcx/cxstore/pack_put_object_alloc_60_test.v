module cxstore

import os

// cx-platform-store#60 cut 10 (store-put17, 11-25): put_object named its
// object in hex (~65 B) on every call although the hex is read only past the
// staged list's scan (a bulk flush) — a put of a handful of objects never
// reads it. And the durable check (is_held_durable: the active log's index,
// the sealing log, each held pack's filter and footer index) must cost
// nothing: it runs for every staged object.
//
// The bound: a put_object costs what object_name costs (its digest) plus
// the staged list's own growth, nothing per call beside.

fn ppo_obj(i int, j int) []u8 {
	return '[o put=${i} part=${j} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()
}

fn ppo_backend(dir string) &PackObjectBackend {
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	mut b := open_pack_object_backend(dir)
	b.set_active_seal(1 << 20)
	b.active_text_refs = false
	b.defer_sync = true
	// durable objects in the active log to probe
	for i in 0 .. 64 {
		for j in 0 .. 3 {
			b.put_object(ppo_obj(-1 - i, j)) or { panic(err) }
		}
		b.flush_with_refs('') or { panic(err) }
	}
	return b
}

fn test_the_durable_check_allocates_nothing() {
	dir := os.join_path(os.vtmp_dir(), 'cx_ppo60a_${os.getpid()}')
	mut b := ppo_backend(dir)
	defer {
		b.release()
		os.rmdir_all(dir) or {}
	}
	k := 2000
	mut names := [][]u8{cap: k}
	for i in 0 .. k {
		names << object_name(ppo_obj(i, 0))
	}
	held := object_name(ppo_obj(-5, 1))
	a0 := gc_total_allocated()
	mut hits := 0
	for i in 0 .. k {
		if b.is_held_durable('', names[i]) {
			hits++
		}
		if b.is_held_durable('', held) {
			hits++
		}
	}
	spent := gc_total_allocated() - a0
	assert hits == k, 'the durable check answered ${hits} of ${k} held'
	assert spent <= 64, 'the durable check allocated ${spent} B over ${2 * k} calls'
}

fn test_a_put_object_costs_its_digest_and_no_name() {
	dir := os.join_path(os.vtmp_dir(), 'cx_ppo60b_${os.getpid()}')
	mut b := ppo_backend(dir)
	defer {
		b.release()
		os.rmdir_all(dir) or {}
	}
	k := 2000
	mut objs := [][]u8{cap: 3 * k}
	for i in 0 .. k {
		for j in 0 .. 3 {
			objs << ppo_obj(i, j)
		}
	}
	// what the digest alone costs, the same objects
	d0 := gc_total_allocated()
	for x in 0 .. 3 * k {
		_ = object_name(objs[x])
	}
	digest := (gc_total_allocated() - d0) / u64(k)
	mut spent := u64(0)
	for i in 0 .. k {
		// the staged list's growth is not the put's: room for three first
		b.pending = []KeyedPayload{cap: 4}
		a0 := gc_total_allocated()
		for j in 0 .. 3 {
			b.put_object(objs[i * 3 + j]) or { panic(err) }
		}
		// a re-put of a staged object is a no-op
		b.put_object(objs[i * 3]) or { panic(err) }
		spent += gc_total_allocated() - a0
		assert b.pending.len == 3, 'a re-staged object was staged twice'
		b.flush_with_refs('') or { panic(err) }
	}
	per := spent / u64(k)
	// four digests (the re-put names its object too) and nothing else, 24 B of slack
	bound := digest * 4 / 3 + 24
	assert per <= bound, 'a put of three objects + a re-put allocated ${per} B (the digests ${digest * 4 / 3} B)'
	// a bulk flush (past the scan) still dedups
	for x in 0 .. 40 {
		b.put_object(ppo_obj(-1000 - x, 0)) or { panic(err) }
		b.put_object(ppo_obj(-1000 - x, 0)) or { panic(err) }
	}
	assert b.pending.len == 40
	assert b.has_object(object_name(ppo_obj(-1003, 0)))
	assert b.object_count() == 3 * (64 + k) + 40
	b.flush_with_refs('') or { panic(err) }
}
