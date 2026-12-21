module cx

import os

// err_flag_test.v — RULED: 1239-a (cx-core-data#45). The contains-err bit
// (node_flag_has_err) is set at construction and must equal the boundary walk
// (CO-2: an element's, a sequence's and an array's items, a map's entry
// values, an element named `err`) on
// every node of every document a reader or decoder builds. The walk below is
// the reference; a bit that disagrees with it anywhere fails the test, so a
// constructor, reader or decoder that stops setting it is caught here.

fn walk_has_err(n Node) bool {
	if n.is_map_node() {
		for e in n.map_node().entries() {
			if walk_has_err(e.value) {
				return true
			}
		}
		return false
	}
	if n.is_element() {
		el := n.element()
		if el.name == 'err' {
			return true
		}
		for it in el.items {
			if walk_has_err(it) {
				return true
			}
		}
	}
	if n.is_sequence_node() {
		for it in n.sequence_node().items {
			if walk_has_err(it) {
				return true
			}
		}
	}
	if n.is_array_node() {
		for it in n.array_node().items {
			if walk_has_err(it) {
				return true
			}
		}
	}
	return false
}

// flag_disagreements: every node under n whose bit is not the walk's answer.
fn flag_disagreements(n Node, path string, mut out []string) {
	if n.has_err() != walk_has_err(n) {
		out << '${path}: bit=${n.has_err()} walk=${walk_has_err(n)}'
	}
	if n.is_map_node() {
		for e in n.map_node().entries() {
			flag_disagreements(e.value, '${path}/{${e.key_str()}}', mut out)
		}
	} else if n.is_element() {
		el := n.element()
		for i, it in el.items {
			flag_disagreements(it, '${path}/${el.name}[${i + 1}]', mut out)
		}
	} else if n.is_sequence_node() {
		for i, it in n.sequence_node().items {
			flag_disagreements(it, '${path}/(${i + 1})', mut out)
		}
	} else if n.is_array_node() {
		for i, it in n.array_node().items {
			flag_disagreements(it, '${path}/[${i + 1}]', mut out)
		}
	}
}

fn doc_disagreements(doc Document) []string {
	mut out := []string{}
	for i, n in doc.elements {
		flag_disagreements(n, '/${i + 1}', mut out)
	}
	return out
}

fn assert_doc_err(doc Document, want bool, label string) {
	d := doc_disagreements(doc)
	assert d.len == 0, '${label}: ${d}'
	mut any := false
	for n in doc.elements {
		if n.has_err() {
			any = true
		}
	}
	assert any == want, '${label}: root bit ${any}, want ${want}'
}

fn test_err_flag_the_data_reader_sets_it() {
	assert_doc_err(parse('[a [b [c 1]]]') or { panic(err) }, false, 'err-free')
	assert_doc_err(parse("[a [b [err code='cx-err:CXER0100' message=x]] [c 2]]") or { panic(err) }, true, 'deep err')
	assert_doc_err(parse("[err code='cx-err:CXER0100']") or { panic(err) }, true, 'top err')
	assert_doc_err(parse("[a {k: 1, m: [err code=x]}]") or { panic(err) }, true, 'err in a map value')
	assert_doc_err(parse("[a (1, [err code=x])]") or { panic(err) }, true, 'err in a sequence')
	assert_doc_err(parse("[a k=err [errs 1]]") or { panic(err) }, false, 'a name that is not err')
}

fn test_err_flag_the_constructors_set_it() {
	leaf := mk_element(Element{ name: 'err', attrs: [] })
	assert leaf.has_err()
	mut n := leaf
	for i in 0 .. 64 {
		n = mk_element(Element{ name: 'w${i}', items: [mk_text('x'), n] })
		assert n.has_err()
	}
	m := mk_map_node(MapNode{ es: [MapEntry{ key_type: .string_type, key_value: sv_of('k'), value: n }] })
	assert m.has_err()
	clean := mk_element(Element{ name: 'a', items: [mk_text('x'), mk_element(Element{ name: 'b' })] })
	assert !clean.has_err()
	assert !mk_text('err').has_err()
}

fn test_err_flag_the_codecs_set_it() {
	src := "[a [b [err code='cx-err:CXER0100' message=x]] {k: [err code=y]}]"
	doc := parse(src) or { panic(err) }
	assert_doc_err(parse_ast_json(emit_ast_json(doc)) or { panic(err) }, true, 'ast-json')
	assert_doc_err(parse_data_bin(emit_data_bin(doc) or { panic(err) }) or { panic(err) }, true, 'data-bin')
	assert_doc_err(parse_xml("<a><b><err code='x'/></b></a>") or { panic(err) }, true, 'xml')
	assert_doc_err(parse_xml('<a><b/></a>') or { panic(err) }, false, 'xml err-free')
}

// Every document of this repository's corpus, read by the data reader: the
// bit agrees with the walk on every node.
fn test_err_flag_agrees_with_the_walk_over_the_corpus() {
	root := os.join_path(os.dir(@FILE), '..', '..', 'conformance')
	mut files := os.walk_ext(root, '.cxd')
	files.sort()
	assert files.len > 0, 'no corpus under ${root}'
	mut n := 0
	for f in files {
		text := os.read_file(f) or { continue }
		doc := parse(text) or { continue }
		d := doc_disagreements(doc)
		assert d.len == 0, '${f}: ${d}'
		n++
		// each case's [in-cx [# … #]] and [out-cx …] input, read on its own
		mut rest := text
		for {
			i := rest.index('[in-cx [#') or { break }
			after := rest[i + 9..]
			j := after.index('#]]') or { break }
			body := after[..j]
			rest = after[j..]
			cdoc := parse(body) or { continue }
			cd := doc_disagreements(cdoc)
			assert cd.len == 0, '${f}: ${cd}'
			n++
		}
	}
	assert n > 100, 'only ${n} corpus documents read'
}

// The amortized growth paths publish without rescanning (O(1) per insertion):
// a grown map carries the bit of the map it grew from OR the appended value's.
fn test_err_flag_survives_map_growth() {
	mut m := mk_map([]MapEntry{})
	for i in 0 .. 3 * map_index_threshold {
		m = map_append_absent(m, mk_entry('k${i}', mk_text('v')))
		assert !m.has_err(), 'clean growth at ${i}'
	}
	m = map_append_absent(m, mk_entry('bad', mk_element(Element{ name: 'err' })))
	assert m.has_err()
	for i in 0 .. 2 * map_index_threshold {
		m = map_append_absent(m, mk_entry('after${i}', mk_text('v')))
		assert m.has_err(), 'the bit lost growing past the err at ${i}'
	}
	mut out := []string{}
	flag_disagreements(m, '/', mut out)
	assert out.len == 0, '${out}'
	g := map_growable([mk_entry('a', mk_element(Element{ name: 'err' }))].repeat(map_index_threshold))
	assert g.has_err()
}

fn test_err_flag_mk_element_grown_matches_mk_element() {
	items := [mk_text('x'), mk_element(Element{ name: 'err' })]
	assert mk_element_grown(Element{ name: 'a', items: items }, node_flag_has_err).has_err()
	assert !mk_element_grown(Element{ name: 'a', items: [mk_text('x')] }, 0).has_err()
	assert mk_element_grown(Element{ name: 'err' }, 0).has_err()
}
