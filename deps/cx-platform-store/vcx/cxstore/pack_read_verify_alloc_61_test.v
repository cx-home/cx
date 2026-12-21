module cxstore

import crypto.sha256
import os
import rand

// cx-platform-store#61 (the read arm's p99; store-put18, 11-25): a pack read
// self-verifies the payload against its entry's name, and the verify was
// sha256.sum256 — vlib's digest keeps its state in heap arrays and copies
// itself to finish: 449 B a get for a raw entry whose payload is a view of
// the pack's own bytes (box-d3 sp18/red12b.log). object_name_is checks
// the name with the state on the stack and allocates nothing; what a get
// allocates after it is the lookup's own (83 B, sp18/green12.log).

fn test_object_name_is_the_sha256_check() {
	mut buf := []u8{cap: 300}
	for n in 0 .. 300 {
		want := sha256.sum256(buf)
		assert object_name_is(buf, want), 'length ${n}'
		mut bad := want.clone()
		bad[n % 32] ^= 1
		assert !object_name_is(buf, bad), 'length ${n}: a wrong name passed'
		buf << u8((n * 131 + 7) & 0xff)
	}
	for _ in 0 .. 32 {
		p := rand.bytes(rand.intn(5000) or { 0 }) or { panic(err) }
		assert object_name_is(p, sha256.sum256(p))
	}
	assert !object_name_is('abc'.bytes(), []u8{len: 31})
}

fn test_a_raw_get_allocates_nothing_to_verify() {
	path := os.join_path(os.temp_dir(), 'cxstore_read_verify_61_${os.getpid()}.cxpack')
	defer {
		os.rm(path) or {}
	}
	payloads := [][]u8{len: 500, init: '[o n=${index} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()}
	write_pack(path, payloads) or { panic(err) }
	r := open_pack(path) or { panic(err) }
	names := payloads.map(object_name(it))
	for i, n in names {
		got := r.get(n) or { panic('miss ${i}') }
		assert got == payloads[i]
	}
	a0 := gc_total_allocated()
	for n in names {
		_ = r.get(n) or { panic('miss') }
	}
	per := (gc_total_allocated() - a0) / u64(names.len)
	assert per <= 96, 'a raw get allocated ${per} B (449 with the self-verify through vlib sha256)'
}
