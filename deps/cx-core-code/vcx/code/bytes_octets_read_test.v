module code

import cx
import os

// bytes_octets_read_test.v — https://github.com/cx-home/cx-private/issues/2052 (reverse-complement
// in25m, the streaming port, cx build --native, box-2 arm64). [$bytes:to-string-utf8 [$io:read-bytes
// $in 1048576]] wrote each chunk's `0x…` image (two digits an octet) at the read and decoded it
// again at to-string-utf8: io_read_image, bytes_image_octets and their blocks were ~50 ms of the
// run's ~300 ms of user time, and a 2 MiB image a chunk was written for nothing to read as text.
// A read now hands on the octets it read (cx-core-data's sv_octets): to-string-utf8 checks them
// and answers them as the text — no digit written, no copy — and every other reader gets the
// image it got before.

const bor_libs = "[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/bytes' as=bytes]\n"

fn testsuite_begin() {
	caps_set_all()
}

fn bor_path(name string, content []u8) string {
	dir := os.join_path(os.temp_dir(), 'cx-bytes-octets-read-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	path := os.join_path(dir, name)
	os.write_bytes(path, content) or { panic(err) }
	return path
}

fn bor_text(n int) []u8 {
	line := 'GGCCGGGCGCGGTGGCTCACGCCTGTAATCCCAGCACTTTGGGAGGCCGAGGCGGGCGGATCACCTGAGGTCAGGAG\n'
	mut b := []u8{cap: n + line.len}
	for b.len < n {
		b << line.bytes()
	}
	return b[..n].clone()
}

fn bor_open(path string, mode string) cx.Node {
	return io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string(mode)]) or {
		panic('io-open answered nothing')
	}
}

fn bor_read(h cx.Node, n int) cx.Node {
	return io_stdlib_builtin('io-read-bytes', [h, cx.mk_scalar(.int_type, cx.sv_int(n))]) or {
		panic('io-read-bytes answered nothing')
	}
}

fn bor_eval(prog string) string {
	return (eval_code('', bor_libs + prog, 'cx') or { 'ERR ${err.msg()}' }).trim_space()
}

fn bor_err_code(n cx.Node) string {
	if n.is_element() && n.element_head().name == 'err' {
		for a in n.element().attrs {
			if a.name == 'code' && a.value.is_string() {
				return a.value.string_value()
			}
		}
	}
	return ''
}

fn bor_show(n cx.Node) string {
	if n.is_scalar_node() {
		return '${n.scalar_kind()} ${cx.scalar_value_str_public(n.scalar_value())}'
	}
	c := bor_err_code(n)
	if c != '' {
		return c
	}
	return cx.emit_cx(cx.Document{ elements: [cx.mk_element(cx.Element{ name: 'x', items: [n] })] })
}

fn bor_seq(items []cx.Node) cx.Node {
	return cx.mk_sequence_node(cx.SequenceNode{ items: items })
}

// the bar: a full read is a bytes value holding the octets it read; its image is the image as
// before; to-string-utf8 answers those octets as the text without a copy
fn test_a_read_hands_on_its_octets_and_to_string_takes_them() {
	all := bor_text(100_000)
	path := bor_path('text.fa', all)
	h := bor_open(path, 'r')
	got := bor_read(h, 65536)
	assert got.is_scalar_node() && got.scalar_kind() == .bytes_type
	o := got.bytes_octets() or {
		assert false, 'a read of 65,536 bytes holds no octets (it wrote its image)'
		return
	}
	assert o.len == 65536
	assert o.bytes() == all[..65536]
	assert got.string_value() == '0x' + all[..65536].hex()
	text := bytes_stdlib_builtin('bytes-to-string-utf8', [got]) or { panic('no answer') }
	assert text.is_scalar_node() && text.scalar_kind() == .string_type
	ts := text.string_value()
	assert ts == all[..65536].bytestr()
	assert ts.str == o.str, 'to-string-utf8 copied the octets of a read'
	// the rest: a read under half of what was asked is a value of its own size
	rest := bor_read(h, 65536)
	ro := rest.bytes_octets() or { panic('the short read holds no octets') }
	assert ro.bytes() == all[65536..]
	assert rest.string_value() == '0x' + all[65536..].hex()
	end := bor_read(h, 65536)
	assert end.string_value() == '0x'
	lenn := bytes_stdlib_builtin('bytes-length', [end]) or { panic('no answer') }
	assert lenn.int_value() == 0
	io_stdlib_builtin('io-close', [h]) or { panic('no close') }
}

// every bytes verb answers for the octets what it answers for their image
fn test_the_verbs_answer_octets_as_their_image() {
	raw := [u8(0), 1, 0x41, 0xff, 0x80, 0x7f, 0x0a, 0xc3, 0xa9, 0x10]
	path := bor_path('raw.bin', raw)
	h := bor_open(path, 'r')
	held := bor_read(h, 10)
	io_stdlib_builtin('io-close', [h]) or { panic('no close') }
	assert held.bytes_octets() != none
	img := bytes_node(raw)
	assert img.bytes_octets() == none
	assert held.string_value() == img.string_value()
	for verb in ['bytes-length', 'bytes-to-hex', 'bytes-to-base64', 'bytes-to-string-utf8', 'bytes-to-string-utf8-lossy',
		'bytes-to-string-latin1', 'bytes-to-hex-upper', 'bytes-to-base32', 'bytes-octets', 'bytes-is-empty'] {
		a := bytes_stdlib_builtin(verb, [held]) or { panic('${verb}: no answer for the octets') }
		b := bytes_stdlib_builtin(verb, [img]) or { panic('${verb}: no answer for the image') }
		assert bor_show(a) == bor_show(b), verb
		assert bor_show(a) != '', verb
	}
	assert bor_err_code(bytes_stdlib_builtin('bytes-to-string-utf8', [held]) or { panic('no answer') }) == 'cx-err:CXER2303'
	cat1 := bytes_stdlib_builtin('bytes-concat', [bor_seq([held, img])]) or { panic('no concat') }
	cat2 := bytes_stdlib_builtin('bytes-concat', [bor_seq([img, held])]) or { panic('no concat') }
	assert cat1.string_value() == cat2.string_value()
	assert cat1.string_value() == '0x' + raw.hex() + raw.hex()
	eq := bytes_stdlib_builtin('bytes-equals', [held, img]) or { panic('no equals') }
	assert eq.bool_value()
	assert arg_bytes(held) or { []u8{} } == raw
	assert scalar_text(held, held.scalar_value()) == raw.bytestr()
	// written back, the octets are the file's
	out := bor_path('out.bin', []u8{})
	w := bor_open(out, 'w')
	io_stdlib_builtin('io-write-bytes', [w, held]) or { panic('no write') }
	io_stdlib_builtin('io-close', [w]) or { panic('no close') }
	assert (os.read_bytes(out) or { panic(err) }) == raw
}

// a program sees one bytes value whichever way it is held
fn test_a_program_reads_the_same_value() {
	path := bor_path('acgt.txt', 'ACGT\nACGT\n'.bytes())
	assert bor_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [\$io:read-bytes \$h 4]]") == bor_eval("[\$bytes:from-hex '41434754']")
	assert bor_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [= [\$io:read-bytes \$h 4] [\$bytes:from-hex '41434754']]]") == 'true'
	assert bor_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [= \$b [\$io:read-bytes \$h 4]] [\$concat [\$bytes:to-string-utf8 \$b] [\$bytes:length \$b] [\$bytes:to-hex \$b]]]").contains('ACGT441434754')
	assert bor_eval("[?let [= \$h [\$io:open '${path}' \"r\"]] [= \$b [\$io:read-bytes \$h 4]] {k: \$b}]") == bor_eval("{k: [\$bytes:from-hex '41434754']}")
}
