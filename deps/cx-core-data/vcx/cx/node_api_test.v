module cx

// node_api_test.v — the contract of the RP-2 node access API
// (cxdm_representation.md §4), pinned kind by kind.
//
// This is the test that has to stay green THROUGH the RP-1 flip. Today the API
// is implemented over the V sum type; at the flip `Node` becomes a 24-byte
// tagged struct and only the accessor bodies change. Every assertion below is
// written against the API's own promises — never against the sum type's
// internals — except `test_kind_agrees_with_the_sum_type`, which exists
// precisely to prove the pre-pass is behavior-free and is expected to be
// rewritten (not deleted) at the flip.
//
// Exhaustive by construction: one node per NodeKind, generated from the same
// variant list as the API itself, so a variant added to `Node` without an API
// entry fails to compile here.

// one_of_each returns one zero-valued node per kind, paired with the kind it
// must report. The zero value is enough: this file tests the DISPATCH, not the
// payloads (those have their own suites).
fn one_of_each() []Node {
	return [
		mk_element(Element{}),
		mk_text_node(TextNode{}),
		mk_scalar_node(ScalarNode{}),
		mk_alias_node(AliasNode{}),
		mk_hole_node(HoleNode{}),
		mk_comment_node(CommentNode{}),
		mk_pi_node(PINode{}),
		mk_xml_decl_node(XMLDeclNode{}),
		mk_cx_directive_node(CXDirectiveNode{}),
		mk_entity_ref_node(EntityRefNode{}),
		mk_raw_text_node(RawTextNode{}),
		mk_block_content_node(BlockContentNode{}),
		mk_entity_decl_node(EntityDeclNode{}),
		mk_element_decl_node(ElementDeclNode{}),
		mk_attlist_decl_node(AttlistDeclNode{}),
		mk_notation_decl_node(NotationDeclNode{}),
		mk_pe_reference_node(PEReferenceNode{}),
		mk_doctype_decl(DoctypeDecl{}),
		mk_conditional_sect_node(ConditionalSectNode{}),
		mk_interpolation_node(InterpolationNode{}),
		mk_eval_directive_node(EvalDirectiveNode{}),
		mk_sequence_node(SequenceNode{}),
		mk_array_node(ArrayNode{}),
		mk_map_node(MapNode{}),
		mk_path_node(PathNode{}),
		mk_match_node(MatchNode{}),
		mk_modify_node(ModifyNode{}),
		mk_document_node(DocumentNode{}),
		mk_iterator_node(IteratorNode{}),
		mk_lazy_record(LazyRecord{}),
		mk_native_held(NativeHeld{}),
	]
}

fn expected_kinds() []NodeKind {
	return [
		.element,
		.text_node,
		.scalar_node,
		.alias_node,
		.hole_node,
		.comment_node,
		.pi_node,
		.xml_decl_node,
		.cx_directive_node,
		.entity_ref_node,
		.raw_text_node,
		.block_content_node,
		.entity_decl_node,
		.element_decl_node,
		.attlist_decl_node,
		.notation_decl_node,
		.pe_reference_node,
		.doctype_decl,
		.conditional_sect_node,
		.interpolation_node,
		.eval_directive_node,
		.sequence_node,
		.array_node,
		.map_node,
		.path_node,
		.match_node,
		.modify_node,
		.document_node,
		.iterator_node,
		.lazy_record,
		.native_held,
	]
}

fn expected_names() []string {
	return [
		'Element',
		'TextNode',
		'ScalarNode',
		'AliasNode',
		'HoleNode',
		'CommentNode',
		'PINode',
		'XMLDeclNode',
		'CXDirectiveNode',
		'EntityRefNode',
		'RawTextNode',
		'BlockContentNode',
		'EntityDeclNode',
		'ElementDeclNode',
		'AttlistDeclNode',
		'NotationDeclNode',
		'PEReferenceNode',
		'DoctypeDecl',
		'ConditionalSectNode',
		'InterpolationNode',
		'EvalDirectiveNode',
		'SequenceNode',
		'ArrayNode',
		'MapNode',
		'PathNode',
		'MatchNode',
		'ModifyNode',
		'DocumentNode',
		'IteratorNode',
		'LazyRecord',
		'NativeHeld',
	]
}

// predicate_hits counts how many of the thirty kind predicates say yes. It must
// be exactly one for every node — the predicates partition the kinds.
fn predicate_hits(n Node) int {
	mut c := 0
	if n.is_element() { c++ }
	if n.is_text_node() { c++ }
	if n.is_scalar_node() { c++ }
	if n.is_alias_node() { c++ }
	if n.is_hole_node() { c++ }
	if n.is_comment_node() { c++ }
	if n.is_pi_node() { c++ }
	if n.is_xml_decl_node() { c++ }
	if n.is_cx_directive_node() { c++ }
	if n.is_entity_ref_node() { c++ }
	if n.is_raw_text_node() { c++ }
	if n.is_block_content_node() { c++ }
	if n.is_entity_decl_node() { c++ }
	if n.is_element_decl_node() { c++ }
	if n.is_attlist_decl_node() { c++ }
	if n.is_notation_decl_node() { c++ }
	if n.is_pe_reference_node() { c++ }
	if n.is_doctype_decl() { c++ }
	if n.is_conditional_sect_node() { c++ }
	if n.is_interpolation_node() { c++ }
	if n.is_eval_directive_node() { c++ }
	if n.is_sequence_node() { c++ }
	if n.is_array_node() { c++ }
	if n.is_map_node() { c++ }
	if n.is_path_node() { c++ }
	if n.is_match_node() { c++ }
	if n.is_modify_node() { c++ }
	if n.is_document_node() { c++ }
	if n.is_iterator_node() { c++ }
	if n.is_lazy_record() { c++ }
	if n.is_native_held() { c++ }
	return c
}

// accessor_reads calls the accessor that matches the node's own kind. It must
// not panic; anything else is an accessor wired to the wrong variant.
fn accessor_reads(n Node) bool {
	match n.kind() {
		.invalid { return false }
		.element { _ := n.element() 
			return true }
		.text_node { _ := n.text_node() 
			return true }
		.scalar_node { _ := n.scalar_node() 
			return true }
		.alias_node { _ := n.alias_node() 
			return true }
		.hole_node { _ := n.hole_node() 
			return true }
		.comment_node { _ := n.comment_node() 
			return true }
		.pi_node { _ := n.pi_node() 
			return true }
		.xml_decl_node { _ := n.xml_decl_node() 
			return true }
		.cx_directive_node { _ := n.cx_directive_node() 
			return true }
		.entity_ref_node { _ := n.entity_ref_node() 
			return true }
		.raw_text_node { _ := n.raw_text_node() 
			return true }
		.block_content_node { _ := n.block_content_node() 
			return true }
		.entity_decl_node { _ := n.entity_decl_node() 
			return true }
		.element_decl_node { _ := n.element_decl_node() 
			return true }
		.attlist_decl_node { _ := n.attlist_decl_node() 
			return true }
		.notation_decl_node { _ := n.notation_decl_node() 
			return true }
		.pe_reference_node { _ := n.pe_reference_node() 
			return true }
		.doctype_decl { _ := n.doctype_decl() 
			return true }
		.conditional_sect_node { _ := n.conditional_sect_node() 
			return true }
		.interpolation_node { _ := n.interpolation_node() 
			return true }
		.eval_directive_node { _ := n.eval_directive_node() 
			return true }
		.sequence_node { _ := n.sequence_node() 
			return true }
		.array_node { _ := n.array_node() 
			return true }
		.map_node { _ := n.map_node() 
			return true }
		.path_node { _ := n.path_node() 
			return true }
		.match_node { _ := n.match_node() 
			return true }
		.modify_node { _ := n.modify_node() 
			return true }
		.document_node { _ := n.document_node() 
			return true }
		.iterator_node { _ := n.iterator_node() 
			return true }
		.lazy_record { _ := n.lazy_record() 
			return true }
		.native_held { _ := n.native_held() 
			return true }
	}
}

fn test_kind_is_reported_for_every_variant() {
	nodes := one_of_each()
	kinds := expected_kinds()
	assert nodes.len == kinds.len
	assert nodes.len == 31, 'the API must cover every Node variant; update node_api_test.v and ast.v together'
	for i, n in nodes {
		assert n.kind() == kinds[i], 'node ${i} reported kind ${n.kind()}, want ${kinds[i]}'
	}
}

fn test_kind_name_round_trips() {
	nodes := one_of_each()
	names := expected_names()
	for i, n in nodes {
		assert n.kind().name() == names[i], 'kind ${n.kind()} named ${n.kind().name()}, want ${names[i]}'
	}
}

// The pre-pass promise: the API's answer and the sum type's answer are the same
// answer. This is what makes converting ~2,000 call sites behavior-free.
// Before the flip this asserted that the API's answer and the SUM TYPE's answer
// were the same answer — the proof that the pre-pass was behavior-free. There is
// no sum type now, so it asserts the property that replaced it: the header's
// kind and the predicates agree, for every kind, with no dispatch left over.
fn test_kind_agrees_with_the_predicates() {
	nodes := one_of_each()
	kinds := expected_kinds()
	for i, n in nodes {
		assert n.kind() == kinds[i]
		assert predicate_hits(n) == 1
		assert accessor_reads(n)
	}
}

// The representation split, pinned. A COMPOUND kind lives behind a pointer, so
// its accessor aliases the payload — writing through it is visible to every
// holder, which is what `_mut` is for. An INLINE kind has no heap object at all,
// so its accessor returns a value and there is nothing to alias. Getting these
// two confused is how a mechanical rewrite silently changes behavior.
fn test_compound_aliases_and_inline_does_not() {
	n := mk_element(Element{ name: 'root' })
	assert n.element_head().name == 'root'
	mut w := n.element_mut()
	w.name = 'changed'
	assert n.element_head().name == 'changed', 'a compound accessor must alias the payload'

	// An inline kind: the scalar rides in the Node header, so two reads are
	// independent copies and the node is immutable through them.
	s := mk_int(41)
	mut a := s.scalar_node()
	a.value = sv_int(99)
	assert s.int_value() == 41, 'an inline accessor must NOT alias — it returns a copy'
	assert s.scalar_node().value.int_value() == 41
}

fn test_predicates_partition_the_kinds() {
	for i, n in one_of_each() {
		assert predicate_hits(n) == 1, 'node ${i} (${n.kind().name()}) matched ${predicate_hits(n)} predicates, want exactly 1'
	}
}

fn test_every_accessor_matches_its_kind() {
	for n in one_of_each() {
		assert accessor_reads(n), 'accessor for ${n.kind().name()} did not read back'
	}
}


fn test_scalar_constructors_and_readers_round_trip() {
	i := mk_int(42)
	assert i.is_scalar_node() && i.is_int()
	assert i.int_value() == 42
	assert i.scalar_kind() == .int_type

	f := mk_float(1.5)
	assert f.is_float() && f.float_value() == 1.5
	assert f.scalar_kind() == .float_type

	b := mk_bool(true)
	assert b.is_bool() && b.bool_value() == true
	assert b.scalar_kind() == .bool_type

	nul := mk_null()
	assert nul.is_null() && nul.scalar_kind() == .null_type

	s := mk_string('hi')
	assert s.is_string() && s.string_value() == 'hi'
	assert s.scalar_kind() == .string_type

	t := mk_text('body')
	assert t.is_text_node() && t.text_node().value == 'body'
}

// A string-backed kind is still `is_string()`; `scalar_kind()` is what
// separates a date from a plain string. Pinned because a reader that tests the
// PAYLOAD where it meant to test the TYPE is the easy mistake here.
fn test_string_backed_kinds_are_separated_by_scalar_kind() {
	d := mk_scalar(.date_type, sv_of('2026-09-02'))
	assert d.is_string(), 'a date carries a string payload'
	assert d.scalar_kind() == .date_type
	assert !d.is_int()

	plain := mk_string('2026-09-02')
	assert plain.is_string()
	assert plain.scalar_kind() == .string_type
	assert d.string_value() == plain.string_value()
	assert d.scalar_kind() != plain.scalar_kind()
}

fn test_constructors_agree_with_the_kind_they_name() {
	assert mk_int(1).kind() == .scalar_node
	assert mk_text('x').kind() == .text_node
	assert mk_element(Element{}).kind() == .element
	assert mk_map_node(MapNode{}).kind() == .map_node
	assert mk_array_node(ArrayNode{}).kind() == .array_node
}


// The scalar-value half of the API. Same rule as the node half, different
// receiver — `is_int()` and `int_value()` coexist on Node and on ScalarValue.
fn test_scalar_value_kind_predicate_reader_triangle() {
	vals := [sv_int(7), sv_float(1.5), sv_bool(true), sv_string('s'), sv_null()]
	kinds := [ScalarValueKind.int_kind, .float_kind, .bool_kind, .string_kind, .null_kind]
	names := ['int', 'float', 'bool', 'string', 'null']
	for i, v in vals {
		assert v.kind() == kinds[i]
		assert v.kind().name() == names[i]
		mut hits := 0
		if v.is_int() { hits++ }
		if v.is_float() { hits++ }
		if v.is_bool() { hits++ }
		if v.is_string() { hits++ }
		if v.is_null() { hits++ }
		assert hits == 1, 'value ${i} matched ${hits} predicates, want exactly 1'
	}
	assert vals[0].int_value() == 7
	assert vals[1].float_value() == 1.5
	assert vals[2].bool_value() == true
	assert vals[3].string_value() == 's'
}

// sv_of is the form ~1,100 widening sites use, so it must agree with the typed
// constructors — and it must pass a ScalarValue through unchanged, because the
// same substitution lands on the ~55 identity casts too.
fn test_sv_of_widens_and_is_identity_on_a_scalar_value() {
	assert sv_of(i64(7)) == sv_int(7)
	assert sv_of(1.5) == sv_float(1.5)
	assert sv_of(true) == sv_bool(true)
	// built at runtime, not a literal: an interned-literal comparison here would
	// pass even with equality broken (see test_scalar_equality_compares_payloads_not_pointers)
	sv_runtime := 's' + ''
	assert sv_of(sv_runtime) == sv_string('s')
	assert sv_of(NullValue{}).is_null()

	already := sv_string('already')
	assert sv_of(already) == already, 'sv_of must be the identity on a ScalarValue'
}

// Equality on a NON-INTERNED string. This is the assertion that catches the
// raw-union-bytes bug; one built from two literals cannot, because V interns
// them and both sides then hold the same data pointer — which is exactly why
// the earlier `sv_of('s') == sv_string('s')` assertions in this file passed
// while `[= "abc" "abc"]` was answering false in the evaluator.
fn test_scalar_equality_compares_payloads_not_pointers() {
	// built at runtime, so its bytes live at a different address than the literal
	runtime := 'ab' + 'c'
	literal := 'abc'
	assert runtime == literal, 'precondition: the two strings are equal as strings'
	assert unsafe { runtime.str != literal.str }, 'precondition: and at different addresses'

	assert sv_string(runtime) == sv_string(literal), 'equal strings must compare equal'
	assert mk_string(runtime) == mk_string(literal), 'and so must the nodes carrying them'

	// the kinds must still separate
	assert sv_string('1') != sv_int(1)
	assert sv_int(1) != sv_float(1.0)
	assert sv_bool(false) != sv_null()

	// and payload differences must still register
	assert sv_string('abc') != sv_string('abd')
	assert sv_int(1) != sv_int(2)
	assert sv_float(1.5) != sv_float(2.5)
	assert sv_bool(true) != sv_bool(false)

	// null is equal only to null
	assert sv_null() == sv_null()
}

// ── the zero value (#1219 / #1211) ──────────────────────────────────────────
//
// A `cx.Node` nobody assigned — an array slot from `[]Node{len: n}`, a struct
// field left unset, a map miss — is all zero bytes. Before #1219 that zero
// ANSWERED `is_element()` with a nil payload, because `.element` was NodeKind's
// first member; the 22 compound accessors papered over it by returning an
// empty payload. The representation now has an INVALID zero: a zero Node is no
// kind at all, every predicate says no, and an accessor on it panics by name.
//
// Built at RUNTIME on purpose: a `Node{}` literal is the same bytes, but the
// producers that bite are the array-fill and the map-miss, so those are what
// is pinned.
fn test_zero_node_is_no_kind_at_all() {
	slots := []Node{len: 2}
	z := slots[1]
	assert !z.is_element(), 'a zero Node must not claim to be an Element'
	assert predicate_hits(z) == 0, 'a zero Node matched ${predicate_hits(z)} kind predicates, want 0'
	assert z.kind().name() != 'Element'
	assert z.kind() == .invalid
	assert !z.is_valid()
	assert z.kind().name() == 'Invalid'
	assert !accessor_reads(z), 'no accessor may read a zero Node'
	// every constructed node IS valid — the predicate separates exactly the zero
	for n in one_of_each() {
		assert n.is_valid(), '${n.kind().name()} must be valid'
	}

	m := map[string]Node{}
	miss := m['absent']
	assert !miss.is_element(), 'a map miss must not read as an empty Element'
	assert predicate_hits(miss) == 0
}

// `ScalarType`'s zero used to be `int_type`, so a `ScalarNode{ value: sv }`
// that omitted `data_type` claimed to be an integer whatever it held (#1211).
// The zero is now an invalid ascription — distinguishable from an explicit
// int — and `mk_scalar` derives the type from the value when it sees it.
fn test_unset_scalar_type_is_not_int() {
	blank := ScalarNode{}
	assert blank.data_type != .int_type, 'an unset data_type must not read as int_type'
	assert blank.data_type == .invalid_type
	// an explicit invalid ascription is "derive it", same as the unset one
	assert mk_scalar(.invalid_type, sv_int(3)).scalar_kind() == .int_type
	assert mk_scalar(.invalid_type, sv_bool(true)).scalar_kind() == .bool_type
	assert mk_scalar(.invalid_type, sv_null()).scalar_kind() == .null_type
	// the zero node never claims a scalar type either
	zero := []Node{len: 1}
	assert !zero[0].is_scalar_node() && !zero[0].is_int() && !zero[0].is_string()

	// runtime-built payloads, not literals
	s := mk_scalar_node(ScalarNode{ value: sv_string('ab' + 'c') })
	assert s.is_string()
	assert s.scalar_kind() == .string_type, 'derived from the value, want string_type'
	i := mk_scalar_node(ScalarNode{ value: sv_int(40 + 2) })
	assert i.is_int() && i.scalar_kind() == .int_type
	// an explicit, agreeing ascription is still honoured
	d := mk_scalar(.date_type, sv_string('2026-09-03'))
	assert d.scalar_kind() == .date_type
}

// #1275: an autotyped attribute's type NAME rides inline. Every parser hands
// the name in through `new_attribute(…, AttributeMeta{ data_type: … })`; a
// name the inline kind round-trips exactly must cost no AttributeMeta record,
// and the accessor must answer the same string it always did. The pool stays
// only for names the runtime value model collapses (sized numerics) and for
// namespace data — and a namespaced attribute with a round-tripping type
// still keeps the type OUT of the pool.
fn test_new_attribute_keeps_round_tripping_type_names_inline() {
	for name in ['int', 'float', 'bool', 'null', 'date', 'datetime', 'bytes', 'decimal',
		'bigint', 'duration', 'period', 'atom'] {
		a := new_attribute('k', sv_string('v'), AttributeMeta{ data_type: name })
		assert isnil(a.meta), 'type `${name}` must not allocate an AttributeMeta'
		assert a.has_dtype
		assert a.data_type() or { '' } == name
	}
	// the sized numerics collapse in ScalarType, so the NAME needs the pool
	for name in ['u8', 'u16', 'u32', 'u64', 'i8', 'i16', 'i32', 'i64', 'f16', 'f32', 'f64'] {
		a := new_attribute('k', sv_string('7'), AttributeMeta{ data_type: name })
		assert !isnil(a.meta), 'sized `${name}` still needs the pool'
		assert !a.has_dtype
		assert a.data_type() or { '' } == name
	}
	// no metadata at all: no allocation, no type
	plain := new_attribute('k', sv_string('v'), AttributeMeta{})
	assert isnil(plain.meta) && !plain.has_dtype
	assert plain.data_type() == none
	// namespace data allocates the pool, but the type stays inline
	ns := new_attribute('x:k', sv_string('1'), AttributeMeta{
		data_type: 'int'
		local:     'k'
		ns_uri:    'urn:x'
	})
	assert !isnil(ns.meta) && ns.has_dtype
	assert ns.meta.data_type == none
	assert ns.data_type() or { '' } == 'int'
	assert ns.local() == 'k'
	assert ns.ns_uri() or { '' } == 'urn:x'
}

// cx-core-data#66: iter_host_pull is the kind for a FINITE live source the
// code layer pulls one item at a time (io:line-iter, cx-core-code#102). It is
// an iterator like any other at the node API; like every live walk it has no
// §4.7 wire code — it encodes the reserved 0xFF, which decoders refuse by name.
fn test_iter_host_pull_is_a_live_kind_with_no_wire_code() {
	it := new_iterator(.iter_host_pull, [mk_string('io:line-iter')])
	assert it.is_iterator_node()
	assert it.iterator_node().source_kind == .iter_host_pull
	assert it.iterator_node().source_kind != .iter_unfold
	assert iterator_kind_wire_code(.iter_host_pull) == u8(0xFF)
	assert iterator_kind_of_wire_code(0xFF) == none
}

// cx-core-data#73: an attribute set through the nav API is typed by its value,
// so it emits as the value it is — not a quoted string.
fn test_set_attr_types_the_attribute_by_its_value() {
	mut srv := Element{
		name: 'server'
	}
	srv.set_attr('port', sv_int(9090))
	srv.set_attr('ratio', sv_float(0.5))
	srv.set_attr('on', sv_bool(true))
	srv.set_attr('host', sv_of('h'))
	mut d := Document{}
	d.append(mk_element(srv))
	out := d.to_cx()
	assert out.contains('port=9090'), out
	assert !out.contains("port='9090'"), out
	assert out.contains('ratio=') && !out.contains("ratio='"), out
	assert out.contains('on=true'), out
	assert out.contains('host=h') || out.contains("host='h'"), out
	// replacing a typed attribute's value: an int attribute given a string is
	// a string now; given another int it stays an int
	srv.set_attr('port', sv_int(8080))
	srv.set_attr('ratio', sv_of('half'))
	mut d2 := Document{}
	d2.append(mk_element(srv))
	out2 := d2.to_cx()
	assert out2.contains('port=8080'), out2
	assert out2.contains("ratio='half'") || out2.contains('ratio=half'), out2
	// and the document reads back with the same types
	back := parse(out) or { panic(err) }
	assert back.to_cx() == out
}
