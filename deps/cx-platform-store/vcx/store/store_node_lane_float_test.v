// store_node_lane_float_test.v — cx-platform-store#59, #60: a document with a float attribute takes the node
// lane. reference#22's write document carries lat=1.000 lon=1.000; store_render_exact refused every float, so
// each write rendered its document (render_canonical) and hashed the text through the text lane (parse,
// canonicalize, emit: ~11 % of the daemon's request thread for one write, box-p-wp1). cx-core-data's node lane
// (cx_node_hash_doc) writes a finite float typed inline as the reader types it with no pass; the store now
// admits such an attribute. Wherever the lane answers, the address is the text lane's and the object graph's
// root is the rendering's parse's (snf_check) — for the node as parsed and as the daemon receives it (ast_bin).
module store

import code { render_canonical }
import cx
import cxstore

fn snf_root(doc cx.Document) []u8 {
	mut sink := cxstore.ObjectSink{}
	return cxstore.store_document(mut sink, doc, cxstore.default_fanout)
}

// snf_check — store_node_lane_test.v's identity for one node (a V test file
// stands alone): wherever the node lane answers, its address is the text
// lane's and the object graph's root is the rendering's parse's; whether the
// lane answered
fn snf_check(n cx.Node) bool {
	before := render_canonical(n)
	h := store_node_hash(n) or { return false }
	assert render_canonical(n) == before, 'the node lane changed its node: ${before}'
	want := cx.cx_text_hash(before) or {
		assert false, 'the node lane answered where the text lane refuses: ${before}'
		return true
	}
	assert h == want, 'address differs for ${before}: ${h} vs ${want}'
	parsed := cx.parse(before) or { panic('${before}: ${err}') }
	assert snf_root(cx.Document{ elements: [n] }) == snf_root(parsed), 'graph root differs for ${before}'
	return true
}

fn snf_wire(n cx.Node) cx.Node {
	b := cx.emit_ast_bin(cx.Document{
		elements: [n]
	})
	d := cx.bin_to_doc(b) or { panic('ast_bin: ${err}') }
	return d.elements[0]
}

fn test_the_reference_write_document_takes_the_node_lane() {
	src := "[doc id=w1-17 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=w1-17 p=cites o=d0000001]]"
	d := cx.parse(src) or { panic(err) }
	n := d.elements[0]
	assert snf_check(n), 'the reference write document took the text lane (store_render_exact refused it)'
	assert snf_check(snf_wire(n)), 'the reference write document as the daemon receives it (ast_bin) took the text lane'
}

fn test_a_float_attribute_in_the_node_lane_hashes_as_the_text_lane() {
	for v in ['1.000', '0.5', '-0.25', '12345678.9', '3.0', '0.000001', '1e-7', '2.5e10', '-0.0',
		'100'] {
		src := '[p x=${v} y=1.25 [k v]]'
		d := cx.parse(src) or { continue }
		n := d.elements[0]
		// snf_check asserts the identity wherever the lane answers; a form it refuses is the text lane's
		_ = snf_check(n)
		_ = snf_check(snf_wire(n))
	}
}
