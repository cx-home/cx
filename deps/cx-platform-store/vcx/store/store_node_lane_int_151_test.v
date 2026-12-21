// store_node_lane_int_151_test.v — cx-platform-store#151 (piece P8): an element's integer or bool
// scalar item (`[n 1]`, a field of every #75 sync record) is in the node lane's class.
// store_render_exact_in refused it, so every put of such a record fell to the text lane: render,
// parse, canonicalize and hash its text (pjrn-p3b's gate 2(d) profile on box-p: 29 % of a laned
// append, 20.4 KB a call; the classic put pays the same). cx-core-data's node lane
// (cx_node_hash_doc) writes an inline int / bool scalar as the reader types it back, and refuses
// any spelling its passes would write. Wherever the lane answers, the address is the text lane's
// and the object graph's root is the rendering's parse's (sni_check) — for the node as parsed and
// as the daemon receives it (ast_bin), and as a program builds it (cx.mk_int / cx.mk_bool).
module store

import code { render_canonical }
import cx
import cxstore

fn sni_root(doc cx.Document) []u8 {
	mut sink := cxstore.ObjectSink{}
	return cxstore.store_document(mut sink, doc, cxstore.default_fanout)
}

// sni_check — store_node_lane_float_test.v's identity through the put's own entry
// (store_node_lane: the class walk with scalar_text, as store_put_prep_doc takes it): wherever
// the lane answers, its address is the text lane's, its text is the rendering's strict-canonical
// bytes, and the object graph's root (built from store_node_textual of the node, as the put does)
// is the rendering's parse's; whether the lane answered
fn sni_check(n cx.Node) bool {
	before := render_canonical(n)
	node, h, text := store_node_lane(n)
	if h == '' {
		return false
	}
	assert render_canonical(n) == before, 'the node lane changed its node: ${before}'
	want := cx.cx_text_hash(before) or {
		assert false, 'the node lane answered where the text lane refuses: ${before}'
		return true
	}
	assert h == want, 'address differs for ${before}: ${h} vs ${want}'
	assert text == (cx.cx_text_canonical(before) or { '' }), 'canonical text differs for ${before}: ${text}'
	parsed := cx.parse(before) or { panic('${before}: ${err}') }
	gnode := store_node_textual(node) or { node }
	assert sni_root(cx.Document{ elements: [gnode] }) == sni_root(parsed), 'graph root differs for ${before}'
	return true
}

fn sni_wire(n cx.Node) cx.Node {
	b := cx.emit_ast_bin(cx.Document{
		elements: [n]
	})
	d := cx.bin_to_doc(b) or { panic('ast_bin: ${err}') }
	return d.elements[0]
}

const sni_sync_records = ['[record [id "r-1"] [n 1]]',
	'[delta op=:create identity="r-1" [record [id "r-1"] [n 0]]]',
	'[record [id r-17] [name "amber basin"] [qty 42] [active true] [score -7]]',
	'[r [n 9223372036854775807]]', '[r [n -9223372036854775808]]', '[r [n 1] [m 2]]', '[r [n true]]',
	'[r [n false]]']

fn test_a_sync_record_with_int_and_bool_fields_takes_the_node_lane() {
	for src in sni_sync_records {
		n := (cx.parse(src) or { panic('${src}: ${err}') }).elements[0]
		assert sni_check(n), 'took the text lane (store_render_exact_in refused an int / bool scalar item): ${src}'
		assert sni_check(sni_wire(n)), 'as the daemon receives it (ast_bin), took the text lane: ${src}'
	}
}

fn test_a_built_int_and_bool_item_takes_the_node_lane() {
	for it in [cx.mk_int(5), cx.mk_int(-1), cx.mk_int(0), cx.mk_bool(true), cx.mk_bool(false)] {
		built := cx.mk_element(cx.Element{
			name:  'r'
			items: [cx.mk_element(cx.Element{
				name:  'id'
				items: [cx.mk_text('r-1')]
			}), cx.mk_element(cx.Element{
				name:  'n'
				items: [it]
			})]
		})
		assert sni_check(built), 'a built record took the text lane: ${render_canonical(built)}'
	}
}

// every spelling the reader takes for an int / bool item: wherever the lane answers it is the
// text lane's (sni_check asserts the identity); a form the core refuses stays on the text lane
fn test_every_spelling_hashes_as_the_text_lane() {
	for v in ['1', '-7', '+1', '-0', '0', '007', '0x1f', '0o17', '0b101', '1_000', '9223372036854775807',
		'true', 'false', '1 2', '1 true', '1 [k v]', '[k v] 2'] {
		src := '[r [id r-1] [n ${v}]]'
		d := cx.parse(src) or { continue }
		_ = sni_check(d.elements[0])
		_ = sni_check(sni_wire(d.elements[0]))
	}
}

// the put's own bytes: a sync record's put prep allocates no text lane (render + parse + hash of
// its text). Number: the prep of the 12,000-row's record <= 6 KB a call (pjrn-p3b measured the
// text lane at 20.4 KB a call); the lane's prep is read against the text lane's in the same run.
fn test_the_put_prep_of_a_sync_record_allocates_no_text_lane() {
	ms := &MemStore{
		url:     'mem://p8'
		backend: 'mem'
		is_open: true
	}
	n := (cx.parse('[delta op=:create identity="r-1" [record [id "r-1"] [name "amber basin"] [qty 42] [active true]]]') or {
		panic(err)
	}).elements[0]
	text := render_canonical(n)
	for _ in 0 .. 50 {
		_ = store_put_prep_doc(ms, n, []cx.Node{}, unsafe { nil })
		_, _ = cx.cx_text_hash_doc(text) or { panic(err) }
	}
	reps := 2000
	a0 := gc_thread_allocated()
	for _ in 0 .. reps {
		p := store_put_prep_doc(ms, n, []cx.Node{}, unsafe { nil })
		assert p.ok
	}
	a1 := gc_thread_allocated()
	for _ in 0 .. reps {
		_ = render_canonical(n)
		_, _ = cx.cx_text_hash_doc(text) or { panic(err) }
	}
	a2 := gc_thread_allocated()
	prep := f64(a1 - a0) / reps
	tl := f64(a2 - a1) / reps
	println('P8 bytes a put prep of a sync record: ${prep:.0} B (render + text lane alone ${tl:.0} B)')
	assert prep <= 6144.0, 'put prep ${prep:.0} B a call (text lane ${tl:.0} B): the record took the text lane'
}
