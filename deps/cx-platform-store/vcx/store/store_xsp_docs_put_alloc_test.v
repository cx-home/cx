module store

import cx

// cx-platform-store#59 (store-seat's wp-sym client sample, 11-13): docs_put_verb is ~16 % of the
// client's allocations on write-1 — each document's ast_bin was imaged once more as a hex
// string before the builder copied it, the builder grew by doubling from 64 + 512 bytes a
// document, and the frame copied the request text's bytes (.bytes()) before copying them again
// into the frame. A docs-put request and its frame allocate the request about three times
// (the builder sized once, its string, the frame), not six.
fn dpa_doc(n int) cx.Node {
	mut t := '[order id=1'
	for i in 0 .. n {
		t += ' [item sku=s${i} qty=${i % 7} note="a line of text for item ${i}"]'
	}
	t += ']'
	return (cx.parse(t) or { panic('p') }).elements[0]
}

fn test_a_docs_put_request_and_its_frame_allocate_the_request_about_three_times() {
	doc := dpa_doc(4000)
	bin := cx.emit_ast_bin(cx.Document{
		elements: [doc]
	})
	// warm: the first call's one-time tables are not the request's
	w := xcl_docs_put_verb([doc], ['o-1'], 'background', '')
	_ := sx_frame_text('request', 1, w, false) or { panic('frame') }
	a0 := gc_total_allocated()
	verb := xcl_docs_put_verb([doc], ['o-1'], 'background', '')
	fr := sx_frame_text('request', 2, verb, false) or { panic('frame') }
	a1 := gc_total_allocated()
	// the ast_bin itself (emitted inside docs_put_verb) is not the lever: subtract one image of it
	e0 := gc_total_allocated()
	_ := cx.emit_ast_bin(cx.Document{
		elements: [doc]
	})
	e1 := gc_total_allocated()
	req := u64(verb.len)
	spent := (a1 - a0) - (e1 - e0)
	assert fr.len > verb.len && req > u64(2 * bin.len)
	assert spent <= 4 * req, 'a docs-put request of ${req} bytes and its frame allocated ${spent} bytes (${f64(spent) / f64(req):.2f}x the request; the ast_bin image of ${e1 - e0} bytes not counted)'
}
