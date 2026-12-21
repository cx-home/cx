module cxstore

import cx

// cx-platform-store#60 (store-put9, 11-25): write-4's whole-server stalls are
// the server's GC cycles (14-17 in 10,000 writes), and a single-document put
// allocated 36.3 KB for a 185-byte document; store_document was 9.9 KB of it.
// A write's document shares most of its subtrees with the documents before it,
// and the sink answered each shared subtree by hexing its key again, copying
// its payload and storing the same bytes over themselves. A present payload now
// costs its name and nothing else, and an element's payload is built in one
// buffer (no child-list body copied after).

fn sda_doc(id string) cx.Document {
	t := "[doc id=${id} lat=1.000 lon=1.000 [status open] [title 'amber basin cedar delta'] [body 'ember fjord grove heath inlet jetty knoll ledge marsh nook'] [t s=${id} p=cites o=d0000001]]"
	return cx.parse(t) or { panic('parse ${t}') }
}

fn test_a_payload_already_in_the_sink_costs_its_name_and_nothing_more() {
	mut sink := ObjectSink{}
	pl := []u8{len: 120, init: u8(7)}
	h := sink.put(pl)
	k := 2000
	n0 := gc_total_allocated()
	for _ in 0 .. k {
		_ := object_name(pl)
	}
	n1 := gc_total_allocated()
	p0 := gc_total_allocated()
	for _ in 0 .. k {
		assert sink.put(pl) == h
	}
	p1 := gc_total_allocated()
	name := (n1 - n0) / u64(k)
	put := (p1 - p0) / u64(k)
	assert sink.len() == 1 && sink.len() == 1
	assert put <= name + 16, 'a put of a payload already in the sink allocated ${put} B; naming it alone allocates ${name} B'
}

fn test_a_writes_document_over_its_shared_subtrees_allocates_under_a_bound() {
	mut sink := ObjectSink{}
	_ := store_document(mut sink, sda_doc('warm'), default_fanout)
	warm := sink.len()
	k := 2000
	mut docs := []cx.Document{cap: k}
	for j in 0 .. k {
		docs << sda_doc('w1-${j}')
	}
	a0 := gc_total_allocated()
	for j in 0 .. k {
		_ := store_document(mut sink, docs[j], default_fanout)
	}
	a1 := gc_total_allocated()
	per := (a1 - a0) / u64(k)
	// 7,741 B a document before (x86, V f8e3871), 6,279 after: the bound sits
	// between, above the after's noise
	assert per <= 6800, 'store_document of a write document allocated ${per} B (bound 6,800)'
	// the graph is the same graph: two new objects a document (its root and
	// the [t] that names it); the shared children stay one object each
	assert sink.len() == warm + 2 * k && sink.len() == sink.len()
}
