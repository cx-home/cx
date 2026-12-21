module store

import cx
import code

// cx-platform-store#59 (box-p-wp3 + the wp-sym client sample, 11-13): store#59's write-1 p99 is the
// client's collections — 457 in 10,000 single writes, one every ~22 writes, each a ~0.4 ms pause
// (no collector setting reaches 0.4 ms; the lever is fewer bytes allocated a write). In the client's
// allocation samples the largest store-side share (~23 %) was the docs-put reply: a reply of one
// `[docs-put-result [d hash="…"]]` line read through the full text parser (a parser, its tables,
// id and namespace passes) on every write. A docs-put-result reply in the shape the daemon writes
// (sx_docs_put_reply) is read with no text parse, into the node the parse made; any other reply
// text still goes through the parser.

fn rr_payload(reply string) cx.Node {
	b := sx_frame_text('reply', 7, reply, false) or { panic('frame') }
	fe := code.xsp_decode_at(b, 0).element()
	return xcl_frame_payload_node(fe) or { panic('payload') }
}

fn rr_parsed(reply string) cx.Node {
	return (cx.parse(reply) or { panic('parse') }).elements[0]
}

const rr_hashes = ['b3e0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
	'b3:9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08', '0', '1e5',
	'mh-12_ab.cd+ef/gh=']

fn test_a_docs_put_reply_is_read_without_the_text_parser() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	for n in [0, 1, 3, rr_hashes.len] {
		mut hs := []cx.Node{}
		for k in 0 .. n {
			hs << cx.mk_string(rr_hashes[k])
		}
		reply := sx_docs_put_reply(hs)
		p0 := xcl_reply_text_parses
		got := rr_payload(reply)
		assert xcl_reply_text_parses - p0 == 0, 'a ${n}-hash docs-put reply went through the text parser'
		want := rr_parsed(reply)
		assert code.render_canonical(got) == code.render_canonical(want), 'n=${n}: ${code.render_canonical(got)} vs ${code.render_canonical(want)}'
		e := got.element()
		assert e.name == 'docs-put-result'
		assert e.items.len == n
		for k in 0 .. n {
			d := e.items[k].element()
			assert d.name == 'd'
			assert sw_attr(d, 'hash') == rr_hashes[k]
			assert sw_attr(d, 'hash') == sw_attr(want.element().items[k].element(), 'hash')
		}
	}
}

// any other reply text is read by the parser, as before
fn test_other_replies_still_go_through_the_parser() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	for reply in ['[get-result [doc id=a]]', '[docs-put-result [d hash="a\\"b"]]',
		'[docs-put-result [d hash="ab" x=1]]', '[docs-put-result [d hash="ab"] ]',
		'[docs-put-result [e hash="ab"]]', '[docs-put-result [d hash=""]]'] {
		p0 := xcl_reply_text_parses
		got := rr_payload(reply)
		assert xcl_reply_text_parses - p0 == 1, '${reply} is read by the parser'
		assert code.render_canonical(got) == code.render_canonical(rr_parsed(reply)), reply
	}
}

fn test_the_store_reads_a_fast_read_reply_as_its_hashes() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	mut hs := []cx.Node{}
	for h in rr_hashes {
		hs << cx.mk_string(h)
	}
	top := rr_payload(sx_docs_put_reply(hs))
	mut got := []string{}
	for it in top.element().items {
		if it.is_element() && it.element().name == 'd' {
			got << code.arg_string(store_str(sw_attr(it.element(), 'hash'))) or { '' }
		}
	}
	assert got == rr_hashes
}
