module code

import cx
import os

// bytes_parts_unit_test.v — https://github.com/cx-home/cx-private/issues/2119 M1 'no second
// image' (design-private2119f RULED 06:21 ET 12-05: a part-list bytes kind). A bytes-concat at
// or above CX_BYTES_PARTS_MIN answers its parts, not their copy; a write takes them where they
// lie and a concat written and dropped is never joined; every other reader of the value reads
// what it reads on the same octets held whole (joined once, on its first ask);
// CX_BYTES_PARTS=0 is the arm before. The bound is lowered to 8 octets here (the globals the
// env sets).

fn testsuite_begin() {
	caps_set_all()
}

fn bpu_seq(items []cx.Node) cx.Node {
	return cx.mk_sequence_node(cx.SequenceNode{ items: items })
}

fn bpu_call(verb string, args []cx.Node) cx.Node {
	return bytes_stdlib_builtin(verb, args) or { panic('${verb}: no answer') }
}

// bpu_str: a node as the text emit_cx writes for it (a scalar, a list, a value of any kind)
fn bpu_str(n cx.Node) string {
	return cx.emit_cx(cx.Document{ elements: [cx.mk_element(cx.Element{ name: 'x', items: [n] })] })
}

fn bpu_octets(s string) cx.Node {
	return bytes_node_of_octets(s.clone())
}

fn bpu_parts_on(min i64) {
	g_bytes_parts_mode = 1
	g_bytes_parts_min = min
}

fn bpu_parts_reset() {
	g_bytes_parts_mode = -1
	g_bytes_parts_min = 1048576
}

const bpu_a = 'P4\n3 3\n'
const bpu_b = '\x00\xff\x10Arow-two'

fn test_a_concat_written_and_dropped_is_never_joined() {
	bpu_parts_on(8)
	defer {
		bpu_parts_reset()
	}
	a := bpu_octets(bpu_a)
	b := bpu_octets(bpu_b)
	before := g_bytes_concat_parts
	cat := bpu_call('bytes-concat', [bpu_seq([a, b, a])])
	assert g_bytes_concat_parts == before + 1, 'the concat did not answer a part list'
	p := cat.bytes_parts() or { panic('the concat holds no parts') }
	assert p.parts.len == 3 && p.total == 2 * bpu_a.len + bpu_b.len
	want := bpu_a + bpu_b + bpu_a
	path := os.join_path(os.temp_dir(), 'cx-bpu-${os.getpid()}.bin')
	defer {
		os.rm(path) or {}
	}
	w0 := g_bytes_parts_writes
	io_stdlib_builtin('io-write-file-bytes', [cx.mk_string(path), cat]) or { panic('no write') }
	assert g_bytes_parts_writes == w0 + 1, 'write-file-bytes did not write the parts'
	io_stdlib_builtin('io-append-file-bytes', [cx.mk_string(path), cat]) or { panic('no append') }
	assert g_bytes_parts_writes == w0 + 2, 'append-file-bytes did not write the parts'
	h := io_stdlib_builtin('io-open', [cx.mk_string(path), cx.mk_string('a')]) or { panic('no open') }
	io_stdlib_builtin('io-write-bytes', [h, cat]) or { panic('no write-bytes') }
	assert g_bytes_parts_writes == w0 + 3, 'write-bytes did not write the parts'
	io_stdlib_builtin('io-close', [h]) or { panic('no close') }
	assert !p.joined(), 'a part list written three times was joined'
	got := os.read_file(path) or { panic(err) }
	assert got == want + want + want
	// a concat of a part list is a longer part list, still not joined
	cat2 := bpu_call('bytes-concat', [bpu_seq([b, cat])])
	q := cat2.bytes_parts() or { panic('the outer concat holds no parts') }
	assert q.parts.len == 4 && q.total == bpu_b.len + want.len
	assert !p.joined() && !q.joined()
	// a reader that wants the octets joins them once
	o := cat2.bytes_octets() or { panic('no octets') }
	assert o == bpu_b + want
	assert q.joined()
}

// The parts ARE the items' octets — the same blocks, not copies of them: V's `arr << s` clones
// a string, and a part list built so held every row twice (mandelbrot 16,000: the rows 32 MB
// and their clones 32 MB, the concat's heap 35 -> 64 MB, box-1 box-1-p5c3 09:58 ET 12-05). A
// concat of a part list takes that list's parts as they are, too.
fn test_a_part_list_holds_the_items_own_blocks_not_copies() {
	bpu_parts_on(8)
	defer {
		bpu_parts_reset()
	}
	a := bpu_octets(bpu_a)
	b := bpu_octets(bpu_b)
	ao := a.bytes_octets() or { panic('no octets') }
	bo := b.bytes_octets() or { panic('no octets') }
	cat := bpu_call('bytes-concat', [bpu_seq([a, b, a])])
	p := cat.bytes_parts() or { panic('the concat holds no parts') }
	assert p.parts.len == 3
	assert voidptr(p.parts[0].str) == voidptr(ao.str), 'part 0 is a copy of its item, not its block'
	assert voidptr(p.parts[1].str) == voidptr(bo.str), 'part 1 is a copy of its item, not its block'
	assert voidptr(p.parts[2].str) == voidptr(ao.str), 'part 2 is a copy of its item, not its block'
	cat2 := bpu_call('bytes-concat', [bpu_seq([b, cat])])
	q := cat2.bytes_parts() or { panic('the outer concat holds no parts') }
	assert q.parts.len == 4
	assert voidptr(q.parts[0].str) == voidptr(bo.str), 'the outer concat copied its item'
	for i in 0 .. 3 {
		assert voidptr(q.parts[i + 1].str) == voidptr(p.parts[i].str), 'the outer concat copied part ${i} of the inner list'
	}
	assert !p.joined() && !q.joined()
}

fn test_a_write_of_more_parts_than_one_writev_takes() {
	bpu_parts_on(8)
	defer {
		bpu_parts_reset()
	}
	mut items := []cx.Node{}
	mut want := []string{}
	for i in 0 .. 3000 {
		s := '${i};'
		items << bpu_octets(s)
		want << s
	}
	cat := bpu_call('bytes-concat', [bpu_seq(items)])
	p := cat.bytes_parts() or { panic('no parts') }
	assert p.parts.len == 3000
	path := os.join_path(os.temp_dir(), 'cx-bpu2-${os.getpid()}.bin')
	defer {
		os.rm(path) or {}
	}
	io_stdlib_builtin('io-write-file-bytes', [cx.mk_string(path), cat]) or { panic('no write') }
	assert os.read_file(path) or { '' } == want.join('')
	assert !p.joined()
}

fn test_every_bytes_verb_reads_a_part_list_as_the_octets_held_whole() {
	bpu_parts_on(8)
	defer {
		bpu_parts_reset()
	}
	whole_s := bpu_a + bpu_b + bpu_a
	cat := bpu_call('bytes-concat', [bpu_seq([bpu_octets(bpu_a), bpu_octets(bpu_b), bpu_octets(bpu_a)])])
	assert cat.bytes_parts() != none
	whole := bpu_octets(whole_s)
	assert whole.bytes_parts() == none
	assert cat.string_value() == whole.string_value()
	needle := bpu_octets('row')
	for verb in ['bytes-length', 'bytes-is-empty', 'bytes-to-hex', 'bytes-to-hex-upper',
		'bytes-to-base64', 'bytes-to-base64-url', 'bytes-to-base32', 'bytes-to-base58',
		'bytes-to-string-latin1', 'bytes-to-string-utf8-lossy', 'bytes-octets'] {
		x := bpu_call(verb, [cat])
		y := bpu_call(verb, [whole])
		assert bpu_str(x) == bpu_str(y), verb
	}
	for c in [
		['bytes-slice', '2', '9'],
		['bytes-head', '5'],
		['bytes-tail', '5'],
		['bytes-at', '8'],
		['bytes-repeat', '2'],
	] {
		mut args := [cat]
		mut args2 := [whole]
		for a in c[1..] {
			args << cx.mk_int(a.int())
			args2 << cx.mk_int(a.int())
		}
		x := bpu_call(c[0], args)
		y := bpu_call(c[0], args2)
		assert bpu_str(x) == bpu_str(y), c[0]
	}
	for verb in ['bytes-find', 'bytes-contains', 'bytes-starts-with', 'bytes-ends-with', 'bytes-split'] {
		x := bpu_call(verb, [cat, needle])
		y := bpu_call(verb, [whole, needle])
		assert bpu_str(x) == bpu_str(y), verb
	}
	for verb in ['bytes-equals', 'bytes-ct-equals'] {
		x := bpu_call(verb, [cat, whole])
		assert bpu_str(x) == bpu_str(cx.mk_bool(true)), verb
	}
	// the zstd / gzip round trip reads the octets
	z := bpu_call('bytes-gzip-compress', [cat])
	back := bpu_call('bytes-gzip-decompress', [z])
	assert back.string_value() == whole.string_value()
}

fn test_the_off_arm_and_a_small_concat_join_as_before() {
	bpu_parts_on(8)
	g_bytes_parts_mode = 0
	defer {
		bpu_parts_reset()
	}
	cat := bpu_call('bytes-concat', [bpu_seq([bpu_octets(bpu_a), bpu_octets(bpu_b)])])
	assert cat.bytes_parts() == none, 'CX_BYTES_PARTS=0 answered a part list'
	assert (cat.bytes_octets() or { '' }) == bpu_a + bpu_b
	bpu_parts_on(1048576)
	small := bpu_call('bytes-concat', [bpu_seq([bpu_octets(bpu_a), bpu_octets(bpu_b)])])
	assert small.bytes_parts() == none, 'a concat under the bound answered a part list'
}
