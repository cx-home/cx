module store

// cx-platform-store#189 (NOTE design-store151v 07:43): a laned payload's content address
// (jrun_payload_addr: jrun_sha256_state's hand-padded state, the ARMv8 / SHA-NI / soft step,
// then the tagged hex) equals `<cx_default_hash_algo>:` + crypto.sha256's digest in hex, at
// every padding boundary — lengths 0, 1, 55, 56, 63, 64, 65, 119, 120, 128 and 1,000 — over
// text bytes and over every byte value; jrun_miss_key_at (the same state) answers the
// digest's first word.
import crypto.sha256
import cx

fn pa189_want(p string) string {
	return '${cx.cx_default_hash_algo}:${sha256.sum256(p.bytes()).hex()}'
}

fn test_a_payload_address_is_the_sha256_of_its_bytes_at_every_padding_boundary_189() {
	mut fails := []string{}
	mut n := 0
	for l in [0, 1, 55, 56, 63, 64, 65, 119, 120, 128, 1000] {
		text := []u8{len: l, init: u8(`a` + index % 26)}.bytestr()
		mut raw := []u8{len: l, init: u8((index * 37 + 11) % 256)}
		bin := raw.bytestr()
		for p in [text, bin] {
			got := jrun_payload_addr(p)
			want := pa189_want(p)
			if got != want {
				fails << 'length ${l}: ${got} != ${want}'
			}
			d := sha256.sum256(p.bytes())
			w0 := (u32(d[0]) << 24) | (u32(d[1]) << 16) | (u32(d[2]) << 8) | u32(d[3])
			k := jrun_miss_key_at(p.str, p.len)
			if k != w0 {
				fails << 'length ${l}: miss key ${k:08x} != ${w0:08x}'
			}
			n++
		}
	}
	println('PA-189 ${n} payloads at 11 lengths: ${fails.len} differ')
	assert fails.len == 0, 'cx-platform-store#189: ${fails.join('; ')}'
}
