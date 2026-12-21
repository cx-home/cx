module code

import cx
import os

// bytes_octets_verbs_test.v — https://github.com/cx-home/cx-private/issues/2052 (mandelbrot 16000,
// cx build --native: peak 8.2 MB against Go's 4.8 on box-p arm64, 1.73 — bar 1.05). Each row is
// [$bytes:pack …] (2,000 octets, held as a 4,000-digit image), each block of 64 rows a
// [$bytes:concat …] (128 KB of bitmap, a 256 KB image written digit by digit from the rows'
// images) and [$io:append-file-bytes …] decoded the image again to write it: twice the bitmap in
// garbage a block, which the collector's slack is over. The bytes verbs now answer values held as
// their octets (cx-core-data's sv_octets — what read-bytes answers), concat of such parts is their
// octets end to end, and a write writes them where they are. Every other reader gets the image.

fn testsuite_begin() {
	caps_set_all()
}

fn bov_seq(items []cx.Node) cx.Node {
	return cx.mk_sequence_node(cx.SequenceNode{ items: items })
}

fn bov_ints(vals []int) cx.Node {
	mut items := []cx.Node{cap: vals.len}
	for v in vals {
		items << cx.mk_int(v)
	}
	return bov_seq(items)
}

fn bov_call(verb string, args []cx.Node) cx.Node {
	return bytes_stdlib_builtin(verb, args) or { panic('${verb}: no answer') }
}

// the bar: pack answers its octets, and its image is the image as before
fn test_pack_answers_a_value_held_as_its_octets() {
	row := bov_call('bytes-pack', [cx.mk_string('4B'), bov_ints([0, 255, 16, 65])])
	assert row.is_scalar_node() && row.scalar_kind() == .bytes_type
	o := row.bytes_octets() or {
		assert false, 'pack answered an image, not its octets'
		return
	}
	assert o.bytes() == [u8(0), 255, 16, 65]
	assert row.string_value() == '0x00ff1041'
}

// concat of values held as octets is their octets end to end; with an image or a string among
// the parts the answer is the same value
fn test_concat_of_octets_is_their_octets_end_to_end() {
	a := bov_call('bytes-pack', [cx.mk_string('3B'), bov_ints([1, 2, 3])])
	b := bov_call('bytes-pack', [cx.mk_string('2B'), bov_ints([254, 255])])
	e := bov_call('bytes-pack', [cx.mk_string('0B'), bov_ints([])])
	before := g_bytes_concat_octets
	cat := bov_call('bytes-concat', [bov_seq([a, e, b, a])])
	assert g_bytes_concat_octets == before + 1, 'parts held as octets were not joined as octets'
	co := cat.bytes_octets() or { panic('the concat holds no octets') }
	assert co.bytes() == [u8(1), 2, 3, 254, 255, 1, 2, 3]
	assert cat.string_value() == '0x010203feff010203'
	img := cx.mk_scalar(.bytes_type, cx.sv_string('0xFEFF'))
	mixed := bov_call('bytes-concat', [bov_seq([a, img, a])])
	assert mixed.string_value() == '0x010203feff010203'
	none_ := bov_call('bytes-concat', [bov_seq([])])
	assert none_.string_value() == '0x'
	// the verbs over octets: the answers as over the image
	for verb in ['bytes-length', 'bytes-to-hex', 'bytes-to-base64', 'bytes-is-empty'] {
		x := bov_call(verb, [cat])
		y := bov_call(verb, [cx.mk_scalar(.bytes_type, cx.sv_string('0x010203feff010203'))])
		assert cx.scalar_value_str_public(x.scalar_value()) == cx.scalar_value_str_public(y.scalar_value()), verb
	}
	sl := bov_call('bytes-slice', [cat, cx.mk_int(2), cx.mk_int(5)])
	sl2 := bov_call('bytes-slice', [cx.mk_scalar(.bytes_type, cx.sv_string('0x010203feff010203')), cx.mk_int(2), cx.mk_int(5)])
	assert sl.string_value() == sl2.string_value()
}

// a write of a value held as octets writes them: write-file-bytes, append-file-bytes, write-bytes
fn test_the_writes_write_the_octets() {
	dir := os.join_path(os.temp_dir(), 'cx-bytes-octets-verbs-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, 'out.bin')
	a := bov_call('bytes-pack', [cx.mk_string('4B'), bov_ints([0, 255, 10, 65])])
	b := bov_call('bytes-pack', [cx.mk_string('2B'), bov_ints([128, 13])])
	assert a.bytes_octets() != none
	io_stdlib_builtin('io-write-file-bytes', [cx.mk_string(path), a]) or { panic('no write') }
	io_stdlib_builtin('io-append-file-bytes', [cx.mk_string(path), b]) or { panic('no append') }
	h := io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string('a')]) or { panic('no open') }
	io_stdlib_builtin('io-write-bytes', [h, a]) or { panic('no write-bytes') }
	io_stdlib_builtin('io-close', [h]) or { panic('no close') }
	assert (os.read_bytes(path) or { panic(err) }) == [u8(0), 255, 10, 65, 128, 13, 0, 255, 10, 65]
	os.rmdir_all(dir) or {}
}

// https://github.com/cx-home/cx-private/issues/2170 (one call a byte): a decoder that walks a
// value with [$bytes:at $x $i] and [$bytes:slice $x $a $b] (the MySQL binlog and pgoutput
// decoders of cx-platform-connector) paid a copy of ALL of $x on every read — arg_bytes answers
// the held octets copied — so n reads of an n-byte value were n^2 bytes (v0.18.0, 1,000 /
// 2,000 / 4,000 reads of a 9 / 18 / 36 KB value: peak 19.7 / 47.5 / 176.8 MB). A read of one
// octet, or of a slice, now reads the held octets where they lie: the bytes a read allocates do
// not grow with the value's length.
fn bov_octets_of_len(n int) cx.Node {
	mut vals := []int{cap: n}
	for i in 0 .. n {
		vals << i % 251
	}
	return bov_call('bytes-pack', [cx.mk_string('${n}B'), bov_ints(vals)])
}

fn bov_read_bytes(x cx.Node, verb string, reads int) i64 {
	a0 := gc_thread_allocated()
	for i in 0 .. reads {
		_ = if verb == 'bytes-at' {
			bov_call(verb, [x, cx.mk_int(i)])
		} else {
			bov_call(verb, [x, cx.mk_int(i), cx.mk_int(i + 8)])
		}
	}
	return i64(gc_thread_allocated() - a0)
}

fn test_a_read_of_held_octets_does_not_copy_the_value() {
	small := bov_octets_of_len(1024)
	big := bov_octets_of_len(64 * 1024)
	assert big.bytes_octets() != none
	for verb in ['bytes-at', 'bytes-slice'] {
		s := bov_read_bytes(small, verb, 1000)
		b := bov_read_bytes(big, verb, 1000)
		println('${verb}: 1,000 reads of a 1 KB value ${s} B, of a 64 KB value ${b} B')
		// the same 1,000 reads: a value 64x longer may cost a few bytes more, never its length a read
		assert b < s + 64 * 1024, '${verb}: 1,000 reads of a 64 KB value allocated ${b} B, of a 1 KB value ${s} B (${(b - s) / 1000} B more a read: the value copied each read)'
	}
	// the answers are those over the image
	img := cx.mk_scalar(.bytes_type, cx.sv_string(big.string_value()))
	for i in [0, 1, 250, 65535] {
		assert bov_call('bytes-at', [big, cx.mk_int(i)]).int_value() == bov_call('bytes-at', [img, cx.mk_int(i)]).int_value()
	}
	for r in [[0, 8], [65530, 65536], [-6, -1], [5, 5], [70000, 70008], [-70000, 3]] {
		x := bov_call('bytes-slice', [big, cx.mk_int(r[0]), cx.mk_int(r[1])])
		y := bov_call('bytes-slice', [img, cx.mk_int(r[0]), cx.mk_int(r[1])])
		assert x.string_value() == y.string_value(), 'slice ${r}'
	}
	for i in [65536, -1] {
		x := bov_err_code(bov_call('bytes-at', [big, cx.mk_int(i)]))
		assert x != '' && x == bov_err_code(bov_call('bytes-at', [img, cx.mk_int(i)])), 'at ${i}'
	}
}

fn bov_err_code(n cx.Node) string {
	if n.is_element() && n.element_head().name == 'err' {
		for a in n.element().attrs {
			if a.name == 'code' && a.value.is_string() {
				return a.value.string_value()
			}
		}
	}
	return ''
}

// the growth row (design-patterns-c, 20:25): n reads of a 9n-byte value at n = 1,000 / 2,000 /
// 4,000 — the bytes a read allocates do not grow with the value (<= 1.1x across the three), so
// the whole walk is <= 2.2x a doubling
fn test_a_walk_of_n_reads_of_a_9n_byte_value_grows_with_n_alone() {
	for verb in ['bytes-at', 'bytes-slice'] {
		mut per := []f64{}
		mut tot := []i64{}
		for n in [1000, 2000, 4000] {
			x := bov_octets_of_len(9 * n)
			b := bov_read_bytes(x, verb, n)
			tot << b
			per << f64(b) / f64(n)
		}
		println('${verb}: 1,000 / 2,000 / 4,000 reads of a 9 / 18 / 36 KB value: ${tot[0]} / ${tot[1]} / ${tot[2]} B (${per[0]:.1f} / ${per[1]:.1f} / ${per[2]:.1f} B a read)')
		assert per[2] <= per[0] * 1.1 && per[1] <= per[0] * 1.1, '${verb}: bytes a read grew with the value: ${per}'
		assert f64(tot[1]) <= 2.2 * f64(tot[0]) && f64(tot[2]) <= 2.2 * f64(tot[1]), '${verb}: ${tot}'
	}
}

// every bytes verb that only reads its operand reads a value held as its octets in place
// (arg_bytes_ro): 1,000 calls on a 64 KB value allocate what they do on a 1 KB value
fn test_the_read_only_verbs_do_not_copy_their_operand() {
	small := bov_octets_of_len(1024)
	big := bov_octets_of_len(64 * 1024)
	needle := bov_call('bytes-pack', [cx.mk_string('2B'), bov_ints([0, 1])])
	calls := {
		'bytes-is-empty':    fn (x cx.Node, k cx.Node) []cx.Node { return [x] }
		'bytes-head':        fn (x cx.Node, k cx.Node) []cx.Node { return [x, cx.mk_int(4)] }
		'bytes-tail':        fn (x cx.Node, k cx.Node) []cx.Node { return [x, cx.mk_int(4)] }
		'bytes-starts-with': fn (x cx.Node, k cx.Node) []cx.Node { return [x, k] }
		'bytes-ends-with':   fn (x cx.Node, k cx.Node) []cx.Node { return [x, k] }
		'bytes-find':        fn (x cx.Node, k cx.Node) []cx.Node { return [x, k] }
		'bytes-contains':    fn (x cx.Node, k cx.Node) []cx.Node { return [x, k] }
		'bytes-equals':      fn (x cx.Node, k cx.Node) []cx.Node { return [x, k] }
		'bytes-ct-equals':   fn (x cx.Node, k cx.Node) []cx.Node { return [x, k] }
		'bytes-unpack':      fn (x cx.Node, k cx.Node) []cx.Node { return [cx.mk_string('>H'), x] }
	}
	for verb, mk in calls {
		mut got := []i64{}
		for x in [small, big] {
			a0 := gc_thread_allocated()
			for _ in 0 .. 1000 {
				_ = bov_call(verb, mk(x, needle))
			}
			got << i64(gc_thread_allocated() - a0)
		}
		println('${verb}: 1,000 calls on a 1 KB / 64 KB value: ${got[0]} / ${got[1]} B')
		assert got[1] < got[0] + 64 * 1024, '${verb}: 1,000 calls on a 64 KB value allocated ${got[1]} B, on a 1 KB value ${got[0]} B'
	}
	// the answers are those over the image
	img := cx.mk_scalar(.bytes_type, cx.sv_string(big.string_value()))
	for verb in ['bytes-head', 'bytes-tail', 'bytes-to-hex', 'bytes-to-base64', 'bytes-to-base64-url', 'bytes-to-base32', 'bytes-to-base58', 'bytes-to-string-latin1', 'bytes-to-hex-upper'] {
		args_a := if verb in ['bytes-head', 'bytes-tail'] { [big, cx.mk_int(9)] } else { [big] }
		args_b := if verb in ['bytes-head', 'bytes-tail'] { [img, cx.mk_int(9)] } else { [img] }
		assert cx.scalar_value_str_public(bov_call(verb, args_a).scalar_value()) == cx.scalar_value_str_public(bov_call(verb, args_b).scalar_value()), verb
	}
	for verb in ['bytes-find', 'bytes-contains', 'bytes-starts-with', 'bytes-ends-with', 'bytes-equals', 'bytes-is-empty'] {
		args_a := if verb == 'bytes-is-empty' { [big] } else { [big, needle] }
		args_b := if verb == 'bytes-is-empty' { [img] } else { [img, needle] }
		assert cx.scalar_value_str_public(bov_call(verb, args_a).scalar_value()) == cx.scalar_value_str_public(bov_call(verb, args_b).scalar_value()), verb
	}
}
