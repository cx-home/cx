module cx

// compound_key_decode_test.v — RULED: CKEY-1 (cxdm §2.6.1). A compound map
// key rides AST JSON, ast_bin and data-bin as the kind `array` / `sequence`
// with its canonical image; every decoder re-reads the image and refuses one
// that is not a canonical key of the kind it names, never taking it as the
// string it spells (the adversarial reader's decoder finding).

fn ckey_doc() Document {
	return parse("[r {(1, 2): a, [3, 'x']: b, 4: c}]") or { panic(err) }
}

fn test_ckey_ast_json_round_trip() {
	doc := ckey_doc()
	j := emit_ast_json(doc)
	assert j.contains('"keyType":"sequence"'), j
	assert j.contains('"keyType":"array"'), j
	back := parse_ast_json(j) or { panic(err) }
	assert emit_cx(back) == emit_cx(doc)
}

fn test_ckey_ast_json_tampered_image_refuses() {
	j := emit_ast_json(ckey_doc())
	bad := j.replace('"key":"(1, 2)"', '"key":"hello"')
	assert bad != j, j
	if _ := parse_ast_json(bad) {
		assert false, 'a compound key whose image is no key was taken as text'
	}
	wrong := j.replace('"key":"(1, 2)","keyType":"sequence"', '"key":"(1, 2)","keyType":"array"')
	if wrong != j {
		if _ := parse_ast_json(wrong) {
			assert false, 'a compound key whose image names another kind was taken'
		}
	}
}

fn test_ckey_ast_bin_round_trip() {
	doc := ckey_doc()
	back := bin_to_doc(emit_ast_bin(doc)) or { panic(err) }
	assert emit_cx(back) == emit_cx(doc)
}

fn test_ckey_data_bin_round_trip() {
	// data-bin carries a map as a document's value (a map inside an element's
	// items is outside its projection, keyed or not), so the map is the doc.
	doc := parse("{(1, 2): a, [3, 'x']: b, 4: c}") or { panic(err) }
	assert emit_cx(doc).contains('(1, 2): a'), emit_cx(doc)
	b := emit_data_bin(doc) or { panic(err) }
	back := parse_data_bin(b) or { panic(err) }
	assert emit_cx(back) == emit_cx(doc)
}

fn test_ckey_reader_normalizes_and_refuses() {
	d := parse('[r {((1), (2, 3)): a, (5): b}]') or { panic(err) }
	assert emit_cx(d).contains('(1, 2, 3): a'), emit_cx(d)
	assert emit_cx(d).contains('5: b'), emit_cx(d)
	for bad in ['[r {(1, :k): a}]', '[r {[1, null]: a}]', '[r {(1, 2): a, (1, 2): b}]', '[r {(1, 2): ::int}]'] {
		if _ := parse(bad) {
			assert false, 'the data reading accepted ${bad}'
		}
	}
}

// REFUTE-1 r-009: the delimited emitter itself refuses a compound key (the
// CLI's --to=csv / --to=psv convert reached it without the codec adapter and
// dropped the maps at exit 0).
fn test_ckey_delimited_emit_refuses_a_compound_key() {
	doc := parse('[t [row a=1 [m {(1, 2): a}]] [row a=2 [m {(1, 2): b}]]]') or { panic(err) }
	for d in [u8(`,`), u8(`|`)] {
		if out := emit_delimited(doc, EmitOptions{ delimiter: d }) {
			assert false, 'emit_delimited wrote a compound-keyed map: ${out}'
		} else {
			assert err.msg().contains('E_COMPOUND_KEY_AT_BOUNDARY'), err.msg()
		}
	}
}
