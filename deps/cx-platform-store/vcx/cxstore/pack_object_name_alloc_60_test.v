module cxstore

import crypto.sha256
import rand

// cx-platform-store#60 cut 11 (store-put17, 11-25): object_name was
// sha256.sum256, and vlib's digest keeps its state in heap arrays (h, x) and
// copies itself to finish: ~366 B to name one object, the largest piece left
// of a put's allocation. The name is the same SHA-256; only its 32 bytes are
// allocated.

fn test_object_name_is_sha256() {
	mut buf := []u8{cap: 300}
	for n in 0 .. 300 {
		assert object_name(buf) == sha256.sum256(buf), 'length ${n}'
		buf << u8((n * 131 + 7) & 0xff)
	}
	for _ in 0 .. 64 {
		p := rand.bytes(rand.intn(5000) or { 0 }) or { panic(err) }
		assert object_name(p) == sha256.sum256(p)
	}
	big := []u8{len: (1 << 20) + 13, init: u8(index * 7)}
	assert object_name(big) == sha256.sum256(big)
	assert object_name('abc'.bytes()).hex() == 'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad'
}

fn test_naming_an_object_allocates_its_name_only() {
	objs := [][]u8{len: 2000, init: '[o n=${index} text="amber basin cedar delta ember fjord grove heath inlet jetty"]'.bytes()}
	a0 := gc_total_allocated()
	for o in objs {
		_ = object_name(o)
	}
	per := (gc_total_allocated() - a0) / u64(objs.len)
	assert per <= 48, 'naming an object allocated ${per} B'
}
