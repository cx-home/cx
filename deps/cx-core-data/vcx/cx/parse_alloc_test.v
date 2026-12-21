module cx

// parse_alloc_test.v — cx-home/cx-platform-store#59 (write-1 p99): the store client's collections are
// its p99, and the harness's `[$cx:parse …]` of each document it writes was ~47 % of the client's
// allocation samples (box-2's profile, store#59 issuecomment-6864724377). A parse allocates the tree
// it answers; what it allocates beside the tree is pinned here, read as the bytes the parsing thread
// allocated (gc_thread_allocated: monotone, a collection never lowers it).

// parse_alloc_doc is the write-1 harness's document (cx-platform-reference store-compare/arm-cx.cx,
// one per write)
const parse_alloc_doc = "[doc id=w1-4711 lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=w1-4711 p=cites o=d0000001]]"

// parse_alloc_bytes answers the bytes one call of `f` allocates on this thread, the mean over `n`
// calls after one warm call; 0 under a collector that does not count (the bounds then hold trivially).
fn parse_alloc_bytes(n int, f fn ()) f64 {
	f()
	b0 := gc_thread_allocated()
	for _ in 0 .. n {
		f()
	}
	return f64(gc_thread_allocated() - b0) / f64(n)
}

// An element with no metadata (no anchor, merge, id, type, ref or position) builds no ElementMeta:
// each one built held eleven option fields, 568 bytes, and the parser built two for every element
// (its own, and new_element's copy of it) — 1,136 bytes an element, for nothing.
fn test_an_element_without_metadata_builds_no_meta() {
	mut p := new_parser('[a open]')
	p.advance()
	_ := p.parse_element() or { panic(err) }
	n := 2000
	b0 := gc_thread_allocated()
	for _ in 0 .. n {
		p.pos = 1
		p.col = 2
		p.depth = 0
		_ := p.parse_element() or { panic(err) }
	}
	per := f64(gc_thread_allocated() - b0) / f64(n)
	// the element (114), its attribute array (232) and its body (190): 536 on f242fe1's parser
	// beside 1,136 of metadata it did not hold (1,677 in all)
	assert per <= 640.0, 'parsing `[a open]` allocated ${per} bytes'
	// an element that does carry metadata still holds it
	mut q := new_parser('[a &x open]')
	q.advance()
	e := q.parse_element() or { panic(err) }
	assert e.is_element() && (e.element().anchor() or { '' }) == 'x'
}

// The write-1 document: 15,308 bytes a parse on f242fe1 — new_parser's maps and pools 1,362, five
// elements' metadata 5,680, two duplicate-attribute maps, the ID and namespace passes 2,264 on a
// document with neither; 6,787 once those are not built.
fn test_the_write_1_document_parse_allocates_at_most_7_kib() {
	per := parse_alloc_bytes(2000, fn () {
		_ := codec_parse_node('cx', parse_alloc_doc) or { panic(err) }
	})
	assert per <= 7168.0, 'one parse of the write-1 document allocated ${per} bytes'
	// and it still answers the same tree
	n := codec_parse_node('cx', parse_alloc_doc) or { panic(err) }
	assert n.is_element() && n.element().name == 'doc'
	assert n.element().attrs.len == 3 && n.element().items.len == 4
}

// A duplicate attribute is still refused (cx-err:E214) without the per-element name map.
fn test_a_duplicate_attribute_is_still_refused() {
	for src in ['[a x=1 x=2]', '[a x=1 y=2 z=3 w=4 v=5 u=6 t=7 s=8 x=9]'] {
		if _ := codec_parse_node('cx', src) {
			assert false, '${src} parsed'
		} else {
			assert err.msg().contains('E214'), '${src}: ${err.msg()}'
		}
	}
	n := codec_parse_node('cx', '[a x=1 y=2 z=3 w=4 v=5 u=6 t=7 s=8 r=9]') or { panic(err) }
	assert n.element().attrs.len == 9
}
