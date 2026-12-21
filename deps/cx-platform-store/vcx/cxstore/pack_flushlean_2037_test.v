module cxstore

import encoding.hex
import os
import rand

// pack_flushlean_2037_test.v — cx-private#2037 P32X (the 1-writer append's
// flush side). should_compact asks fold_due on every append's flush; it must
// answer exactly what fold_plan answers (a plan or none) for any live segment
// set, below and past the tier-scan bound, at any fold cap — without making
// the plan. And the staged objects' hex names decode as before.

fn fd_backend(sizes []int, cap int) PackObjectBackend {
	mut segs := []SegInfo{}
	for i, s in sizes {
		segs << SegInfo{
			idx:  i + 1
			size: s
		}
	}
	return PackObjectBackend{
		dir:      '/nonexistent-fd'
		segs:     segs
		fold_cap: cap
	}
}

fn test_fold_due_answers_as_fold_plan_for_every_segment_set_2037() {
	rand.seed([u32(2037), 32])
	caps := [0, 64, 1000, 4096, 1 << 20]
	mut checked := 0
	mut due := 0
	for n in 0 .. 41 {
		for cap in caps {
			for _ in 0 .. 60 {
				mut sizes := []int{}
				for _ in 0 .. n {
					sizes << match rand.intn(4) or { 0 } {
						0 { rand.intn(8) or { 0 } }
						1 { 1 << (rand.intn(12) or { 0 }) }
						2 { rand.intn(5000) or { 0 } }
						else { rand.intn(1 << 18) or { 0 } }
					}
				}
				b := fd_backend(sizes, cap)
				mut want := false
				if _ := b.fold_plan() {
					want = true
				}
				got := b.fold_due()
				assert got == want, 'sizes ${sizes} cap ${cap}: fold_due ${got}, fold_plan ${want}'
				assert b.fold_pending() == want
				checked++
				if want {
					due++
				}
			}
		}
	}
	assert checked == 41 * caps.len * 60
	// both answers occur
	assert due > 1000 && due < checked - 1000, 'due ${due} of ${checked}'
}

fn test_hex_names_decode_as_before_2037() {
	rand.seed([u32(2037), 33])
	for _ in 0 .. 2000 {
		n := rand.intn(40) or { 0 }
		mut raw := []u8{len: n}
		for i in 0 .. n {
			raw[i] = u8(rand.intn(256) or { 0 })
		}
		lo := raw.hex()
		assert hex_to_bytes_named(lo) or { panic(err) } == raw
		up := lo.to_upper()
		assert hex_to_bytes_named(up) or { panic(err) } == hex.decode(up) or { panic(err) }
	}
	for bad in ['0', 'abc', 'zz', '0g', 'g0', 'a-', ' 1', '1/', ':0', '@1', 'G0', '`1'] {
		if v := hex_to_bytes_named(bad) {
			assert false, '${bad} decoded to ${v}'
		}
	}
	assert hex_to_bytes_named('') or { panic(err) } == []u8{}
}

// (c) the leader's device flush names the log's device without an fstat an
// append: log_dev reads it once a backend, and it is sync_dev_of's answer
fn test_the_log_device_is_read_once_and_is_the_fstat_answer_2037() {
	path := os.join_path(os.temp_dir(), 'cx_flushlean_dev_${os.getpid()}')
	os.write_file(path, 'x') or { panic(err) }
	defer {
		os.rm(path) or {}
	}
	// os.open_file fills File.fd; os.open_append leaves it 0 (stdin)
	mut f := os.open_file(path, 'a') or { panic(err) }
	defer {
		f.close()
	}
	mut b := fd_backend([], 0)
	want := sync_dev_of(f.fd)
	assert want != 0
	// the answer is the device of THIS file, not of whatever the descriptor
	// number happens to name in the runner (cx-platform-store#159)
	assert want == os.stat(path) or { panic(err) }.dev + 1
	assert b.log_dev(f.fd) == want
	// read once: a later call answers it without the descriptor
	assert b.log_dev(-1) == want
	assert durable_sync_on(f.fd, .full, want)
}

// the packing as it was written before P32X (the reference): digest_pack_into
// answers the same bytes for any input
fn fl_pack_ref(b []u8, mut out []u8) bool {
	mut found := false
	mut run := 0
	for c in b {
		if dpk_is_hex(c) {
			run++
			if run >= 64 {
				found = true
				break
			}
		} else {
			run = 0
		}
	}
	if !found {
		return false
	}
	out.clear()
	mut lit := 0
	mut saved := 0
	mut i := 0
	n := b.len
	for i < n {
		c := b[i]
		if c == `s` && dpk_is_address(b, i) {
			if i > lit {
				out << b[lit..i]
			}
			out << digest_pack_escape
			out << dpk_address
			dpk_put_digest(mut out, b, i + 9)
			saved += 73 - 34
			i += 73
			lit = i
			continue
		}
		if dpk_is_hex(c) {
			j := i + dpk_hex_run(b, i, n - i)
			if j - i >= 64 {
				if i > lit {
					out << b[lit..i]
				}
				for j - i >= 64 {
					out << digest_pack_escape
					out << dpk_hex
					dpk_put_digest(mut out, b, i)
					saved += 64 - 34
					i += 64
				}
				lit = i
			}
			i = j
			continue
		}
		if c == digest_pack_escape {
			if i > lit {
				out << b[lit..i]
			}
			out << digest_pack_escape
			out << dpk_literal
			saved--
			i++
			lit = i
			continue
		}
		i++
	}
	if saved <= 0 {
		return false
	}
	if n > lit {
		out << b[lit..]
	}
	return true
}

fn test_the_packing_answers_as_before_2037() {
	rand.seed([u32(2037), 34])
	alphabet := '0123456789abcdefABCs\t\n:-=sha2-256'.bytes()
	mut packed := 0
	for round in 0 .. 4000 {
		mut b := []u8{}
		parts := rand.intn(8) or { 0 }
		for _ in 0 .. parts {
			match rand.intn(6) or { 0 } {
				0 {
					b << 'sha2-256:'.bytes()
					for _ in 0 .. 64 {
						b << '0123456789abcdef'[rand.intn(16) or { 0 }]
					}
				}
				1 {
					for _ in 0 .. 60 + (rand.intn(80) or { 0 }) {
						b << '0123456789abcdef'[rand.intn(16) or { 0 }]
					}
				}
				2 {
					b << u8(0xfe)
				}
				3 {
					b << 'sha2-256:'.bytes()[..rand.intn(10) or { 0 }]
				}
				else {
					for _ in 0 .. rand.intn(30) or { 0 } {
						b << alphabet[rand.intn(alphabet.len) or { 0 }]
					}
				}
			}
		}
		mut got := []u8{}
		mut want := []u8{}
		g := digest_pack_into(b, mut got)
		w := fl_pack_ref(b, mut want)
		assert g == w, 'round ${round}: ${b.bytestr()}'
		if w {
			assert got == want, 'round ${round}: ${b.bytestr()}'
			assert digest_unpack(got) or { panic(err) } == b
			packed++
		}
	}
	assert packed > 1000
}
