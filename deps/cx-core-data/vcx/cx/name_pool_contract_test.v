module cx

// #1178 — the `name_pool` interning contract, asserted directly.
//
// The pool is a flat slice scanned linearly, and its docstring states the
// assumption that makes that the right structure: "typical CX documents have
// ≤ ~50 distinct element / attribute names". Nothing enforced it. Bare body
// text reached the pool through a SPECULATIVE `read_name` in the ElementMeta
// loop — the parser reads a name-shaped token, then discovers no `=` follows
// and rewinds it into the body — so every distinct body value became a
// permanent pool entry. The pool grew to O(document), every subsequent intern
// scanned all of it, and the parser went quadratic in body-text cardinality.
//
// `[name Alice]` is the single most common shape in CX data (it is the shape
// code.md §5.2's own worked examples use), so this hit ordinary documents:
// 200k rows took 47.8 s, and quoting every value made it 71x faster — an
// absurd thing for a format to require of its own canonical spelling.
//
// These tests assert the CONTRACT (pool size stays bounded by the number of
// distinct NAMES) rather than a wall-clock number, so they are deterministic
// and cannot go flaky on a loaded machine. A timing test would have to pick a
// threshold; this one states the invariant the linear scan is predicated on,
// which is the thing that actually has to stay true.

// parse_pool returns the name pool after parsing `src`, so a test can look at
// what interning actually retained.
fn parse_pool(src string) []string {
	mut p := new_parser(src)
	p.parse_document() or { panic('parse should succeed, got: ${err}') }
	return p.name_pool
}

// The defect, red-proven: 500 distinct bare body values, three distinct names.
// Before the fix the pool held 503 entries; the contract allows 3.
fn test_bare_body_text_does_not_enter_the_name_pool() {
	mut b := []string{cap: 502}
	b << '[data'
	for i in 0 .. 500 {
		b << ' [row [name value-${i}]]'
	}
	b << ']'
	pool := parse_pool(b.join(''))
	// Names present: `data`, `row`, `name`. Nothing else may be interned.
	assert pool.len == 3, 'name pool grew to ${pool.len} entries on 500 distinct'
		+ ' bare bodies — body text is being interned (#1178). Pool: ${pool}'
	for want in ['data', 'row', 'name'] {
		assert want in pool, 'expected `${want}` in the pool, got ${pool}'
	}
}

// The pool must not grow with body cardinality. Same structure, 8x the rows,
// same pool — this is the property that keeps the linear scan honest.
fn test_pool_size_is_independent_of_body_cardinality() {
	mut small := []string{}
	small << '[data'
	for i in 0 .. 100 {
		small << ' [row [name v-${i}]]'
	}
	small << ']'
	mut large := []string{}
	large << '[data'
	for i in 0 .. 800 {
		large << ' [row [name v-${i}]]'
	}
	large << ']'
	assert parse_pool(small.join('')).len == parse_pool(large.join('')).len
}

// Attribute names ARE names and must still intern — the fix defers interning
// to the paths that confirm a name, it does not stop interning.
fn test_attribute_names_still_intern() {
	pool := parse_pool('[row id=1 host="h" port=80]')
	for want in ['row', 'id', 'host', 'port'] {
		assert want in pool, 'attribute name `${want}` must intern, got ${pool}'
	}
}

// A typed attribute (`name::T=value`) confirms the name through the `::`
// branch, which has its own intern site.
fn test_typed_attribute_name_interns() {
	pool := parse_pool('[row port::u16=80]')
	assert 'port' in pool, 'typed attribute name must intern, got ${pool}'
}

// `name::T` with NO `=` is a typed body element, not an attribute — it rewinds
// into the body and must leave nothing behind.
fn test_typed_body_element_does_not_intern_its_head() {
	// `title` here is a body element head parsed by the body parser, not an
	// attribute of `attr`. What matters is that the speculative read that
	// rewound did not intern; the body parser interns what it genuinely uses.
	pool := parse_pool('[attr [id::string] [title::string]]')
	assert 'attr' in pool
	assert pool.len <= 4, 'typed-body rewind left extra pool entries: ${pool}'
}

// A non-ASCII body must round-trip whole. This is not a rewind-width test:
// `is_name_start` takes a `u8` and is ASCII-only, so a non-ASCII body never
// enters the speculative branch at all and reaches the body parser directly.
// It is pinned because that ASCII gate is exactly what makes rewinding by the
// interned (NFC-normalized) length harmless today — the fix rewinds by the
// source span instead, so the two can never disagree if that gate widens.
fn test_non_ascii_body_round_trips_whole() {
	// U+212B ANGSTROM SIGN, built from bytes: it normalizes to U+00C5 under
	// NFC (3 bytes to 2), and a source literal would be silently normalized
	// by an editor, which would quietly turn this into an ASCII-adjacent test.
	angstrom := [u8(0xe2), 0x84, 0xab].bytestr()
	assert angstrom.len == 3
	want := angstrom + 'bc'
	doc := parse('[row id=1 ' + want + ']') or { panic('parse failed: ${err}') }
	assert doc.elements.len == 1
	el := doc.elements[0].element()
	assert el.name == 'row'
	assert el.attrs.len == 1
	assert el.items.len == 1
	t := el.items[0].text_node()
	assert t.value == want, 'non-ASCII body did not round-trip: got `${t.value}`'
}
