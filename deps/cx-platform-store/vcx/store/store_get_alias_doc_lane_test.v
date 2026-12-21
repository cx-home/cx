module store

import code { is_err_value, render_canonical }
import cx

// cx-platform-store#61 (cell store-seat-134: the read row's p99 is the client's collections,
// ~118 KB allocated a read for a reply of a few hundred bytes): a wire get-alias-doc decoded the
// reply's ast_bin body into the document's tree, rendered that tree to text (render_canonical),
// then parsed the text again, canonicalized it and emitted it once more to check its address
// (cx_text_hash_doc) — three passes over a tree the client already held. A document in the node
// lane's class (store_render_exact) is checked against its address from the decoded tree itself
// (store_node_hash: the text lane's address, byte for byte) and answered as that tree: no render,
// no parse. Any other reply takes the text path as before, with the same answers.

fn gl_reply(text string) (string, cx.Node) {
	hash := cx.cx_text_hash(text) or { panic('hash: ${err}') }
	doc := cx.parse(text) or { panic('parse: ${err}') }
	bin := cx.emit_ast_bin(doc)
	// the reply exactly as the daemon writes it (store_xsp_serve.v, the `get` arm)
	reply := '[doc hash="${hash}" present=true [body::bytes 0x${bin.hex()}]]'
	return hash, (cx.parse(reply) or { panic('reply: ${err}') }).elements[0]
}

fn gl_bin(n cx.Node) []u8 {
	return cx.emit_ast_bin(cx.Document{
		elements: [n]
	})
}

// documents in the node lane's class: the reference read's attribute and field shapes
const gl_lane_docs = ['[doc id=d2 [status held] [n two]]', '[row id=o-1 [customer c-1] [total \'0.01\'] [status paid]]',
	'[doc id=w1-17 seq=4 [status open] [title \'amber basin cedar delta\'] [t s=w1-17 p=cites o=d0000001]]']

// documents outside it (a scalar item, a float on a store without the float lane, a datetime, a
// namespace, …): the text path answers them
const gl_text_docs = ['[doc id=d2 [status held] [n 2]]', '[doc id=d9 lat=1.000 lon=-2.5 [status open]]', '[doc at=2026-01-02T03:04:05Z [n 1]]',
	'[doc [?x 1] [n 1.5e3]]', '[a:doc xmlns:a="urn:x" [n 1]]', '[doc id=d7 [note "two\nlines"]]']

fn test_a_wire_read_in_the_node_lane_renders_and_parses_nothing() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	for text in gl_lane_docs {
		hash, r := gl_reply(text)
		p0 := gad_text_parses
		l0 := gad_lane_answers
		got := gad_wire_reply(r, hash)
		assert !is_err_value(got), '${text}: ${render_canonical(got)}'
		assert gad_text_parses - p0 == 0, '${text}: the read rendered and parsed its document'
		assert gad_lane_answers - l0 == 1, '${text}: the node lane did not answer'
		want := gad_wire_doc(hash, text)
		assert render_canonical(got) == render_canonical(want), '${text}: ${render_canonical(got)}'
		assert gl_bin(got) == gl_bin(want), '${text}: the lane answer is not the text path tree'
	}
}

// every other reply answers what the text path answers
fn test_a_wire_read_outside_the_lane_answers_as_before() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	for text in gl_text_docs {
		hash, r := gl_reply(text)
		got := gad_wire_reply(r, hash)
		txt, _, ok := xsp_client_get_reply(r, hash)
		assert ok, text
		want := gad_wire_doc(hash, txt)
		assert render_canonical(got) == render_canonical(want), '${text}: ${render_canonical(got)} vs ${render_canonical(want)}'
		assert gl_bin(got) == gl_bin(want), '${text}: the answer is not the text path tree'
	}
}

// the address is still checked on both paths, and the tombstone rides verbatim
fn test_a_wire_read_still_checks_the_address_in_the_lane() {
	for text in [gl_lane_docs[0], gl_text_docs[0]] {
		_, r := gl_reply(text)
		other := cx.cx_text_hash('[doc id=d3 [n 3]]') or { panic('hash') }
		bad := gad_wire_reply(r, other)
		assert is_err_value(bad) && render_canonical(bad).contains('CXER1120'), '${text}: ${render_canonical(bad)}'
	}
	other := cx.cx_text_hash('[doc id=d3 [n 3]]') or { panic('hash') }
	tomb := (cx.parse('[erased hash="${other}"]') or { panic('tomb') }).elements[0]
	t := gad_wire_reply(tomb, other)
	assert !is_err_value(t) && t.is_element() && t.element().name == 'erased', render_canonical(t)
	absent := (cx.parse('[doc hash="${other}" present=false]') or { panic('absent') }).elements[0]
	a := gad_wire_reply(absent, other)
	assert is_err_value(a) && render_canonical(a).contains('CXER1121'), render_canonical(a)
}
