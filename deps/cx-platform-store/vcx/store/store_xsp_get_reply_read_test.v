module store

import cx
import code

// cx-platform-store#61 (cell store-seat-134: the read row's p99 is the client's collections, ~118 KB
// allocated a read): every wire read's one-line reply `[doc hash="H" present=true [body::bytes 0x…]]`
// was read through the full text parser — a parser, its tables, the id and namespace passes, and a
// token the length of the document's ast_bin in hex (the docs-put reply's twin, cx-platform-store#59
// 5fd9fbc). A get reply in the shape the daemon writes (store_xsp_serve.v, the `get` arm) is read
// with no text parse, into the node the parse made; any other reply text still goes through the parser.

fn gr_payload(reply string) cx.Node {
	b := sx_frame_text('reply', 7, reply, false) or { panic('frame') }
	fe := code.xsp_decode_at(b, 0).element()
	return xcl_frame_payload_node(fe) or { panic('payload') }
}

fn gr_parsed(reply string) cx.Node {
	return (cx.parse(reply) or { panic('parse') }).elements[0]
}

fn gr_reply(hash string, text string) string {
	doc := cx.parse(text) or { panic('doc: ${err}') }
	return '[doc hash="${hash}" present=true [body::bytes 0x${cx.emit_ast_bin(doc).hex()}]]'
}

const gr_docs = ['[doc id=d2 [status held] [n 2]]', "[doc id=w1-17 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=w1-17 p=cites o=d0000001]]",
	'[a]']

fn test_a_get_reply_is_read_without_the_text_parser() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	for text in gr_docs {
		hash := cx.cx_text_hash(text) or { panic('hash') }
		reply := gr_reply(hash, text)
		p0 := xcl_reply_text_parses
		got := gr_payload(reply)
		assert xcl_reply_text_parses - p0 == 0, '${text}: the get reply went through the text parser'
		want := gr_parsed(reply)
		assert code.render_canonical(got) == code.render_canonical(want), '${text}: ${code.render_canonical(got)}'
		assert cx.emit_ast_bin(cx.Document{ elements: [got] }) == cx.emit_ast_bin(cx.Document{
			elements: [want]
		}), '${text}: the node is not the parse'
		e := got.element()
		assert sw_attr(e, 'hash') == hash
		assert sw_attr(e, 'present') == 'true'
		gb := sx_bytes_child(e, 'body') or { panic('no body') }
		wb := sx_bytes_child(want.element(), 'body') or { panic('no body') }
		assert gb == wb
		// the reader answers the document as the parsed reply does
		gt, _, gok := xsp_client_get_reply(got, hash)
		wt, _, wok := xsp_client_get_reply(want, hash)
		assert gok && wok && gt == wt, '${gt} vs ${wt}'
	}
}

// any other reply text is read by the parser, as before
fn test_other_get_replies_still_go_through_the_parser() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	h := 'sha2-256:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08'
	for reply in ['[doc hash="${h}" present=false]', '[doc alias="d1" present=false]',
		'[doc hash="${h}" present=true [body::bytes 0x0A0B]]',
		 '[doc hash="${h}" present=true [body::bytes 0x0a0b] ]',
		'[doc hash="${h}" present=true [body::bytes 0x0a0b] [x 1]]', '[doc hash="${h}" present=true x=1 [body::bytes 0x0a0b]]',
		'[doc hash="a\\"b" present=true [body::bytes 0x0a0b]]', '[doc hash="" present=true [body::bytes 0x0a0b]]',
		'[doc hash="${h}" present=true [body 0x0a0b]]', '[erased hash="${h}"]'] {
		p0 := xcl_reply_text_parses
		got := gr_payload(reply)
		assert xcl_reply_text_parses - p0 == 1, '${reply} is read by the parser'
		assert code.render_canonical(got) == code.render_canonical(gr_parsed(reply)), reply
	}
}
