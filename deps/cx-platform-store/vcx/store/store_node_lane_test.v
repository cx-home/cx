// store_node_lane_test.v — cx-core-data#74: the store's node lane. Wherever
// store_node_hash answers, its address is cx_text_hash(render_canonical(n)),
// byte for byte, and the object graph built from the node has the root the
// graph of the rendering's parse has — over every element of the store and
// journal corpora (each case file's tree, and every string in it that reads as
// CX) and over records built as put-doc and the journal build them. The
// journal's chain hash through the node lane is jrn_compute_hash over
// jrn_canonical_bytes.
module store

import code { render_canonical }
import cx
import cxstore
import os

fn snl_walk(n cx.Node, mut out []cx.Node) {
	if n.is_element() {
		out << n
		for it in n.element().items {
			snl_walk(it, mut out)
		}
	}
}

fn snl_strings(n cx.Node, mut out []string) {
	if n.is_element() {
		e := n.element()
		for a in e.attrs {
			if a.value.is_string() {
				out << a.value.string_value()
			}
		}
		for it in e.items {
			if it.kind() == .text_node {
				out << it.text_node().value
			}
			snl_strings(it, mut out)
		}
	}
}

// snl_project — a corpus element as put-doc's callers build records: the same
// names, every attribute as a string (its value's own text), element children
// only — the corpus' names and values, inside the node lane's class
fn snl_project(n cx.Node) ?cx.Node {
	if !n.is_element() {
		return none
	}
	e := n.element()
	if !store_plain_name(e.name) {
		return none
	}
	mut attrs := []cx.Attribute{}
	for a in e.attrs {
		if !store_plain_name(a.name) || a.is_ref {
			continue
		}
		sv := if a.value.is_string() { a.value.string_value() } else { '${a.value}' }
		attrs << cx.Attribute{
			name:  a.name
			value: cx.sv_of(sv)
		}
	}
	mut kids := []cx.Node{}
	for it in e.items {
		if k := snl_project(it) {
			kids << k
		}
	}
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: attrs
		items: kids
	})
}

fn snl_root(doc cx.Document) []u8 {
	mut sink := cxstore.ObjectSink{}
	return cxstore.store_document(mut sink, doc, cxstore.default_fanout)
}

// snl_check — the identity for one node; whether the node lane answered
fn snl_check(n cx.Node) bool {
	before := render_canonical(n)
	h := store_node_hash(n) or { return false }
	assert render_canonical(n) == before, 'the node lane changed its node: ${before}'
	want := cx.cx_text_hash(before) or {
		assert false, 'the node lane answered where the text lane refuses: ${before}'
		return true
	}
	assert h == want, 'address differs for ${before}: ${h} vs ${want}'
	parsed := cx.parse(before) or { panic('${before}: ${err}') }
	assert snl_root(cx.Document{ elements: [n] }) == snl_root(parsed), 'graph root differs for ${before}'
	return true
}

fn test_the_node_lane_is_the_text_lane_over_the_store_and_journal_corpora() {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut nodes := 0
	mut answered := 0
	mut projected := 0
	mut answered_projected := 0
	for f in files {
		src := os.read_file(f) or { continue }
		d := cx.parse(src) or { continue }
		mut els := []cx.Node{}
		mut strs := []string{}
		for top in d.elements {
			snl_walk(top, mut els)
			snl_strings(top, mut strs)
		}
		for s in strs {
			if !s.contains('[') {
				continue
			}
			sd := cx.parse(s) or { continue }
			for top in sd.elements {
				snl_walk(top, mut els)
			}
		}
		for n in els {
			nodes++
			if snl_check(n) {
				answered++
			}
			if p := snl_project(n) {
				projected++
				if snl_check(p) {
					answered_projected++
				}
			}
		}
	}
	assert nodes > 1000, 'the corpus walk found ${nodes} elements'
	assert answered_projected > 1000, 'the node lane answered ${answered} of ${nodes} corpus elements, ${answered_projected} of ${projected} projections'
	println('store_node_lane: ${answered} of ${nodes} corpus elements, ${answered_projected} of ${projected} projections')
}

fn snl_rec(name string, kv [][]string, ints map[string]i64, kids []cx.Node) cx.Node {
	mut attrs := []cx.Attribute{}
	for p in kv {
		attrs << cx.Attribute{
			name:  p[0]
			value: cx.sv_of(p[1])
		}
	}
	for k, v in ints {
		attrs << cx.Attribute{
			name:  k
			value: cx.sv_of(v)
		}
	}
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: kids
	})
}

fn test_built_records() {
	// strings the renderer must quote or escape, strings that look like other
	// types, integers at the edges
	odd := ['', ' ', 'a b', "it's", 'say "hi"', 'both \' and "', 'line\nbreak', 'tab\there',
		'back\\slash', 'ünïcödé ✓', '[not an element]', '{a: 1}', '(a, b)', '1', '-2', '3.5',
		'true', 'null', ':kw', '$hole', '@ref', '#id', '&anchor', '*merge', ';', '---',
		'1970-01-01T00:00:01Z', '2026-10-10T08:00:00+02:00', '2026-10-10T08:00:00.500Z',
		'08:00:00', 'sha2-256:1c28', 'genesis:', 'did:key:z6Mk']
	mut answered := 0
	for s in odd {
		n := snl_rec('like', [['w', '1'], ['i', '5'], ['body', s]], map[string]i64{}, [])
		if snl_check(n) {
			answered++
		}
		kid := snl_rec('p', [['v', s]], map[string]i64{}, [])
		if snl_check(snl_rec('doc', [['k', 'x']], map[string]i64{}, [kid, snl_rec('q', [],
			map[string]i64{}, [])])) {
			answered++
		}
	}
	// cx-platform-store#26: a text child, the element's only item — the
	// bulk-load row's [customer c1] [total 12.50] [status paid]
	mut texts := 0
	for s in odd {
		n := cx.mk_element(cx.Element{
			name:  'row'
			attrs: [cx.Attribute{
				name:  'id'
				value: cx.sv_of('7')
			}]
			items: [cx.mk_element(cx.Element{
				name:  'customer'
				items: [cx.mk_text(s)]
			}), cx.mk_element(cx.Element{
				name:  'total'
				items: [cx.mk_text('12.50')]
			})]
		})
		if snl_check(n) {
			texts++
		}
	}
	assert texts >= odd.len - 4, 'the node lane answered ${texts} of ${odd.len} rows with text children'
	answered += texts
	// a program's string scalar child ([customer [?str …]]): the textual form
	// takes the node lane, its address the original's rendering's, its graph
	// that rendering's parse's
	mut scal := 0
	for s in odd {
		n := cx.mk_element(cx.Element{
			name:  'row'
			attrs: [cx.Attribute{
				name:  'id'
				value: cx.sv_of('7')
			}]
			items: [cx.mk_element(cx.Element{
				name:  'customer'
				items: [cx.mk_string(s)]
			}), cx.mk_element(cx.Element{
				name:  'total'
				items: [cx.mk_string('12.50')]
			})]
		})
		before := render_canonical(n)
		t := store_node_textual(n) or { continue }
		h := store_node_hash(t) or { continue }
		assert render_canonical(n) == before, 'the textual form changed its node'
		want := cx.cx_text_hash(before) or { panic('${before}: ${err}') }
		assert h == want, 'address differs for ${before}: ${h} vs ${want}'
		parsed := cx.parse(before) or { panic('${before}: ${err}') }
		assert snl_root(cx.Document{ elements: [t] }) == snl_root(parsed), 'graph root differs for ${before}'
		scal++
	}
	assert scal >= odd.len - 4, 'the textual form answered ${scal} of ${odd.len} rows with string scalar children'
	// an integer typed inline (as the reader types `v=1`) is in the class; an
	// untyped one is not (the strict-canonical emitter quotes it, its rendering
	// reads back typed): refused, and the text lane stays the address
	for v in [i64(0), -1, 9223372036854775807, -9223372036854775807 - 1] {
		mut typed := snl_rec('n', [['k', 'x']], {
			'v': v
		}, [])
		assert !snl_check(typed), 'the node lane answered an untyped integer attribute'
		typed.element_mut().attrs[1].has_dtype = true
		typed.element_mut().attrs[1].dtype = .int_type
		assert snl_check(typed), 'the node lane refused a typed integer ${v}'
		answered++
	}
	assert answered >= 64, 'the node lane answered ${answered} built records'
	// outside the class: refused, the text lane is taken
	for n in [cx.mk_element(cx.Element{ name: 'cx:quote' }),
		cx.mk_element(cx.Element{ name: '__cx_meta__' }),
		cx.mk_element(cx.Element{
			name:  'a'
			items: [cx.mk_text('t'), cx.mk_element(cx.Element{ name: 'b' })]
		}),
		cx.mk_element(cx.Element{
			name:  'a'
			items: [cx.mk_text(' t')]
		}),
		cx.mk_element(cx.Element{
			name:  'a'
			attrs: [cx.Attribute{
				name:  'f'
				value: cx.sv_of(2.5)
			}]
		})] {
		if _ := store_node_hash(n) {
			assert false, 'the node lane answered ${render_canonical(n)}'
		}
	}
}

fn test_the_journal_records_take_the_node_lane() {
	for stream in ['', 's1', 'orders'] {
		for ts in ['1970-01-01T00:00:01Z', '2026-10-20T13:00:00.25Z', '2026-10-10T08:00:00+02:00'] {
			for seq in [1, 2, 16000] {
				for prev in ['genesis:', 'sha2-256:902dfe8cf83616e030e70ec30429c632601d4bd29308b757049706a3afb218a4'] {
					want := jrn_compute_hash(cx.cx_default_hash_algo, jrn_canonical_bytes(seq,
						'acme', stream, 'u', 'g', ts, prev, 'sha2-256:1c28')) or { panic('hash') }
					got := jrn_chain_hash(cx.cx_default_hash_algo, seq, 'acme', stream, 'u',
						'g', ts, prev, 'sha2-256:1c28') or { panic('chain') }
					assert got == want, 'chain hash differs: stream=${stream} ts=${ts} seq=${seq}'
					canonical := jrn_canonical_node(seq, 'acme', stream, 'u', 'g', ts, prev,
						'sha2-256:1c28')
					entry := jrn_build_entry(seq, 'acme', stream, 'u', 'g', ts, prev, want,
						'sha2-256:1c28')
					// a moved datetime spelling keeps both on the text lane
					lane := !ts.contains('+')
					assert snl_check(canonical) == lane, 'preimage lane ${lane} for ts=${ts}'
					assert snl_check(entry) == lane, 'entry lane ${lane} for ts=${ts}'
				}
			}
		}
	}
	// another algorithm keeps the text lane
	want := jrn_compute_hash('sha2-512', jrn_canonical_bytes(1, 'acme', '', 'u', 'g', '1970-01-01T00:00:01Z',
		'genesis:', 'sha2-256:1c28')) or { panic('hash') }
	got := jrn_chain_hash('sha2-512', 1, 'acme', '', 'u', 'g', '1970-01-01T00:00:01Z', 'genesis:',
		'sha2-256:1c28') or { panic('chain') }
	assert got == want
}

// cx-core-data#101 / cx-platform-store#151: the cx-platform-connector#75 delta
// — an atom attribute (`op=:create`) over a nested record — takes the node lane,
// with the text lane's address and graph root, parsed and as an evaluator
// builds it (its payload put rendered, parsed and hashed its text: 17 % of the
// journal append's CPU on the #75 row)
fn test_the_sync_delta_takes_the_node_lane_151() {
	for src in ["[delta op=:create identity='r-1' [record [id 'r-1'] [name 'Account x'] [email 'u@example.test']]]",
		"[ev [delta op=:update identity=r-2 [record [id r-2]]]]", '[e a=:x b=:y [f c=:z]]'] {
		d := cx.parse(src) or { panic(err) }
		assert snl_check(d.elements[0]), 'the node lane refused ${src}'
	}
	n := cx.mk_element(cx.Element{
		name:  'delta'
		attrs: [cx.Attribute{
			name:      'op'
			value:     cx.sv_of('create')
			has_dtype: true
			dtype:     .atom_type
		}, cx.Attribute{
			name:  'identity'
			value: cx.sv_of('r-1')
		}]
		items: [cx.mk_element(cx.Element{
			name:  'record'
			items: [cx.mk_element(cx.Element{
				name:  'id'
				items: [cx.mk_text('r-1')]
			})]
		})]
	})
	assert snl_check(n), 'the node lane refused a built delta'
}
