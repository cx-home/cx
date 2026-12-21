module cx

import crypto.sha256

// https://github.com/cx-home/cx-platform-store/issues/219: the hash of a node or a document took a
// 68 KB buffer however small the document was, so a get-doc of a 70-byte document allocated 71.5 KB.
//   (1) a small document's node hash allocates at most 8 KB, as its document's text hash does;
//   (2) the address is unmoved: the node's equals SHA-256 over its whole canonical text at sizes on both sides of the buffer's
//       flush, with runs of closing lines across it and with one item larger than the buffer.

fn h219_doc(rows int, pad int) string {
	mut s := '[order id=o-1\n'
	for i in 0 .. rows {
		s += '  [line sku=p${i} qty=${i % 7}\n    [note ${'x'.repeat(1 + (i * 13 + pad) % 90)}]\n  ]\n'
	}
	return s + ']\n'
}

// h219_whole — the address the slow way: the canonical text whole, then SHA-256 over it
fn h219_whole(text string) string {
	c := cx_canonical_doc_text(parse(text) or { panic(err) }) or { panic(err) }
	return cx_tag_address(cx_default_hash_algo, sha256.sum256((c + '\n').bytes()).hex())
}

fn h219_node(text string) Node {
	return (parse(text) or { panic(err) }).elements[0]
}

fn test_a_small_node_hash_takes_a_small_buffer_219() {
	n := h219_node(h219_doc(1, 0))
	cx_node_hash(n) or { panic(err) } // what the first call alone sets up
	a0 := gc_thread_allocated()
	for _ in 0 .. 100 {
		cx_node_hash(n) or { panic(err) }
	}
	b := (gc_thread_allocated() - a0) / 100
	println('NODE-HASH-BUFFER-219 ${b} B a hash of a small node')
	assert b <= 8192, 'a small node hash allocates ${b} B'
}

fn test_the_address_is_unmoved_219() {
	for rows in [1, 2, 40, 55, 60, 64, 70, 130, 900, 3000] {
		for pad in 0 .. 12 {
			t := h219_doc(rows, pad)
			n := h219_node(t)
			want := h219_whole(t)
			got := cx_node_hash(n) or { panic(err) }
			assert got == want, '${rows} rows, pad ${pad}'
		}
	}
	big := '[a [b ${'y'.repeat(20000)}] [c 1]]'
	got := cx_node_hash(h219_node(big)) or { panic(err) }
	assert got == h219_whole(big)
}
