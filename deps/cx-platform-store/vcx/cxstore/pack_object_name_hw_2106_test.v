module cxstore

import crypto.sha256
import time

// https://github.com/cx-home/cx-private/issues/2106 R2 L2: every pack read
// re-hashes the object it returns (self-verify, cx-platform-store#61), and the
// software SHA-256 rounds were a third of a journal fold (sample of
// r12.cx on L1, box-d3). Where the CPU has SHA instructions (ARMv8 SHA2,
// x86-64 SHA-NI) object_name takes them; the name is the same bytes.

fn test_object_name_takes_the_cpu_sha_rounds_where_it_has_them() {
	assert object_name_hw_used() == (C.cx_sha256_has_hw() == 1), 'cpu sha ${C.cx_sha256_has_hw()}, object_name hw ${object_name_hw_used()}'
}

fn test_hw_and_software_names_agree() {
	mut buf := []u8{cap: 400}
	for n in 0 .. 400 {
		want := sha256.sum256(buf)
		assert object_name(buf) == want, 'length ${n}'
		assert object_name_soft(buf) == want, 'soft length ${n}'
		assert object_name_is(buf, want), 'is length ${n}'
		mut bad := want.clone()
		bad[n % 32] ^= 1
		assert !object_name_is(buf, bad), 'is (flipped) length ${n}'
		buf << u8((n * 151 + 3) & 0xff)
	}
	big := []u8{len: (1 << 20) + 61, init: u8(index * 13)}
	assert object_name(big) == sha256.sum256(big)
}

fn test_naming_with_the_cpu_rounds_is_at_least_twice_as_fast() {
	if C.cx_sha256_has_hw() != 1 {
		return
	}
	p := []u8{len: 4 << 20, init: u8(index * 7)}
	mut hw := i64(1) << 62
	mut sw := i64(1) << 62
	for _ in 0 .. 5 {
		t0 := time.now()
		_ = object_name(p)
		t1 := time.now()
		_ = object_name_soft(p)
		t2 := time.now()
		hw = if (t1 - t0).microseconds() < hw { (t1 - t0).microseconds() } else { hw }
		sw = if (t2 - t1).microseconds() < sw { (t2 - t1).microseconds() } else { sw }
	}
	assert hw * 2 <= sw, '4 MB named in ${hw} us with the cpu rounds vs ${sw} us in software'
}
