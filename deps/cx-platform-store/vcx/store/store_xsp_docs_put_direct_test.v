module store

import cx

// cx-platform-store#59 / #60 (probe store-seat-137, 11-12): one put-docs with its alias is
// ONE docs-put request on the store wire (2,416 writes/s, p50 0.3 ms on one writer), and the
// client still writes that request twice: RemoteObjectBackend.docs_put renders each document
// as ast_bin in hex inside a request text, and the XSP transport parses that text back —
// the documents' hex and all — and writes the wire request again; the reply is rendered to
// text and parsed once more by put-docs. A docs-put on the XSP wire is written once, from
// the documents, and its reply is read as the node it arrived as.
fn test_a_docs_put_on_the_xsp_wire_is_written_once_not_parsed_back() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	rb, _, _ := store_remote_parse('cx-store+xsp://127.0.0.1:1/dp59/')
	ob := new_xsp_remote_object_backend(rb)
	doc := (cx.parse('[order id=1 [item sku=a qty=2] [item sku=b qty=5]]') or { panic('p') }).elements[0]
	p0 := xsp_ow_body_parses
	_, _, _ := ob.docs_put([doc], ['o-1'], 'background', '')
	assert xsp_ow_body_parses - p0 == 0, 'the docs-put request text is not parsed back by the transport (parsed ${xsp_ow_body_parses - p0})'
}

// the request the direct path writes is the request the text path wrote
fn test_the_direct_docs_put_request_is_the_text_paths_request() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	d1 := (cx.parse('[order id=1 [item sku=a qty=2]]') or { panic('p') }).elements[0]
	d2 := (cx.parse('[note "a \\"quoted\\" text"]') or { panic('p') }).elements[0]
	for dur in ['', 'background'] {
		for errs in ['', ':permit'] {
			direct := xcl_docs_put_verb([d1, d2], ['o-1', ''], dur, errs)
			assert direct == xcl_docs_put_verb_by_text([d1, d2], ['o-1', ''], dur, errs), 'durability=${dur} errs=${errs}'
		}
	}
}

// xcl_docs_put_verb_by_text is the request as the text path wrote it: docs_put's request
// text (each document's ast_bin hex as a body= attr), parsed back and written as the wire
// verb the way XspObjWireTransport.send's docs-put arm did
fn xcl_docs_put_verb_by_text(docs []cx.Node, names []string, durability string, errs string) string {
	mut tb := '[docs-put'
	if durability != '' {
		tb += ' durability="${sw_msg_esc(durability)}"'
	}
	if errs != '' {
		tb += ' errs="${sw_msg_esc(errs)}"'
	}
	for i, d in docs {
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		tb += if names[i] != '' {
			' [d alias="${sw_msg_esc(names[i])}" body="${bin.hex()}"]'
		} else {
			' [d body="${bin.hex()}"]'
		}
	}
	tb += ']'
	top := (cx.parse(tb) or { panic('text path parse') }).elements[0].element()
	mut sb := '[docs-put'
	for an in ['durability', 'errs'] {
		if sw_has_attr(top, an) {
			sb += ' ${an}="${sw_msg_esc(sw_attr(top, an))}"'
		}
	}
	for it in top.items {
		if it.is_element() && it.element().name == 'd' {
			d := it.element()
			sb += if sw_has_attr(d, 'alias') {
				' [d alias="${sw_msg_esc(sw_attr(d, 'alias'))}" [body::bytes 0x${sw_attr(d, 'body')}]]'
			} else {
				' [d [body::bytes 0x${sw_attr(d, 'body')}]]'
			}
		}
	}
	return sb + ']'
}
