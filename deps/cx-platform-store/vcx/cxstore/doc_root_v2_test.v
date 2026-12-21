module cxstore

import cx

// The v2 doc root (cx-private#784, write amplification; store.md §7): a
// document whose prolog and element sequence each hold at most `fanout` items
// stores its sequences inline in the root — no seq-tree spine object — and
// round-trips byte for byte; a larger one keeps the v1 root; a v1 root loads;
// GC and diff read both.

fn v2_doc(text string) cx.Document {
	return cx.parse(text) or { panic('parse ${text}') }
}

fn v2_canon(d cx.Document) []u8 {
	return cx.emit_ast_bin(d)
}

fn test_a_small_document_is_a_v2_root_and_round_trips() {
	mut sink := ObjectSink{}
	d := v2_doc('[entry [seq 1] [stream "s1"] [payload "sha2-256:${'a'.repeat(64)}"]]')
	root := store_document(mut sink, d, default_fanout)
	p := sink.get(root) or { panic('root') }
	// a one-element document's root is its element's node object
	assert p[0] == obj_node_inline
	back := load_document_from(sink, root) or { panic(err) }
	assert v2_canon(back) == v2_canon(d)
	// the same element nested in another document is the same object
	mut sink2 := ObjectSink{}
	outer := v2_doc('[log [entry [seq 1] [stream "s1"] [payload "sha2-256:${'a'.repeat(64)}"]]]')
	store_document(mut sink2, outer, default_fanout)
	assert sink2.has_hex(root.hex()), 'subtree dedup holds for a one-element document'
	// two top-level elements: a v2 root, its sequence inline
	d2 := v2_doc('[a [x 1]]\n[b [y 2]]')
	r2 := store_document(mut sink, d2, default_fanout)
	p2 := sink.get(r2) or { panic('root') }
	assert p2[0] == obj_doc && p2[1] == 2
	assert object_refs(p2).len == 2
	b2 := load_document_from(sink, r2) or { panic(err) }
	assert v2_canon(b2) == v2_canon(d2)
	// no seq-tree spine anywhere: the root and every element inline their children
	for o in sink.payloads() {
		assert o[0] != obj_seqnode
	}
}

fn test_a_document_past_the_fanout_keeps_the_v1_root() {
	mut sink := ObjectSink{}
	mut items := []string{}
	for i in 0 .. default_fanout + 3 {
		items << '[e ${i}]'
	}
	d := v2_doc(items.join('\n'))
	assert d.elements.len > default_fanout
	root := store_document(mut sink, d, default_fanout)
	p := sink.get(root) or { panic('root') }
	assert p[0] == obj_doc && p[1] == 1 && p.len == 66
	back := load_document_from(sink, root) or { panic(err) }
	assert v2_canon(back) == v2_canon(d)
	assert mark_live(sink, [root]).len == sink.len(), 'every object reachable'
}

fn test_a_v1_root_of_a_small_document_still_loads_and_diffs_against_v2() {
	mut sink := ObjectSink{}
	d := v2_doc('[a [x 1]]')
	// the v1 form, as the engine wrote it before v2
	mut ph := [][]u8{}
	prolog_root := build_seqtree(mut sink, ph, default_fanout)
	mut eh := [][]u8{}
	for el in d.elements {
		eh << store_item(mut sink, el, default_fanout)
	}
	elem_root := build_seqtree(mut sink, eh, default_fanout)
	mut v1 := [obj_doc, u8(1)]
	v1 << prolog_root
	v1 << elem_root
	r1 := sink.put(v1)
	back := load_document_from(sink, r1) or { panic(err) }
	assert v2_canon(back) == v2_canon(d)
	// the same document now: its root is the element object itself
	r2 := store_document(mut sink, d, default_fanout)
	assert r1 != r2
	assert diff_docs(sink, r1, r2).len == 0, 'the same elements: no difference'
	d3 := v2_doc('[a [x 2]]')
	r3 := store_document(mut sink, d3, default_fanout)
	assert diff_docs(sink, r1, r3).len > 0
	assert diff_docs(sink, r2, r3).len > 0
	live := mark_live(sink, [r1, r2])
	for k, _ in live {
		assert (sink.get_hex(k) or { []u8{} }).len > 0
	}
}
