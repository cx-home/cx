module cx

import strings

// ── XML Emitter ───────────────────────────────────────────────────────────────
//
// ── Builder sink (#1242 "Agent B") ────────────────────────────────────────────
// Same shape as emitter_semantic.v: the document is written into ONE
// strings.Builder owned by the public entry points instead of accumulating a
// `[]string` of fragments joined at the end, and the per-element attribute
// string / per-cell / per-row fragments are written straight through. The byte
// sequence is exactly the one the old `out.join('')` produced.
//
// xml_scalar_text, xml_escape_text and xml_escape_attr stay string-returning:
// they are leaf-sized, and the latter two are also called from
// events_writer.v, which owns its own sink.

const xml_sb_cap = 4096

pub fn emit_xml(doc Document) !string {
	xml_emit_check([doc])!
	return emit_xml_impl(doc, false)
}

// emit_xml_lossless renders the lossless XML image (conversions.md §0.2): each
// typed scalar carries its type — a single-scalar element body gets a
// `cx:type="T"` attribute, and a multi-item body emits per-item `<cx:T>`
// carriers (incl. `<cx:string>` so adjacent string items keep their boundary,
// which the idiomatic form collapses). The default (lossy) form is unchanged.
pub fn emit_xml_lossless(doc Document) !string {
	xml_emit_check([doc])!
	return emit_xml_impl(doc, true)
}

fn emit_xml_impl(doc Document, lossless bool) string {
	mut b := strings.new_builder(xml_sb_cap)
	xml_write_doc(doc, lossless, mut b)
	return b.str()
}

// xml_write_doc writes one document's XML image and drops the trailing newline
// run — the builder-side spelling of the old `out.join('').trim_right('\n')`.
fn xml_write_doc(doc Document, lossless bool, mut b strings.Builder) {
	start := b.len
	for n in doc.prolog { emit_xml_node(n, 0, lossless, mut b) }
	if dt := doc.doctype { emit_xml_doctype(dt, lossless, mut b) }
	for n in doc.elements { emit_xml_node(n, 0, lossless, mut b) }
	sb_trim_trailing_nl(mut b, start)
}

pub fn emit_xml_docs(docs []Document) !string {
	xml_emit_check(docs)!
	return emit_xml_docs_impl(docs, false)
}

pub fn emit_xml_docs_lossless(docs []Document) !string {
	xml_emit_check(docs)!
	return emit_xml_docs_impl(docs, true)
}

fn emit_xml_docs_impl(docs []Document, lossless bool) string {
	mut b := strings.new_builder(xml_sb_cap)
	for i, d in docs {
		if i > 0 {
			b.write_string('\n---\n')
		}
		xml_write_doc(d, lossless, mut b)
	}
	return b.str()
}

fn xml_write_indent(depth int, mut b strings.Builder) {
	for _ in 0 .. depth {
		b.write_string('  ')
	}
}

fn emit_xml_node(n Node, depth int, lossless bool, mut b strings.Builder) {
	match n.kind() {
		.invalid          { panic(invalid_node_panic('emit_xml_node')) }
		.element          { emit_xml_element(n.element(), depth, lossless, mut b) }
		// As with JSON: the canonical span is CX text, so the XML
		// serialisation always materialises (#804 leg 2).
		.lazy_record      { emit_xml_element(n.lazy_record().force_or_panic(), depth, lossless, mut b) }
		.native_held      { emit_xml_node(n.force_held(), depth, lossless, mut b) }
		.text_node        { xml_write_escape_text(n.text_node().value, mut b) }
		.scalar_node      { b.write_string(xml_scalar_text(n.scalar_node())) }
		.comment_node     {
			xml_write_indent(depth, mut b)
			b.write_string('<!--')
			b.write_string(n.comment_node().value)
			b.write_string('-->\n')
		}
		.pi_node          { emit_xml_pi(n.pi_node(), depth, mut b) }
		.xml_decl_node    { emit_xml_decl(n.xml_decl_node(), mut b) }
		.cx_directive_node { emit_xml_cx_directive(n.cx_directive_node(), mut b) }
		.entity_ref_node  {
			b.write_u8(`&`)
			b.write_string(n.entity_ref_node().name)
			b.write_u8(`;`)
		}
		.raw_text_node    { emit_xml_raw_text(n.raw_text_node(), mut b) }
		.alias_node       {
			xml_write_indent(depth, mut b)
			b.write_string('<cx:alias name="')
			b.write_string(n.alias_node().name)
			b.write_string('"/>\n')
		}
		// The hole's XML projection is the emitter-internal cx: carrier
		// (L78: the lift is never the identity substrate).
		.hole_node        {
			xml_write_indent(depth, mut b)
			b.write_string('<cx:var name="')
			b.write_string(n.hole_node().name)
			b.write_string('"/>\n')
		}
		.entity_decl_node { emit_xml_entity_decl(n.entity_decl_node(), depth, mut b) }
		.element_decl_node {
			ed := n.element_decl_node()
			xml_write_indent(depth, mut b)
			b.write_string('<!ELEMENT ')
			b.write_string(ed.name)
			b.write_u8(` `)
			b.write_string(ed.contentspec)
			b.write_string('>\n')
		}
		.attlist_decl_node { emit_xml_attlist_decl(n.attlist_decl_node(), depth, mut b) }
		.notation_decl_node { emit_xml_notation_decl(n.notation_decl_node(), depth, mut b) }
		.pe_reference_node {
			xml_write_indent(depth, mut b)
			b.write_u8(`%`)
			b.write_string(n.pe_reference_node().name)
			b.write_string(';\n')
		}
		.doctype_decl     { emit_xml_doctype(n.doctype_decl(), lossless, mut b) }
		.conditional_sect_node { emit_xml_conditional_sect(n.conditional_sect_node(), depth, lossless, mut b) }
		.block_content_node {
			xml_write_indent(depth, mut b)
			b.write_string('<cx:block>')
			for item in n.block_content_node().items { emit_xml_inline_node(item, lossless, mut b) }
			b.write_string('</cx:block>\n')
		}
		.interpolation_node {
			// v3.5: no XML-native equivalent for CX code
			// interpolation; emit as a cx-namespaced PI carrying the
			// expression. Round-trips via xml_parser when re-read.
			xml_write_cx_pi(depth, 'interp', n.interpolation_node().expr, mut b)
		}
		.eval_directive_node {
			emit_xml_eval_directive(n.eval_directive_node(), depth, lossless, mut b)
		}
		.sequence_node { emit_xml_sequence(n.sequence_node(), depth, lossless, mut b) }
		.array_node    { emit_xml_array(n.array_node(), depth, lossless, mut b) }
		.map_node      { emit_xml_map(n.map_node(), depth, lossless, mut b) }
		.iterator_node {
			// materialize to Sequence form at the host
			// (XML) boundary. Renders memo as `<cx:seq>…</cx:seq>`.
			emit_xml_sequence(iterator_to_sequence(n.iterator_node()), depth, lossless, mut b)
		}
		.path_node     {
			// Same PI convention as MatchNode/ModifyNode (grafted
			// I5-s17 W6): no XML-native equivalent for a CXPath value.
			// the terse form (canonical.md §2.12), as emitter_cx writes it
			xml_write_cx_pi(depth, 'path', render_path(*n.path_node()), mut b)
		}
		.match_node    {
			// No XML-native equivalent for the
			// CX `[?match]` value kind; round-trip via a cx-namespaced
			// PI carrying the verbatim source-text snippet. Matches
			// the InterpolationNode convention above.
			src := n.match_node().source or { '' }
			xml_write_cx_pi(depth, 'match', src, mut b)
		}
		.modify_node   {
			// Same PI convention as MatchNode.
			src := n.modify_node().source or { '' }
			xml_write_cx_pi(depth, 'modify', src, mut b)
		}
		.document_node {
			dn := n.document_node()
			// D7 — transparent document carrier: emit prolog, doctype, then
			// element children at this depth (mirrors emit_xml over a Document).
			for c in dn.prolog { emit_xml_node(c, depth, lossless, mut b) }
			if dt := dn.doctype { emit_xml_doctype(dt, lossless, mut b) }
			for c in dn.elements { emit_xml_node(c, depth, lossless, mut b) }
		}
	}
}

// xml_write_cx_pi writes the `<?cx:NAME payload?>` block-lane carrier shared by
// the interpolation / path / match / modify arms.
fn xml_write_cx_pi(depth int, name string, payload string, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_string('<?cx:')
	b.write_string(name)
	b.write_u8(` `)
	xml_write_escape_attr(payload, mut b)
	b.write_string('?>\n')
}

// emit_xml_sequence renders a SequenceNode as `<cx:seq><cx:item>…</cx:item>…</cx:seq>`
// per (the W015 wrapping convention). Sequences emit
// post-flatten per CXDM §1.2.
fn emit_xml_sequence(n SequenceNode, depth int, lossless bool, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	if n.items.len == 0 {
		b.write_string('<cx:seq/>\n')
		return
	}
	b.write_string('<cx:seq>')
	for item in n.items {
		b.write_string('<cx:item>')
		emit_xml_inline_node(item, lossless, mut b)
		b.write_string('</cx:item>')
	}
	b.write_string('</cx:seq>\n')
}

// emit_xml_array renders an ArrayNode as `<cx:arr><cx:item>…</cx:item>…</cx:arr>`.
// Nested arrays preserve structure (ArrayNode children emit recursively).
fn emit_xml_array(n ArrayNode, depth int, lossless bool, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	if n.items.len == 0 {
		b.write_string('<cx:arr/>\n')
		return
	}
	b.write_string('<cx:arr>')
	for item in n.items {
		b.write_string('<cx:item>')
		emit_xml_inline_node(item, lossless, mut b)
		b.write_string('</cx:item>')
	}
	b.write_string('</cx:arr>\n')
}

// emit_xml_map renders a MapNode as `<cx:map><cx:entry cx:key="…">…</cx:entry>…</cx:map>` (conversions.md §2.1).
// Non-string keys carry a cx:key-type attribute alongside cx:key for round-trip.
fn emit_xml_map(n MapNode, depth int, lossless bool, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	if n.len() == 0 {
		b.write_string('<cx:map/>\n')
		return
	}
	b.write_string('<cx:map>')
	for entry in n.entries() {
		xml_write_map_entry(entry, lossless, mut b)
	}
	b.write_string('</cx:map>\n')
}

// xml_write_map_entry writes one `<cx:entry …>` — shared by the block-lane
// emit_xml_map and the inline emit_xml_map_inline, whose spelling is identical.
fn xml_write_map_entry(entry MapEntry, lossless bool, mut b strings.Builder) {
	b.write_string('<cx:entry cx:key="')
	xml_write_escape_attr(scalar_value_str(entry.key_value), mut b)
	b.write_u8(`"`)
	if entry.key_type != .string_type {
		b.write_string(' cx:key-type="')
		b.write_string(entry.key_kind())
		b.write_u8(`"`)
	}
	// RULED: MSS-4 (#917): a declaration-only entry carries its kind as
	// cx:decl-kind and NO value content — value ABSENT, never null.
	if entry.decl_kind() != '' {
		b.write_string(' cx:decl-kind="')
		xml_write_escape_attr(entry.decl_kind(), mut b)
		b.write_string('"/>')
		return
	}
	b.write_u8(`>`)
	emit_xml_inline_node(entry.value, lossless, mut b)
	b.write_string('</cx:entry>')
}

fn emit_xml_eval_directive(n EvalDirectiveNode, depth int, lossless bool, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_string('<cx:eval name="')
	b.write_string(n.name)
	b.write_u8(`"`)
	for a in n.attrs {
		b.write_u8(` `)
		b.write_string(a.name)
		b.write_string('="')
		xml_write_escape_attr(a.str_value(), mut b)
		b.write_u8(`"`)
	}
	if n.items.len == 0 {
		b.write_string('/>\n')
		return
	}
	b.write_u8(`>`)
	for item in n.items { emit_xml_inline_node(item, lossless, mut b) }
	b.write_string('</cx:eval>\n')
}

// xml_attr_types_sidecar builds the space-separated `name=type` map for
// the reserved `cx:attr-types` attribute (D3), in source order. It lists
// exactly the attributes whose CX type the XML→CX auto-typer would NOT
// reconstruct from the image alone (RULED: SIDEC-1, #1585): `name=<type>`
// when the image re-types to some OTHER type on import (`count="7"` as a u16,
// `a="100"` as a decimal, `code="true"` as a string, `z="ok"` as an atom) —
// never when it re-types to its own (`1.50` as a decimal, `5m` as a
// duration, `007` as a string). Returns none when the list is empty (so the
// sidecar attribute is absent when unneeded).
fn xml_attr_types_sidecar(attrs []Attribute) ?string {
	mut sb := strings.new_builder(64)
	for a in attrs {
		if a.is_ref {
			// #1109: a reference attribute (`assigned=@u-1`) emits its bare id
			// and records `name=ref` in the sidecar. Before this it recorded
			// NOTHING, and import recovered the reference by guessing — any
			// attribute whose value collided with any declared xml:id was
			// promoted, so a SKU or hex token that happened to match became a
			// typed reference. The `ref` pseudo-type is not new: it is exactly
			// what the JSON/YAML lossless envelope already writes, and
			// conversions.md §2.2.1 names `$attr-types` "the JSON image of
			// XML's cx:attr-types" carrying "typed / ref attributes". The XML
			// side simply never wrote its half.
			xml_sidecar_pair(mut sb, a.name, 'ref')
			continue
		}
		// RULED: SIDEC-1 (L147 = (a), #1585) — ONE rule for every type: an
		// entry is written exactly when the image would NOT re-type to the
		// attribute's own type under the import's auto-typer
		// (`apply_xml_attr_types`: `try_autotype`, an atom result left a
		// string). A per-type list could never be right for decimal — `1.50`
		// re-reads as a decimal and needs no entry, `100` re-reads as an int
		// and does — and it over-listed `duration` and a string like `007`.
		// A default-string attribute is the `string` case.
		val := a.str_value()
		dt := a.data_type() or { 'string' }
		if xml_attr_import_type(val) != dt {
			xml_sidecar_pair(mut sb, a.name, dt)
		}
	}
	if sb.len == 0 {
		return none
	}
	return sb.str()
}

// xml_attr_import_type names the type an attribute image re-reads as when the
// XML import auto-types it with no sidecar entry — the same decision
// `apply_xml_attr_types` makes: `try_autotype`'s type, except that an atom
// image is left a string there (an XML value carries no `:` sigil).
fn xml_attr_import_type(image string) string {
	if sc := try_autotype(image) {
		if sc.data_type != .atom_type {
			return scalar_type_name(sc.data_type)
		}
	}
	return 'string'
}

fn xml_sidecar_pair(mut sb strings.Builder, name string, type_name string) {
	if sb.len > 0 {
		sb.write_u8(` `)
	}
	sb.write_string(name)
	sb.write_u8(`=`)
	sb.write_string(type_name)
}

fn emit_xml_element(e Element, depth int, lossless bool, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_u8(`<`)
	b.write_string(e.name)
	xml_write_element_attrs(e, mut b)

	// `[table]` block (#413, conversions.md §2.1): the table payload lives in
	// the pooled `table` field, NOT in `items`, so the generic body walk below
	// would emit an empty element and silently drop every row. Emit the
	// declared columns as the reserved `cx:cols` sidecar and each row as a
	// reserved `<cx:row>` of `<cx:cell>` children (both modes — the rows are
	// data, not a lossless-only nicety). Inverse: xml_parser's cx:type="table"
	// + cx:cols reconstruction.
	if td := e.table_opt() {
		emit_xml_table_element(e.name, td, depth, mut b)
		return
	}

	if e.items.len == 0 {
		b.write_string('/>\n')
		return
	}

	is_array := if dt := e.data_type() { dt.ends_with('[]') } else { false }
	if is_array {
		b.write_u8(`>`)
		for item in e.items {
			if item.is_scalar_node() {
				b.write_string('<cx:item>')
				b.write_string(xml_scalar_text(item.scalar_node()))
				b.write_string('</cx:item>')
			}
		}
		xml_write_close_tag(e.name, mut b)
		return
	}

	// TYPED LIST / MIXED CONTENT (@CHOICE-1 §9-one-layer): a multi-item body that
	// carries a typed (non-string) scalar is a discrete typed list — NOT a `T[]`
	// array (no element cx:type) and NOT prose. Each typed scalar serializes to a
	// per-item `<cx:TYPE>value</cx:TYPE>` carrier (ruling a, 2026-06-05); string
	// scalars / text render bare, child elements nest. This is the lossless,
	// bijective form (distinct from the `<cx:item>` array shape above) and matches
	// the formal-witness canonical XML. xml_parser decodes `<cx:T>` back to items.
	// LOSSLESS routes typed-scalar bodies through the per-item `<cx:T>` carrier
	// path so the XML→CX round-trip is faithful (conversions.md §0.2):
	//   - a sole non-string scalar → its `<cx:T>` carrier (`[x 1]` →
	//     `<x><cx:int>1</cx:int></x>` → `[x 1]`; a sole string stays bare since it
	//     re-infers), and
	//   - a multi-value body (every item a leaf scalar / text) → per-item
	//     carriers incl. `<cx:string>`, so adjacent string items keep their
	//     boundary instead of the idiomatic collapse to `ab`.
	// The default (lossy) form is unchanged.
	all_leaf_values := e.items.all(it.is_scalar_node() || it.is_text_node())
	has_nonstring_scalar := e.items.any(it.is_scalar_node() && it.scalar_node().data_type != .string_type)
	lossless_sole_scalar := lossless && e.items.len == 1 && has_nonstring_scalar
	is_typed_list := (e.items.len >= 2 && (has_nonstring_scalar || (lossless && all_leaf_values)))
		|| lossless_sole_scalar
	if is_typed_list {
		b.write_u8(`>`)
		for item in e.items {
			emit_xml_cx_typed_item(item, lossless, mut b)
		}
		xml_write_close_tag(e.name, mut b)
		return
	}

	has_child_elements := e.items.any(it.is_element())
	has_text := e.items.any(it.is_text_node() || it.is_scalar_node() || it.is_entity_ref_node()
		|| it.is_raw_text_node())
	// #1122 (RULED: TF-4): an element that declares `xml:space="preserve"`
	// emits INLINE. The block lane pretty-prints — it inserts a newline and an
	// indent between children — and inserting whitespace into a subtree the
	// document just declared whitespace-significant would MANUFACTURE content.
	// "Honored in all lanes" has to mean the emitter too, or a preserve-parsed
	// document comes back with whitespace it never had.
	is_inline := !has_child_elements || has_text || xml_declares_preserve(e)

	if is_inline {
		b.write_u8(`>`)
		// A bare body run around an ENTITY REF was whitespace-SEPARATED in
		// the CX source, and losing that separator fused words —
		// '[note Cheese &amp; Pepper]' emitted 'Cheese&amp;Pepper' (#878,
		// ENT-1 rider). Insert one space at an EntityRef boundary — and
		// ONLY there: adjacent quoted strings keep the documented collapse
		// idiom ('[x "a" "b"]' → 'ab'), and only when neither side already
		// carries the boundary whitespace, so data-lane TextNodes (which
		// preserve their spaces: 'Cheese ' + &amp; + ' Pepper') never
		// double up. Element boundaries stay untouched.
		//
		// #1242 "Agent B": the item's rendering used to be built in its own
		// `[]string` so the leading / trailing byte could be inspected. It is
		// now written straight into the shared builder and inspected in place;
		// the rare boundary case that needs a space PREPENDED cuts the piece
		// back out (cut_to) and rewrites it after the space, which is the only
		// path that still materialises anything.
		mut prev_texty := false
		mut prev_entity := false
		mut prev_trail_ws := false
		for item in e.items {
			texty := item.is_text_node() || item.is_scalar_node() || item.is_entity_ref_node()
			entity := item.is_entity_ref_node()
			start := b.len
			emit_xml_inline_node(item, lossless, mut b)
			if b.len > start {
				starts_ws := xml_is_space_byte(b.byte_at(start))
				if texty && prev_texty && (entity || prev_entity) && !prev_trail_ws
					&& !starts_ws {
					piece := b.cut_to(start)
					b.write_u8(` `)
					b.write_string(piece)
				}
				prev_trail_ws = xml_is_space_byte(b.byte_at(b.len - 1))
			}
			prev_texty = texty
			prev_entity = entity
		}
		xml_write_close_tag(e.name, mut b)
	} else {
		b.write_string('>\n')
		for item in e.items { emit_xml_node(item, depth + 1, lossless, mut b) }
		xml_write_indent(depth, mut b)
		xml_write_close_tag(e.name, mut b)
	}
}

@[inline]
fn xml_is_space_byte(c u8) bool {
	return c == ` ` || c == `\n` || c == `\t`
}

fn xml_write_close_tag(name string, mut b strings.Builder) {
	b.write_string('</')
	b.write_string(name)
	b.write_string('>\n')
}

// xml_write_element_attrs writes the element's whole attribute run — the head
// meta (`cx:anchor` … `cx:type`), the source attributes, and the D3
// `cx:attr-types` sidecar — directly into the sink, in the order the old
// `attr_str` accumulator concatenated them.
fn xml_write_element_attrs(e Element, mut b strings.Builder) {
	if a := e.anchor() {
		b.write_string(' cx:anchor="')
		b.write_string(a)
		b.write_u8(`"`)
	}
	if m := e.merge() {
		b.write_string(' cx:merge="')
		b.write_string(m)
		b.write_u8(`"`)
	}
	// v3.4: #id round-trips as xml:id (XML built-in URI ns).
	if id := e.id() {
		b.write_string(' xml:id="')
		xml_write_escape_attr(id, mut b)
		b.write_u8(`"`)
	}
	// GG7: body-position `[ref @id]`
	// form round-trips as a `cx:body-ref` attribute carrying the target
	// id. XML import (xml_parser.v) recognises the inverse shape and
	// reconstructs Element.body_ref.
	if br := e.body_ref() {
		b.write_string(' cx:body-ref="')
		xml_write_escape_attr(br, mut b)
		b.write_u8(`"`)
	}
	if dt := e.data_type() {
		b.write_string(' cx:type="')
		b.write_string(dt)
		b.write_u8(`"`)
	}
	for a in e.attrs {
		// v3.4: xmlns / xmlns:foo declarations round-trip
		// verbatim. Names retain source form (the legacy `ns:foo`
		// translation is no longer applied; CX source uses xmlns:
		// directly).
		// v3.4: is_ref attrs emit as name="<id>" (no @);
		// XML semantics defer reference disambiguation to xs:IDREF
		// schema validation, which CX doesn't carry in-band.
		b.write_u8(` `)
		b.write_string(a.name)
		b.write_string('="')
		xml_write_escape_attr(a.str_value(), mut b)
		b.write_u8(`"`)
	}
	// D3: attributes whose CX type the XML→CX auto-typer would not recover
	// from the image are listed in a reserved `cx:attr-types` sidecar so the
	// round-trip is lossless — one rule for every type (RULED: SIDEC-1).
	if at := xml_attr_types_sidecar(e.attrs) {
		b.write_string(' cx:attr-types="')
		xml_write_escape_attr(at, mut b)
		b.write_u8(`"`)
	}
}

// emit_xml_table_element renders a `[table]`-block element (#413,
// conversions.md §2.1). The caller has already written `<name` and the head
// attributes; this writes the reserved `cx:cols` sidecar and the row body.
// `cx:cols` is space-separated `name::type` tokens, exactly the canonical CX
// header text (untyped columns are the bare name). Each row is a reserved
// `<cx:row>` whose cells are `<cx:cell>` children in column order:
//   • a scalar cell whose bare text re-imports (per its column's declared
//     type) to the same value renders as escaped text;
//   • a scalar cell the column-driven recovery would MIS-type (a string
//     cell under a non-string column, the string 'null', whitespace-only
//     strings, a variant that disagrees with the declared column) gets a
//     `<cx:TYPE>` carrier — the same convention as typed-list items;
//   • a null cell is `<cx:null/>` (distinct from the empty string `<cx:cell/>`);
//   • collection cells reuse the cx:arr / cx:map / cx:seq carriers.
// A header-only table (zero rows) self-closes.
fn emit_xml_table_element(name string, td TableData, depth int, mut b strings.Builder) {
	b.write_string(' cx:cols="')
	// xml_escape_attr is a per-character replace chain, so escaping each
	// header token and writing the separators between them is the same byte
	// sequence as escaping the joined header.
	for i, col in td.cols {
		if i > 0 {
			b.write_u8(` `)
		}
		xml_write_escape_attr(col.name, mut b)
		if col.type_name != '' {
			b.write_string('::')
			xml_write_escape_attr(col.type_name, mut b)
		}
	}
	if td.rows.len == 0 {
		b.write_string('"/>\n')
		return
	}
	b.write_string('">\n')
	for row in td.rows {
		xml_write_indent(depth + 1, mut b)
		b.write_string('<cx:row>')
		for i, cell in row {
			ct := if i < td.cols.len { td.cols[i].type_name } else { '' }
			xml_write_table_cell(cell, ct, mut b)
		}
		b.write_string('</cx:row>\n')
	}
	xml_write_indent(depth, mut b)
	xml_write_close_tag(name, mut b)
}

// xml_write_table_cell renders one table cell (see emit_xml_table_element). The
// bare-text form is used only when xml_recover_bare_cell — the exact decode
// the XML import applies — would reproduce the value; otherwise the cell
// carries an explicit `<cx:TYPE>` wrapper so the round-trip stays faithful.
fn xml_write_table_cell(v TableCellValue, col_type string, mut b strings.Builder) {
	match v {
		NullValue { b.write_string('<cx:cell><cx:null/></cx:cell>') }
		ArrayNode {
			b.write_string('<cx:cell>')
			emit_xml_array_inline(v, true, mut b)
			b.write_string('</cx:cell>')
		}
		MapNode {
			b.write_string('<cx:cell>')
			emit_xml_map_inline(v, true, mut b)
			b.write_string('</cx:cell>')
		}
		SequenceNode {
			b.write_string('<cx:cell>')
			emit_xml_sequence_inline(v, true, mut b)
			b.write_string('</cx:cell>')
		}
		i64    { xml_write_scalar_cell(v, v.str(), 'int', col_type, mut b) }
		f64    { xml_write_scalar_cell(v, format_float(v), 'float', col_type, mut b) }
		bool   { xml_write_scalar_cell(v, if v { 'true' } else { 'false' }, 'bool', col_type, mut b) }
		string {
			if v.len == 0 {
				// The empty string round-trips as the empty cell (only a
				// string cell can be empty; the import maps <cx:cell/> to '').
				b.write_string('<cx:cell/>')
			} else {
				xml_write_scalar_cell(v, v, 'string', col_type, mut b)
			}
		}
	}
}

// xml_write_scalar_cell renders a scalar cell: bare escaped text when the
// import-side probe reproduces the value, else the `<cx:TYPE>` carrier.
fn xml_write_scalar_cell(v TableCellValue, text string, type_name string, col_type string, mut b strings.Builder) {
	if xml_bare_cell_roundtrips(v, text, col_type) {
		b.write_string('<cx:cell>')
		xml_write_escape_text(text, mut b)
		b.write_string('</cx:cell>')
		return
	}
	b.write_string('<cx:cell><cx:')
	b.write_string(type_name)
	b.write_u8(`>`)
	xml_write_escape_text(text, mut b)
	b.write_string('</cx:')
	b.write_string(type_name)
	b.write_string('></cx:cell>')
}

// xml_bare_cell_roundtrips probes the import-side decode: bare text is only
// safe when xml_recover_bare_cell(text, col_type) returns the same scalar.
fn xml_bare_cell_roundtrips(v TableCellValue, text string, col_type string) bool {
	// Whitespace-only text is dropped by the XML content walk — never bare.
	if text.trim_space().len == 0 {
		return false
	}
	recovered := xml_recover_bare_cell(text, col_type) or { return false }
	return match v {
		i64       { recovered is i64 && (recovered as i64) == v }
		f64       { recovered is f64 && (recovered as f64) == v }
		bool      { recovered is bool && (recovered as bool) == v }
		string    { recovered is string && (recovered as string) == v }
		NullValue { recovered is NullValue }
		else      { false }
	}
}

// emit_xml_cx_typed_item renders one item of a typed-list / mixed-content body
// (@CHOICE-1). A non-string scalar serializes to its `<cx:TYPE>` carrier (atom
// and null get the dedicated `<cx:atom>` / `<cx:null/>` forms); a string scalar
// and a TextNode render bare; everything else (child elements, entities, raw,
// nested collections) falls through to the standard inline render. Inverse:
// xml_parser's `<cx:T>` decode in parse_xml_element.
fn emit_xml_cx_typed_item(n Node, lossless bool, mut b strings.Builder) {
	if n.is_scalar_node() {
		s := n.scalar_node()
		match s.data_type {
			.string_type {
				// LOSSLESS: wrap in a `<cx:string>` carrier so an adjacent string
				// item keeps its boundary; idiomatic form renders bare (collapses).
				if lossless {
					b.write_string('<cx:string>')
					xml_write_escape_text(s.value.string_value(), mut b)
					b.write_string('</cx:string>')
				} else {
					xml_write_escape_text(s.value.string_value(), mut b)
				}
			}
			.atom_type {
				b.write_string('<cx:atom>')
				xml_write_escape_text(s.value.string_value(), mut b)
				b.write_string('</cx:atom>')
			}
			.null_type {
				b.write_string('<cx:null/>')
			}
			else {
				xml_write_typed_carrier(scalar_type_name(s.data_type), xml_scalar_text(s), mut b)
			}
		}
		return
	}
	if n.is_text_node() {
		// A bare TextNode item (e.g. from a quoted-string body run) carries the
		// same boundary risk as a string scalar — give it a `<cx:string>` carrier
		// in lossless mode; bare otherwise.
		if lossless {
			b.write_string('<cx:string>')
			xml_write_escape_text(n.text_node().value, mut b)
			b.write_string('</cx:string>')
		} else {
			xml_write_escape_text(n.text_node().value, mut b)
		}
		return
	}
	emit_xml_inline_node(n, lossless, mut b)
}

// xml_write_typed_carrier writes `<cx:T>body</cx:T>` — body verbatim (it is
// already the XML image of a typed scalar).
fn xml_write_typed_carrier(type_name string, body string, mut b strings.Builder) {
	b.write_string('<cx:')
	b.write_string(type_name)
	b.write_u8(`>`)
	b.write_string(body)
	b.write_string('</cx:')
	b.write_string(type_name)
	b.write_u8(`>`)
}

fn emit_xml_inline_node(n Node, lossless bool, mut b strings.Builder) {
	match n.kind() {
		.text_node    { xml_write_escape_text(n.text_node().value, mut b) }
		.scalar_node  {
			s := n.scalar_node()
			// Duration/period scalars need the `<cx:T>` carrier even as a sole
			// body child: their XML image is ISO 8601 (`PT1H30M`), which the
			// XML→CX auto-typer can NOT recognize without the type tag (the
			// formal `infer` rule — these types never infer). String / numeric
			// scalars keep their bare lexical body (re-inferred on read).
			if s.data_type == .duration_type || s.data_type == .period_type {
				xml_write_typed_carrier(scalar_type_name(s.data_type), xml_scalar_text(s), mut b)
			} else {
				b.write_string(xml_scalar_text(s))
			}
		}
		.entity_ref_node {
			b.write_u8(`&`)
			b.write_string(n.entity_ref_node().name)
			b.write_u8(`;`)
		}
		.raw_text_node   { emit_xml_raw_text(n.raw_text_node(), mut b) }
		.element       {
			start := b.len
			emit_xml_element(n.element(), 0, lossless, mut b)
			sb_trim_trailing_nl(mut b, start)
		}
		.block_content_node {
			b.write_string('<cx:block>')
			for item in n.block_content_node().items { emit_xml_inline_node(item, lossless, mut b) }
			b.write_string('</cx:block>')
		}
		// #1108 (audit F7): these three arms were the `else {}` below — a
		// comment or PI beside a text run, a CDATA section or an entity
		// reference vanished, while the SAME node beside element siblings
		// (the block lane, emit_xml_node) round-tripped. conversions.md §2.1
		// is unqualified: "Comments, PIs, XMLDecl … These are all preserved."
		// Emitted inline (no indent, no trailing newline) because that is
		// what the position is; the block lane's spelling is otherwise
		// identical.
		.comment_node   {
			b.write_string('<!--')
			b.write_string(n.comment_node().value)
			b.write_string('-->')
		}
		.pi_node        {
			pi := n.pi_node()
			data := pi.data or { '' }
			b.write_string('<?')
			b.write_string(pi.target)
			if data.len > 0 {
				b.write_u8(` `)
				b.write_string(data)
			}
			b.write_string('?>')
		}
		.cx_directive_node {
			b.write_string('<?cx')
			xml_write_directive_attrs(n.cx_directive_node().attrs, mut b)
			b.write_string('?>')
		}
		.sequence_node { emit_xml_sequence_inline(n.sequence_node(), lossless, mut b) }
		.array_node    { emit_xml_array_inline(n.array_node(), lossless, mut b) }
		.map_node      { emit_xml_map_inline(n.map_node(), lossless, mut b) }
		.iterator_node { emit_xml_sequence_inline(iterator_to_sequence(n.iterator_node()), lossless, mut b) }
		else {}
	}
}

// emit_xml_sequence_inline / _array_inline / _map_inline are the
// no-indent, no-trailing-newline variants used when a collection
// marker appears nested inside a named element body. Without these
// the inline dispatch dropped the node entirely (the `else {}` arm),
// which the programs XML renderer worked around by hoisting every
// collection to the document root. Surfaced by Phase 3.11 follow-up.
fn emit_xml_sequence_inline(n SequenceNode, lossless bool, mut b strings.Builder) {
	if n.items.len == 0 {
		b.write_string('<cx:seq/>')
		return
	}
	b.write_string('<cx:seq>')
	for item in n.items {
		b.write_string('<cx:item>')
		emit_xml_inline_node(item, lossless, mut b)
		b.write_string('</cx:item>')
	}
	b.write_string('</cx:seq>')
}

fn emit_xml_array_inline(n ArrayNode, lossless bool, mut b strings.Builder) {
	if n.items.len == 0 {
		b.write_string('<cx:arr/>')
		return
	}
	b.write_string('<cx:arr>')
	for item in n.items {
		b.write_string('<cx:item>')
		emit_xml_inline_node(item, lossless, mut b)
		b.write_string('</cx:item>')
	}
	b.write_string('</cx:arr>')
}

fn emit_xml_map_inline(n MapNode, lossless bool, mut b strings.Builder) {
	if n.len() == 0 {
		b.write_string('<cx:map/>')
		return
	}
	b.write_string('<cx:map>')
	for entry in n.entries() {
		// RULED: MSS-4 (#917): declaration-only entry — cx:decl-kind, no
		// value content (value ABSENT, never null).
		xml_write_map_entry(entry, lossless, mut b)
	}
	b.write_string('</cx:map>')
}

fn emit_xml_raw_text(r RawTextNode, mut b strings.Builder) {
	// CDATA split rule: ]]> → ]]><![CDATA[>
	b.write_string('<![CDATA[')
	b.write_string(r.value.replace(']]>', ']]><![CDATA[>'))
	b.write_string(']]>')
}

// xml_scalar_text is a scalar's XML image AS CHARACTER DATA — every caller
// writes it into element content (a bare body, a mixed-content run, a
// `cx:item` / `cx:entry` / `<cx:T>` carrier), so a string's text is escaped
// exactly as a TextNode's is (conversions.md "Text and scalar content";
// cx-core-code#40: `[r 'a < b']` emitted `<r>a < b</r>`, which does not
// re-parse, and a string carrying `<script>` emitted a live element).
// Attribute values never come through here: they take xml_write_escape_attr.
fn xml_scalar_text(s ScalarNode) string {
	// Temporal spans render their ISO 8601 image in XML ([L25]/[L26]); the CX
	// source form (`1h30m`) stays in the value. A malformed span falls back to
	// the verbatim text (defensive — recognition already validated it).
	if s.data_type == .duration_type {
		if s.value.is_string() {
			return xml_escape_text(duration_cx_to_iso(s.value.string_value()) or {
				s.value.string_value()
			})
		}
	}
	if s.data_type == .period_type {
		if s.value.is_string() {
			return xml_escape_text(period_cx_to_iso(s.value.string_value()) or {
				s.value.string_value()
			})
		}
	}
	return match s.value.kind() {
		.int_kind    { s.value.int_value().str() }
		.float_kind  { format_float(s.value.float_value()) }
		.bool_kind   { if s.value.bool_value() { 'true' } else { 'false' } }
		.null_kind   { 'null' }
		.string_kind { xml_escape_text(s.value.string_value()) }
	}
}

fn xml_escape_text(s string) string {
	return s.replace('&', '&amp;').replace('<', '&lt;').replace('>', '&gt;')
}

// xml_write_escape_text is the single-pass sink form of xml_escape_text. The
// chained `.replace` calls above are order-independent here — none of the
// replacements introduces a `&`, `<` or `>` that a later pass would rewrite —
// so writing the per-byte mapping produces the identical byte sequence without
// the two intermediate strings.
fn xml_write_escape_text(s string, mut b strings.Builder) {
	mut run := 0
	for i := 0; i < s.len; i++ {
		esc := match s[i] {
			`&` { '&amp;' }
			`<` { '&lt;' }
			`>` { '&gt;' }
			else { '' }
		}
		if esc.len == 0 {
			run++
			continue
		}
		if run > 0 {
			b.write_string(s[i - run..i])
			run = 0
		}
		b.write_string(esc)
	}
	if run > 0 {
		b.write_string(s[s.len - run..])
	}
}

fn xml_escape_attr(s string) string {
	// TAB/LF/CR emit as character references (#1107): a literal one would be
	// normalized to a SPACE on re-import (XML 1.0 §3.3.3), so the char-ref
	// spelling is what keeps attribute values round-trip-faithful — the same
	// choice C14N makes.
	return s.replace('&', '&amp;').replace('<', '&lt;').replace('"', '&quot;').replace('\t',
		'&#9;').replace('\n', '&#10;').replace('\r', '&#13;')
}

// xml_write_escape_attr is the single-pass sink form of xml_escape_attr — see
// xml_write_escape_text for why the chained replaces collapse to one pass
// (`&amp;`, `&lt;`, `&quot;`, `&#9;`, `&#10;`, `&#13;` contain none of the six
// bytes a later pass looks for).
fn xml_write_escape_attr(s string, mut b strings.Builder) {
	mut run := 0
	for i := 0; i < s.len; i++ {
		esc := match s[i] {
			`&`  { '&amp;' }
			`<`  { '&lt;' }
			`"`  { '&quot;' }
			`\t` { '&#9;' }
			`\n` { '&#10;' }
			`\r` { '&#13;' }
			else { '' }
		}
		if esc.len == 0 {
			run++
			continue
		}
		if run > 0 {
			b.write_string(s[i - run..i])
			run = 0
		}
		b.write_string(esc)
	}
	if run > 0 {
		b.write_string(s[s.len - run..])
	}
}

fn emit_xml_pi(p PINode, depth int, mut b strings.Builder) {
	data := p.data or { '' }
	xml_write_indent(depth, mut b)
	b.write_string('<?')
	b.write_string(p.target)
	if data.len > 0 {
		b.write_u8(` `)
		b.write_string(data)
	}
	b.write_string('?>\n')
}

fn emit_xml_decl(x XMLDeclNode, mut b strings.Builder) {
	b.write_string('<?xml version="')
	b.write_string(x.version)
	b.write_u8(`"`)
	if enc := x.encoding {
		b.write_string(' encoding="')
		b.write_string(enc)
		b.write_u8(`"`)
	}
	if sa := x.standalone {
		b.write_string(' standalone="')
		b.write_string(sa)
		b.write_u8(`"`)
	}
	b.write_string('?>\n')
}

fn emit_xml_cx_directive(cx2 CXDirectiveNode, mut b strings.Builder) {
	b.write_string('<?cx')
	xml_write_directive_attrs(cx2.attrs, mut b)
	b.write_string('?>\n')
}

fn xml_write_directive_attrs(attrs []Attribute, mut b strings.Builder) {
	for a in attrs {
		b.write_u8(` `)
		b.write_string(a.name)
		b.write_string('="')
		xml_write_escape_attr(a.str_value(), mut b)
		b.write_u8(`"`)
	}
}

fn emit_xml_doctype(d DoctypeDecl, lossless bool, mut b strings.Builder) {
	b.write_string('<!DOCTYPE ')
	b.write_string(d.name)
	if ext := d.external_id {
		if pub_id := ext.public {
			b.write_string(' PUBLIC "')
			b.write_string(pub_id)
			b.write_u8(`"`)
			if sys := ext.system {
				b.write_string(' "')
				b.write_string(sys)
				b.write_u8(`"`)
			}
		} else if sys := ext.system {
			b.write_string(' SYSTEM "')
			b.write_string(sys)
			b.write_u8(`"`)
		}
	}
	if d.int_subset.len == 0 {
		b.write_string('>\n')
	} else {
		b.write_string(' [\n')
		for n in d.int_subset { emit_xml_node(n, 1, lossless, mut b) }
		b.write_string(']>\n')
	}
}

fn emit_xml_entity_decl(e EntityDeclNode, depth int, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_string('<!ENTITY ')
	if e.kind == .pe {
		b.write_string('% ')
	}
	b.write_string(e.name)
	b.write_u8(` `)
	match e.def {
		string {
			b.write_u8(`"`)
			b.write_string(e.def as string)
			b.write_u8(`"`)
		}
		ExternalEntityDef {
			ext := e.def as ExternalEntityDef
			if pub_id := ext.external_id.public {
				sys := ext.external_id.system or { '' }
				b.write_string('PUBLIC "')
				b.write_string(pub_id)
				b.write_string('" "')
				b.write_string(sys)
				b.write_u8(`"`)
			} else {
				sys := ext.external_id.system or { '' }
				b.write_string('SYSTEM "')
				b.write_string(sys)
				b.write_u8(`"`)
			}
			if ndata := ext.ndata {
				b.write_string(' NDATA "')
				b.write_string(ndata)
				b.write_u8(`"`)
			}
		}
	}
	b.write_string('>\n')
}

fn emit_xml_attlist_decl(a AttlistDeclNode, depth int, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_string('<!ATTLIST ')
	b.write_string(a.name)
	for d in a.defs {
		b.write_u8(` `)
		b.write_string(d.name)
		b.write_u8(` `)
		b.write_string(d.att_type)
		b.write_u8(` `)
		b.write_string(d.default)
	}
	b.write_string('>\n')
}

fn emit_xml_notation_decl(n NotationDeclNode, depth int, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_string('<!NOTATION ')
	b.write_string(n.name)
	if pub_id := n.public_id {
		b.write_string(' PUBLIC "')
		b.write_string(pub_id)
		b.write_u8(`"`)
		if sys := n.system_id {
			b.write_string(' "')
			b.write_string(sys)
			b.write_u8(`"`)
		}
	} else if sys := n.system_id {
		b.write_string(' SYSTEM "')
		b.write_string(sys)
		b.write_u8(`"`)
	}
	b.write_string('>\n')
}

fn emit_xml_conditional_sect(c ConditionalSectNode, depth int, lossless bool, mut b strings.Builder) {
	xml_write_indent(depth, mut b)
	b.write_string('<![')
	b.write_string(if c.kind == .include { 'INCLUDE' } else { 'IGNORE' })
	b.write_string('[\n')
	for n in c.subset { emit_xml_node(n, depth + 1, lossless, mut b) }
	xml_write_indent(depth, mut b)
	b.write_string(']]>\n')
}

// xml_declares_preserve reports whether the element carries
// `xml:space="preserve"` (XML 1.0 §2.10). Only the element's OWN attribute is
// read: inheritance is the parser's job, and by the time an emitter sees a
// subtree whose ancestor declared preservation, the preserved runs are already
// TextNodes in the tree — which is what makes those elements take the inline
// lane on their own account (#1122).
fn xml_declares_preserve(e Element) bool {
	for a in e.attrs {
		if a.name == 'xml:space' {
			return a.str_value() == 'preserve'
		}
	}
	return false
}

// ── What XML 1.0 cannot carry (cx-core-data#35; RULED: STREAM-1) ─────────────
//
// XML 1.0 §2.5 forbids `--` inside a comment (and a comment ending in `-`,
// which would write `--->`), and §2.6 ends a processing instruction at the
// first `?>`. Neither construct has an escape, so a CommentNode or a PINode
// carrying such text has no XML image: written as is, its text CLOSES the
// construct and the rest is live markup (`x--><s/><!--` emitted a real
// `<s/>` element). The emitter refuses the whole document instead, naming the
// node — conversions.md "Comments, PIs, XMLDecl" (xml.cxd 046, 047).

// xml_emit_check refuses the first comment or PI in `docs` that XML cannot
// carry, with the refusal sentence; it answers nothing for a document XML can
// write.
fn xml_emit_check(docs []Document) ! {
	for d in docs {
		for n in d.prolog {
			xml_node_check(n)!
		}
		for n in d.elements {
			xml_node_check(n)!
		}
	}
}

fn xml_node_check(n Node) ! {
	match n.kind() {
		.comment_node {
			if msg := xml_comment_refusal(n.comment_node().value) {
				return error(msg)
			}
		}
		.pi_node {
			p := n.pi_node()
			if msg := xml_pi_refusal(p.target, p.data or { '' }) {
				return error(msg)
			}
		}
		.element {
			for it in n.element().items {
				xml_node_check(it)!
			}
		}
		.sequence_node {
			for it in n.sequence_node().items {
				xml_node_check(it)!
			}
		}
		.array_node {
			for it in n.array_node().items {
				xml_node_check(it)!
			}
		}
		.map_node {
			for e in n.map_node().entries() {
				xml_node_check(e.value)!
			}
		}
		else {}
	}
}

// xml_comment_refusal is the refusal for a comment text XML cannot carry.
fn xml_comment_refusal(v string) ?string {
	if v.contains('--') || v.ends_with('-') {
		return 'xml emit: a comment whose text holds `--` or ends in `-` has no XML image — XML 1.0 admits no escape inside a comment, so the text would close it (comment text: ${xml_refusal_excerpt(v)}) (cx-err:CXER0100)'
	}
	return none
}

// xml_pi_refusal is the refusal for a PI data XML cannot carry.
fn xml_pi_refusal(target string, d string) ?string {
	if d.contains('?>') {
		return 'xml emit: a processing instruction whose data holds `?>` has no XML image — XML 1.0 ends the PI at the first `?>` (PI target `${target}`, data: ${xml_refusal_excerpt(d)}) (cx-err:CXER0100)'
	}
	return none
}

// xml_refusal_excerpt quotes at most 40 characters of the offending text.
fn xml_refusal_excerpt(s string) string {
	r := s.runes()
	if r.len <= 40 {
		return '`${s}`'
	}
	return '`${r[..40].string()}…`'
}
