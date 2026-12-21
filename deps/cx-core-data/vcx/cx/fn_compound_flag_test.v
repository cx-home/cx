module cx

import os

// fn_compound_flag_test.v — cx-private#1926 slice 1. node_flag_has_fn and
// node_flag_compound are set at construction and must equal the walks they
// stand for (contains_fn_value_walk / has_compound_key_walk) on every node a
// reader, a decoder or a constructor builds — the bit is read first and the
// walk runs only on a hit, so a bit that is CLEAR where the walk says true is
// the error this test exists to catch (a SET bit where the walk says false
// costs a walk, not an answer, and is allowed on the vector-backed array
// verbs). The reference walks below are the old bodies, kept here on purpose.

fn walk_fn(n Node) bool {
	if n.is_element() {
		el := n.element()
		if el.name == fn_value_marker_name {
			return true
		}
		if !isnil(el.table) {
			for row in el.table.rows {
				for cell in row {
					match cell {
						ArrayNode {
							if walk_fn(mk_array_node(cell)) {
								return true
							}
						}
						MapNode {
							if walk_fn(mk_map_node(cell)) {
								return true
							}
						}
						SequenceNode {
							if walk_fn(mk_sequence_node(cell)) {
								return true
							}
						}
						else {}
					}
				}
			}
		}
		for it in el.items {
			if walk_fn(it) {
				return true
			}
		}
		return false
	}
	if n.is_map_node() {
		for e in n.map_node().entries() {
			if walk_fn(e.value) {
				return true
			}
		}
		return false
	}
	if n.is_sequence_node() {
		for it in n.sequence_node().items {
			if walk_fn(it) {
				return true
			}
		}
	}
	if n.is_array_node() {
		for it in n.array_node().items {
			if walk_fn(it) {
				return true
			}
		}
	}
	return false
}

fn walk_compound(n Node) bool {
	if n.is_map_node() {
		for e in n.map_node().entries() {
			if e.is_compound() {
				return true
			}
			if e.decl_kind() == '' && walk_compound(e.value) {
				return true
			}
		}
		return false
	}
	if n.is_element() {
		for it in n.element().items {
			if walk_compound(it) {
				return true
			}
		}
	}
	if n.is_sequence_node() {
		for it in n.sequence_node().items {
			if walk_compound(it) {
				return true
			}
		}
	}
	if n.is_array_node() {
		for it in n.array_node().items {
			if walk_compound(it) {
				return true
			}
		}
	}
	return false
}

// bits_clear_where_walk_true: every node under n whose bit is clear while the
// walk finds the thing — the one disagreement that is an error.
fn bits_clear_where_walk_true(n Node, path string, mut out []string) {
	if !n.has_fn_bit() && walk_fn(n) {
		out << '${path}: has_fn bit clear, walk true'
	}
	if !n.has_compound_bit() && walk_compound(n) {
		out << '${path}: compound bit clear, walk true'
	}
	// and the answers themselves agree with the walks
	if contains_fn_value(n) != walk_fn(n) {
		out << '${path}: contains_fn_value ${contains_fn_value(n)} != walk ${walk_fn(n)}'
	}
	if has_compound_key(n) != walk_compound(n) {
		out << '${path}: has_compound_key ${has_compound_key(n)} != walk ${walk_compound(n)}'
	}
	if n.is_map_node() {
		for e in n.map_node().entries() {
			bits_clear_where_walk_true(e.value, '${path}/{${e.key_str()}}', mut out)
		}
	} else if n.is_element() {
		el := n.element()
		for i, it in el.items {
			bits_clear_where_walk_true(it, '${path}/${el.name}[${i + 1}]', mut out)
		}
	} else if n.is_sequence_node() {
		for i, it in n.sequence_node().items {
			bits_clear_where_walk_true(it, '${path}/(${i + 1})', mut out)
		}
	} else if n.is_array_node() {
		for i, it in n.array_node().items {
			bits_clear_where_walk_true(it, '${path}/[${i + 1}]', mut out)
		}
	}
}

fn doc_flag_errors(doc Document) []string {
	mut out := []string{}
	for i, n in doc.elements {
		bits_clear_where_walk_true(n, '/${i + 1}', mut out)
	}
	return out
}

fn test_the_constructors_set_the_fn_bit() {
	marker := mk_element(Element{ name: fn_value_marker_name })
	assert marker.has_fn_bit()
	assert contains_fn_value(marker)
	mut n := marker
	for i in 0 .. 64 {
		n = mk_element(Element{ name: 'w${i}', items: [mk_text('x'), n] })
		assert n.has_fn_bit(), 'depth ${i}'
		assert contains_fn_value(n)
	}
	m := mk_map_node(MapNode{ es: [mk_entry('k', n)] })
	assert m.has_fn_bit()
	assert contains_fn_value(m)
	s := mk_sequence_node(SequenceNode{ items: [mk_text('a'), m] })
	assert s.has_fn_bit() && contains_fn_value(s)
	a := mk_array_node(ArrayNode{ items: [s] })
	assert a.has_fn_bit() && contains_fn_value(a)
	clean := mk_element(Element{ name: 'a', items: [mk_text('x'), mk_element(Element{ name: 'b' }), mk_int(1)] })
	assert !clean.has_fn_bit() && !contains_fn_value(clean)
	assert !mk_text(fn_value_marker_name).has_fn_bit()
	// the grown path carries what the caller tracked
	assert mk_element_grown(Element{ name: 'a', items: [marker] }, marker.pflags()).has_fn_bit()
	assert !mk_element_grown(Element{ name: 'a', items: [mk_text('x')] }, 0).has_fn_bit()
	assert mk_element_grown(Element{ name: fn_value_marker_name }, 0).has_fn_bit()
}

fn test_the_constructors_set_the_compound_bit() {
	plain := mk_map_node(MapNode{ es: [mk_entry('k', mk_int(1))] })
	assert !plain.has_compound_bit() && !has_compound_key(plain)
	c := mk_map_node(MapNode{ es: [mk_entry_compound('(1, 2)', mk_int(3))] })
	assert c.has_compound_bit()
	assert has_compound_key(c)
	el := mk_element(Element{ name: 'a', items: [mk_text('x'), c] })
	assert el.has_compound_bit() && has_compound_key(el)
	outer := mk_map_node(MapNode{ es: [mk_entry('inner', c)] })
	assert outer.has_compound_bit() && has_compound_key(outer)
	s := mk_sequence_node(SequenceNode{ items: [outer] })
	assert s.has_compound_bit() && has_compound_key(s)
	a := mk_array_node(ArrayNode{ items: [mk_int(1), s] })
	assert a.has_compound_bit() && has_compound_key(a)
	// a compound key is not a function value and vice versa
	assert !c.has_fn_bit()
	assert !mk_element(Element{ name: fn_value_marker_name }).has_compound_bit()
}

fn test_the_bits_survive_map_growth_and_replacement() {
	mut m := mk_map([]MapEntry{})
	for i in 0 .. 3 * map_index_threshold {
		m = map_append_absent(m, mk_entry('k${i}', mk_text('v')))
		assert !m.has_fn_bit() && !m.has_compound_bit(), 'clean growth at ${i}'
	}
	m = map_append_absent(m, mk_entry('f', mk_element(Element{ name: fn_value_marker_name })))
	assert m.has_fn_bit()
	m = map_append_absent(m, mk_entry_compound('(a, b)', mk_int(1)))
	assert m.has_fn_bit() && m.has_compound_bit()
	for i in 0 .. 2 * map_index_threshold {
		m = map_append_absent(m, mk_entry('after${i}', mk_text('v')))
		assert m.has_fn_bit() && m.has_compound_bit(), 'a bit lost growing at ${i}'
	}
	mut out := []string{}
	bits_clear_where_walk_true(m, '/', mut out)
	assert out.len == 0, '${out}'
	g := map_growable([mk_entry('a', mk_element(Element{ name: fn_value_marker_name }))].repeat(map_index_threshold))
	assert g.has_fn_bit() && contains_fn_value(g)
	gc := map_growable([mk_entry_compound('(1)', mk_int(1))].repeat(map_index_threshold))
	assert gc.has_compound_bit() && has_compound_key(gc)
}

fn test_the_data_reader_and_the_codecs_set_the_bits() {
	src := '[a [b [${fn_value_marker_name} x]] {k: [${fn_value_marker_name} y]} (1, [c])]'
	doc := parse(src) or { panic(err) }
	d := doc_flag_errors(doc)
	assert d.len == 0, '${d}'
	assert doc.elements.len == 1 && doc.elements[0].has_fn_bit()
	plain := parse('[a [b [c 1]] {k: 1, m: (1, 2)} [1, 2]]') or { panic(err) }
	pd := doc_flag_errors(plain)
	assert pd.len == 0, '${pd}'
	assert !plain.elements[0].has_fn_bit() && !plain.elements[0].has_compound_bit()
	bin := parse_data_bin(emit_data_bin(doc) or { panic(err) }) or { panic(err) }
	bd := doc_flag_errors(bin)
	assert bd.len == 0, 'data-bin: ${bd}'
	aj := parse_ast_json(emit_ast_json(doc)) or { panic(err) }
	ad := doc_flag_errors(aj)
	assert ad.len == 0, 'ast-json: ${ad}'
	xd := parse_xml('<a><b><${fn_value_marker_name}/></b></a>') or { panic(err) }
	xe := doc_flag_errors(xd)
	assert xe.len == 0, 'xml: ${xe}'
	assert xd.elements[0].has_fn_bit()
}

// Every document of this repository's corpus, read by the data reader: no bit
// is clear where its walk says true, and both answers equal their walks.
fn test_the_bits_agree_with_the_walks_over_the_corpus() {
	root := os.join_path(os.dir(@FILE), '..', '..', 'conformance')
	mut files := os.walk_ext(root, '.cxd')
	files.sort()
	assert files.len > 0, 'no corpus under ${root}'
	mut n := 0
	for f in files {
		text := os.read_file(f) or { continue }
		doc := parse(text) or { continue }
		d := doc_flag_errors(doc)
		assert d.len == 0, '${f}: ${d}'
		n++
		mut rest := text
		for {
			i := rest.index('[in-cx [#') or { break }
			after := rest[i + 9..]
			j := after.index('#]]') or { break }
			body := after[..j]
			rest = after[j..]
			cdoc := parse(body) or { continue }
			cd := doc_flag_errors(cdoc)
			assert cd.len == 0, '${f}: ${cd}'
			n++
		}
	}
	assert n > 100, 'only ${n} corpus documents read'
}
