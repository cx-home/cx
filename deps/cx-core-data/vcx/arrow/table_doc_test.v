module arrow

import cx

// table_doc_test.v — a table document's columns beside its text (columnar.md §4.8, store.md §11.1;
// cx-core-data#83 row 5): the object written at put reads back, through the columns and a parse of
// the text outside the lists' spans, the value the parse of the whole text answers; a document
// with no list the column form takes stores no columns; a malformed object refuses CXER1120.

// td_render and td_parse stand for the store's renderer and its get-doc parse: a list value (an
// element named for the sequence marker, shaped or not) is written as its sequence `( … )`, and a
// sequence read back is that list value again.
fn td_render(n cx.Node) string {
	return cx.cx_emit_node_str(td_as_seq(n), true)
}

fn td_as_seq(n cx.Node) cx.Node {
	match n.kind() {
		.map_node {
			mut es := []cx.MapEntry{}
			for i in 0 .. n.map_len() {
				e := n.map_entry_at(i)
				es << cx.MapEntry{
					...e
					value: td_as_seq(e.value)
				}
			}
			return cx.mk_map(es)
		}
		.element {
			if n.element_head().name == '__cx_seq__' {
				return cx.mk_sequence_node(cx.SequenceNode{
					items: n.element().items.map(td_as_seq(it))
				})
			}
			return n
		}
		else {
			return n
		}
	}
}

fn td_from_seq(n cx.Node) cx.Node {
	match n.kind() {
		.map_node {
			mut es := []cx.MapEntry{}
			for i in 0 .. n.map_len() {
				e := n.map_entry_at(i)
				es << cx.MapEntry{
					...e
					value: td_from_seq(e.value)
				}
			}
			return cx.mk_map(es)
		}
		.sequence_node {
			return cx.mk_element(cx.Element{
				name:  '__cx_seq__'
				items: n.sequence_node().items.map(td_from_seq(it))
			})
		}
		else {
			return n
		}
	}
}

fn td_parse(s string) !cx.Node {
	doc := cx.parse(s)!
	if doc.elements.len != 1 {
		return error('td_parse: ${doc.elements.len} values')
	}
	return td_from_seq(doc.elements[0])
}

// td_list answers a shaped record list of `rows` records over int, float, text and bool columns,
// with a null in every seventh row's float and every eleventh row's text.
fn td_list(rows int, seed int) &cx.ShapedRecordList {
	sh := cx.mk_map_shape_strings(['id', 'x', 'name', 'ok']) or { panic('shape') }
	mut b := cx.new_record_list_builder()
	for i in 0 .. rows {
		x := if i % 7 == 3 { cx.mk_null() } else { cx.mk_float(f64(i * seed) * 0.5) }
		nm := if i % 11 == 5 { cx.mk_null() } else { cx.mk_string('n${(i * seed) % 13}') }
		b.push_record(cx.mk_shaped_map(sh, [cx.mk_int(i64(i) * 1000003 - i64(seed)), x, nm,
			cx.mk_bool(i % 3 == 0)]))
	}
	return b.finish()
}

fn td_doc(entries map[string]cx.Node) cx.Node {
	mut es := []cx.MapEntry{}
	for k, v in entries {
		es << cx.mk_entry(k, v)
	}
	return cx.mk_map(es)
}

fn td_canon(n cx.Node) string {
	return cx.cx_node_canonical(n) or { panic(err) }
}

fn test_a_table_document_reads_back_from_its_columns_as_its_text_parses() {
	l1 := td_list(3000, 1)
	l2 := td_list(5, 3)
	inner := td_doc({
		'b': cx.mk_shaped_record_list('__cx_seq__', l2)
		'k': cx.mk_string('kept')
	})
	for v in [
		td_doc({
			'rows': cx.mk_shaped_record_list('__cx_seq__', l1)
			'n':    cx.mk_int(2)
		}),
		td_doc({
			'a':     cx.mk_shaped_record_list('__cx_seq__', l1)
			'inner': inner
			'tail':  cx.mk_string('(not a list)')
		}),
	] {
		text := td_render(v)
		obj := table_doc_columns(v, text, td_render, td_parse)
		assert obj.len > 0, 'no columns stored for ${text#[..120]}'
		assert obj[0..6].bytestr() == 'CXCOL1'
		back := table_doc_read(text, obj, td_parse) or { panic(err) }
		whole := td_parse(text) or { panic(err) }
		assert td_canon(back) == td_canon(whole)
		assert td_render(back) == td_render(whole), 'the value read is not the value the text parses to, key order included'
		// the lists read their columns in place: no list in the value read was parsed from text
		mut shaped := 0
		for i in 0 .. back.map_len() {
			e := back.map_entry_at(i)
			if l := e.value.shaped_record_list() {
				shaped++
				for ch in l.chunks {
					for j in 0 .. ch.col_count() {
						assert ch.col(j).is_foreign(), 'a column of the list read is not read in place'
					}
				}
			}
		}
		assert shaped == 1
	}
}

fn test_a_document_with_no_list_the_column_form_takes_stores_no_columns() {
	// no list at all
	plain := td_doc({
		'n': cx.mk_int(1)
		's': cx.mk_string('x')
	})
	assert table_doc_columns(plain, td_render(plain), td_render, td_parse).len == 0
	// a list whose records are not records of one shape in columns (a list of ints)
	ints := cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: [cx.mk_int(1), cx.mk_int(2)]
	})
	d2 := td_doc({
		'xs': ints
	})
	assert table_doc_columns(d2, td_render(d2), td_render, td_parse).len == 0
	// a document whose text already holds a placeholder's spelling stores no columns
	d3 := td_doc({
		'rows': cx.mk_shaped_record_list('__cx_seq__', td_list(4, 2))
		'note': cx.mk_hole_node(cx.HoleNode{
			name: '__cxcol0'
		})
	})
	assert table_doc_columns(d3, td_render(d3), td_render, td_parse).len == 0
}

fn test_a_malformed_column_object_is_refused_cxer1120() {
	v := td_doc({
		'rows': cx.mk_shaped_record_list('__cx_seq__', td_list(50, 5))
		'n':    cx.mk_int(50)
	})
	text := td_render(v)
	obj := table_doc_columns(v, text, td_render, td_parse)
	assert obj.len > 0
	mut bad := map[string][]u8{}
	mut m := obj.clone()
	m[0] = `X`
	bad['magic'] = m
	m = obj.clone()
	m[8] = 2
	bad['count'] = m
	m = obj.clone()
	m[16] = u8(text.len + 1) // the span's start past the text's end
	m[17] = u8((text.len + 1) >> 8)
	bad['span'] = m
	m = obj.clone()
	m[16 + 16] ^= 8 // the file's offset moved off its start
	bad['offset'] = m
	m = obj.clone()
	m[m.len - 3] = `x` // the IPC file's closing magic
	bad['file'] = m
	bad['short'] = obj[0..12].clone()
	for what, b in bad {
		table_doc_read(text, b, td_parse) or {
			assert err.msg().starts_with('cx-err:CXER1120'), '${what}: ${err.msg()}'
			continue
		}
		assert false, '${what}: a malformed object read'
	}
}

fn td_count(obj []u8) int {
	return if obj.len < 16 { 0 } else { int(obj[8]) | int(obj[9]) << 8 }
}

fn td_rec_list(recs []cx.Node) cx.Node {
	mut b := cx.new_record_list_builder()
	for r in recs {
		b.push_record(r)
	}
	return cx.mk_shaped_record_list('__cx_seq__', b.finish())
}

// every put either stores no columns or reads back, through its columns, the value its text parses
// to — over lists of many chunks, a dictionary column, one record, a nested cell, a mixed column,
// lists that are a sequence's items, and lists in a sequence's maps; the lists the column form
// takes are the ones counted.
fn test_every_put_reads_back_as_its_text_parses_or_stores_no_columns() {
	dch := [
		cx.chunk_over(['k', 'v'], [cx.column_of_text_repeated('a', 3),
			cx.column_of_ints([i64(1), 2, 3])], 3) or { panic('dict chunk') },
		cx.chunk_over(['k', 'v'], [cx.column_of_text_repeated('a', 2),
			cx.column_of_ints([i64(4), 5])], 2) or { panic('dict chunk 2') },
	]
	sh := cx.mk_map_shape_strings(['a', 'b']) or { panic('shape') }
	nested := td_rec_list([
		cx.mk_shaped_map(sh, [cx.mk_int(1), td_doc({
			'x': cx.mk_int(2)
		})]),
		cx.mk_shaped_map(sh, [cx.mk_int(3), td_doc({
			'x': cx.mk_int(4)
		})]),
	])
	mixed := td_rec_list([cx.mk_shaped_map(sh, [cx.mk_int(1),
		cx.mk_int(2)]),
		cx.mk_shaped_map(sh, [cx.mk_int(3), cx.mk_string('four')])])
	many := cx.mk_shaped_record_list('__cx_seq__', td_list(140000, 7))
	one := cx.mk_shaped_record_list('__cx_seq__', td_list(1, 9))
	dict := cx.mk_shaped_record_list('__cx_seq__', cx.list_of_chunks(dch))
	pair := cx.mk_element(cx.Element{
		name:  '__cx_seq__'
		items: [one, dict]
	})
	cases := {
		'many chunks':                 [td_doc({
			'rows': many
		}),
			cx.mk_int(1)]
		'a dictionary column':         [
			td_doc({
				'rows': dict
				'n':    cx.mk_int(5)
			}),
			cx.mk_int(1),
		]
		'one record':                  [td_doc({
			'r': one
		}),
			cx.mk_int(1)]
		'a nested cell':               [
			td_doc({
				'nested': nested
				'rows':   one
			}),
			cx.mk_int(1),
		]
		'a mixed column':              [td_doc({
			'mixed': mixed
		}),
			cx.mk_int(0)]
		// a list that is itself a sequence's item splices into that sequence when its text is
		// parsed, so the text does not parse to the lists: no columns (the read-back check)
		'lists in a sequence':         [
			td_doc({
				'pair': pair
				'tail': cx.mk_int(0)
			}),
			cx.mk_int(0),
		]
		'lists in a sequence of maps': [
			td_doc({
				'pair': cx.mk_element(cx.Element{
					name:  '__cx_seq__'
					items: [td_doc({
						'a': one
					}), td_doc({
						'b': dict
					})]
				})
			}),
			cx.mk_int(2),
		]
	}
	for what, c in cases {
		v := c[0]
		want := int(c[1].scalar_value().int_value())
		text := td_render(v)
		obj := table_doc_columns(v, text, td_render, td_parse)
		assert td_count(obj) == want, '${what}: ${td_count(obj)} list(s) taken, not ${want}'
		if obj.len == 0 {
			continue
		}
		back := table_doc_read(text, obj, td_parse) or { panic('${what}: ${err}') }
		whole := td_parse(text) or { panic(err) }
		assert td_canon(back) == td_canon(whole), what
		assert td_render(back) == td_render(whole), what
	}
}

// td_render_top stands for the store's renderer as it writes a list on its own: a list in value
// position is its sequence `( … )`, but a list at the top of a rendering is a document of its
// items, one per line (code.render_canonical's top level). A list's span is its text in value
// position (columnar.md §4.8), so the column form must not take the list's own rendering for it.
fn td_render_top(n cx.Node) string {
	if n.kind() == .element && n.element_head().name == '__cx_seq__' {
		return n.element().items.map(td_render(it)).join('\n')
	}
	return td_render(n)
}

fn td_twice() cx.Node {
	l := td_list(4, 4)
	return td_doc({
		'a': cx.mk_shaped_record_list('__cx_seq__', l)
		'b': cx.mk_shaped_record_list('__cx_seq__', l)
	})
}

fn test_a_list_whose_own_rendering_is_not_its_span_is_still_taken() {
	cases := {
		'one list':            td_doc({
			'rows': cx.mk_shaped_record_list('__cx_seq__', td_list(3, 1))
		})
		'two lists':           td_doc({
			'a':    cx.mk_shaped_record_list('__cx_seq__', td_list(70000, 2))
			'name': cx.mk_string('t')
			'b':    cx.mk_shaped_record_list('__cx_seq__', td_list(5, 3))
		})
		'the same list twice': td_twice()
	}
	alone := cx.mk_shaped_record_list('__cx_seq__', td_list(3, 1))
	assert td_render_top(alone) != td_render(alone), 'the stand-in renders a list alone as its span'
	for what, v in cases {
		text := td_render_top(v)
		obj := table_doc_columns(v, text, td_render_top, td_parse)
		want := if what == 'one list' { 1 } else { 2 }
		assert td_count(obj) == want, '${what}: ${td_count(obj)} list(s) taken, not ${want}'
		back := table_doc_read(text, obj, td_parse) or { panic('${what}: ${err}') }
		whole := td_parse(text) or { panic(err) }
		assert td_canon(back) == td_canon(whole), what
		assert td_render_top(back) == td_render_top(whole), what
	}
}

// The outside text (columnar.md §4.8 "The text outside the lists"): the stored text with each taken
// list's span cut down to its opening byte reads back, with the column object, the value the whole
// text reads back — for one list, two lists with text between them, a list nested in a map, a list
// first and last — and is the whole text less the spans' bytes but their openers; an outside text a
// span does not fit refuses CXER1120.
fn test_the_text_outside_the_lists_reads_back_as_the_whole_text_does() {
	inner := td_doc({
		'b': cx.mk_shaped_record_list('__cx_seq__', td_list(7, 3))
		'k': cx.mk_string('kept (')
	})
	cases := {
		'one list':          td_doc({
			'rows': cx.mk_shaped_record_list('__cx_seq__', td_list(3000, 1))
			'n':    cx.mk_int(2)
		})
		'two lists between': td_doc({
			'a':     cx.mk_shaped_record_list('__cx_seq__', td_list(40, 2))
			'inner': inner
			'tail':  cx.mk_string('(not a list)')
			'z':     cx.mk_shaped_record_list('__cx_seq__', td_list(1, 4))
		})
		'the same list twice': td_twice()
	}
	for what, v in cases {
		text := td_render(v)
		obj := table_doc_columns(v, text, td_render, td_parse)
		assert obj.len > 0, '${what}: no columns stored'
		outside := table_doc_outside(text, obj) or { panic('${what}: ${err}') }
		mut cut := 0
		n := td_count(obj)
		for i in 0 .. n {
			s := int(td_u64(obj, 16 + 32 * i))
			e := int(td_u64(obj, 16 + 32 * i + 8))
			cut += e - s - 1
		}
		assert outside.len == text.len - cut, '${what}: the outside text is not the whole text less the spans but their openers'
		assert outside.len < text.len, '${what}'
		whole := table_doc_read(text, obj, td_parse) or { panic('${what}: ${err}') }
		back := table_doc_read_outside(outside, obj, td_parse) or { panic('${what}: ${err}') }
		assert td_render(back) == td_render(whole), '${what}: the outside text does not read back as the whole text does, key order included'
		assert td_canon(back) == td_canon(td_parse(text) or { panic(err) }), what
		mut shaped := 0
		for i in 0 .. back.map_len() {
			if l := back.map_entry_at(i).value.shaped_record_list() {
				shaped++
				for ch in l.chunks {
					for j in 0 .. ch.col_count() {
						assert ch.col(j).is_foreign(), '${what}: a column of the list read is not read in place'
					}
				}
			}
		}
		assert shaped >= 1, what
		// an outside text a span does not fit
		for bwhat, b in {
			'short':  outside[..outside.len / 2]
			'opener': outside.replace_once('(', '{')
			'empty':  ''
		} {
			table_doc_read_outside(b, obj, td_parse) or {
				assert err.msg().starts_with('cx-err:CXER1120'), '${what} ${bwhat}: ${err.msg()}'
				continue
			}
			assert false, '${what} ${bwhat}: an outside text its spans do not fit read'
		}
	}
}
