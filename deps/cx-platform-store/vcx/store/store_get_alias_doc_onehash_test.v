module store

import code { is_err_value, render_canonical }
import cx

// cx-platform-store#61 (cell store-seat-134: the client's per-read garbage is the tail
// of the read row): a wire get-alias-doc parsed the document text it read twice — once
// for the value and once more inside the integrity rehash (cx_text_hash). The text is
// parsed once: the address and the document come from one parse (cx_text_hash_doc).
fn test_a_wire_read_parses_its_document_text_once() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	text := '[doc id=d2 [status held] [n 2]]'
	hash := cx.cx_text_hash(text) or { panic('hash: ${err}') }
	p0 := gad_text_parses
	r := gad_wire_doc(hash, text)
	assert !is_err_value(r), render_canonical(r)
	assert gad_text_parses - p0 == 1, 'the read text is parsed once (parsed ${gad_text_parses - p0})'
	assert render_canonical(r) == render_canonical((cx.parse(text) or { panic('p') }).elements[0])
}

// the answers are unchanged: a text that does not rehash to the address is an
// integrity error, an undecodable one too, and the tombstone rides verbatim
fn test_a_wire_read_still_checks_the_address() {
	store_counting = true // cx-platform-store#69: the counters this file reads count only while it is on
	defer {
		store_counting = false
	}
	text := '[doc id=d2 [n 2]]'
	other := cx.cx_text_hash('[doc id=d3 [n 3]]') or { panic('hash') }
	bad := gad_wire_doc(other, text)
	assert is_err_value(bad) && render_canonical(bad).contains('CXER1120'), render_canonical(bad)
	und := gad_wire_doc(other, '[doc id=')
	assert is_err_value(und) && render_canonical(und).contains('CXER1120'), render_canonical(und)
	tomb := '[erased hash="${other}"]'
	t := gad_wire_doc(other, tomb)
	assert !is_err_value(t) && t.is_element() && t.element().name == 'erased', render_canonical(t)
}
