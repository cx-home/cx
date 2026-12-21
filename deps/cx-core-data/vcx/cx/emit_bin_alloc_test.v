module cx

import crypto.sha256
import strings

// emit_bin_alloc_test.v — cx-core-data#97: emit_ast_bin allocated about nine times the image it
// returns. Every store write through the XSP client emits its document's image (cx-platform-store
// xcl_docs_put_verb), and the client's collections are write-1's p99 (cx-platform-store#59). What an
// emit allocates is pinned here, read as the bytes the emitting thread allocated
// (gc_thread_allocated: monotone, a collection never lowers it; 0 under a collector that does not
// count, and the bounds then hold trivially). The bytes emitted are pinned beside it: the cut
// changes what is allocated, never what is written.

// eba_order is cx-platform-store's store_xsp_docs_put_alloc_test.v document: one [order] of n
// [item sku= qty= note=] children
fn eba_order(n int) Document {
	mut t := strings.new_builder(64 * n + 16)
	t.write_string('[order id=1')
	for i in 0 .. n {
		t.write_string(' [item sku=s${i} qty=${i % 7} note="a line of text for item ${i}"]')
	}
	t.write_string(']')
	return parse(t.str()) or { panic(err) }
}

// the write-1 harness's document (cx-platform-reference store-compare/arm-cx.cx, one per write)
const eba_write_1 = "[doc id=w1-4711 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=w1-4711 p=cites o=d0000001]]"

// eba_bytes answers the bytes one call of `f` allocates on this thread, after one warm call
fn eba_bytes(f fn ()) u64 {
	f()
	b0 := gc_thread_allocated()
	f()
	return gc_thread_allocated() - b0
}

fn test_the_images_are_the_bytes_they_were() {
	// data main 96b3cb2's emit_ast_bin, before the cut
	big := emit_ast_bin(eba_order(4000))
	assert big.len == 473828
	assert sha256.sum(big).hex() == 'de02f1d5a9245e84c8191115074b6eca91e2a74aae69ae7a41348cfdba366134'
	w1 := emit_ast_bin(parse(eba_write_1) or { panic(err) })
	assert w1.len == 368
	assert sha256.sum(w1).hex() == 'efe716203a2c903c4f4e6e7d707d3ee45de5fb7ff63015670b56f785c1b92ea2'
	// and they still read back as the document they were emitted from
	d := bin_to_doc(w1) or { panic(err) }
	assert emit_ast_bin(d) == w1
}

// 4,283,796 bytes for a 473,828-byte image on 96b3cb2 (9.0x): the buffer grown by doubling, then
// copied once more behind the size header; the four version scans; a string for every integer
// attribute; and the encoder's per-element costs.
fn test_emitting_a_4000_item_document_allocates_at_most_twice_its_image() {
	doc := eba_order(4000)
	img := emit_ast_bin(doc)
	spent := eba_bytes(fn [doc] () {
		_ := emit_ast_bin(doc)
	})
	assert spent <= 2 * u64(img.len), 'emitting a ${img.len}-byte image allocated ${spent} bytes (${f64(spent) / f64(img.len):.2f}x)'
}

// The write-1 document: 5,383 bytes for a 368-byte image on 96b3cb2 (14.6x).
fn test_emitting_the_write_1_document_allocates_at_most_twice_its_image() {
	doc := parse(eba_write_1) or { panic(err) }
	img := emit_ast_bin(doc)
	spent := eba_bytes(fn [doc] () {
		_ := emit_ast_bin(doc)
	})
	assert spent <= 2 * u64(img.len), 'emitting a ${img.len}-byte image allocated ${spent} bytes (${f64(spent) / f64(img.len):.2f}x)'
}

// emit_node_bin (the store's content-addressed objects) frames one node the same way
fn test_emitting_one_node_allocates_at_most_twice_its_image() {
	n := eba_order(4000).elements[0]
	img := emit_node_bin(n)
	spent := eba_bytes(fn [n] () {
		_ := emit_node_bin(n)
	})
	assert spent <= 2 * u64(img.len), 'emitting a ${img.len}-byte node image allocated ${spent} bytes (${f64(spent) / f64(img.len):.2f}x)'
}

// The image is measured, then written at its size: across the kinds the encoder writes (metadata,
// a table, a map with integer and negative keys, sequences, arrays, scalars, a typed attribute),
// the measure is the bytes written, so the buffer never grows, and the image reads back.
fn test_the_measure_is_the_image() {
	for src in [
		'[a &x :int 5]',
		'[a #id1 [b @x]]',
		'[t [table [cols a::int b] [row 1 x] [row -2 y]]]',
		'[m {1: one, -9223372036854775808: low, k: [e at=2026-01-01T10:00:00+02:00]}]',
		'[s (1, 2.5, true, null, "x") [1, [2, 3]]]',
		'[doc [base #other] [e n::u16=7 f=1.000 r=@other]]',
		eba_write_1,
	] {
		doc := parse(src) or { panic('${src}: ${err}') }
		img := emit_ast_bin(doc)
		assert img.cap == img.len, '${src}: the buffer grew (cap ${img.cap}, len ${img.len})'
		back := bin_to_doc(img) or { panic('${src}: ${err}') }
		assert emit_ast_bin(back) == img, src
		for n in doc.elements {
			ni := emit_node_bin(n)
			assert ni.cap == ni.len, '${src}: the node buffer grew'
		}
	}
}
