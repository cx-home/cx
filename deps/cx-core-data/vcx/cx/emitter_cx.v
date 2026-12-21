module cx

import strconv
import strings

// ── CX Emitter ────────────────────────────────────────────────────────────────
//
// ── Builder sink (#1242 "Agent B") ────────────────────────────────────────────
// The canonical CX text emitter writes into ONE strings.Builder owned by the
// public entry points, exactly as emitter_semantic.v does for JSON. Before this
// every level accumulated a `[]string` of fragments — and the nested lanes
// (an element inside an inline body, a collection item, a table cell) each
// built their OWN `[]string`, joined it, trimmed it and handed the string back
// up, so a document's text was copied once per nesting level.
//
// The byte sequence written is exactly the byte sequence the old
// `out.join('')` produced. Two idioms carry that guarantee:
//   • `.trim_right('\n')` over a sub-render becomes sb_trim_trailing_nl over
//     the bytes that sub-render just appended (no substring materialised);
//   • `parts.join(sep)` becomes a `wrote_any` flag that writes `sep` before
//     every part after the first — which is join's definition, including for
//     zero-length parts.
//
// The leaf value-producers stay string-returning: cx_scalar,
// cx_quote_text_if_needed, cx_collection_string, cx_array_item_string,
// cx_choose_quote, cx_escape_quoted, cx_attr_scalar, cx_emit_map_key and the
// public cx_emit_*_inline faces are all called for their VALUE (compared,
// measured, re-quoted, or exported to code/render.v and cx/diff.v), not merely
// appended.

const cx_sb_cap = 4096

// sb_trim_trailing_nl pops the trailing newline run a sub-render appended,
// down to `start`. It is the builder-side spelling of `.trim_right('\n')` on a
// materialised substring — shared by all three text emitters in this module.
fn sb_trim_trailing_nl(mut b strings.Builder, start int) {
	for b.len > start && b.byte_at(b.len - 1) == `\n` {
		b.go_back(1)
	}
}

pub fn emit_cx(doc Document) string {
	return cx_emit(doc, false)
}

pub fn emit_cx_compact(doc Document) string {
	return cx_emit(doc, true)
}

pub fn emit_cx_docs(docs []Document) string {
	return cx_emit_docs(docs, false)
}

pub fn emit_cx_compact_docs(docs []Document) string {
	return cx_emit_docs(docs, true)
}

fn cx_emit(doc Document, compact bool) string {
	mut b := strings.new_builder(cx_sb_cap)
	cx_write_doc(doc, compact, mut b)
	return b.str()
}

fn cx_emit_docs(docs []Document, compact bool) string {
	mut b := strings.new_builder(cx_sb_cap)
	for i, d in docs {
		if i > 0 {
			b.write_string('\n---\n')
		}
		cx_write_doc(d, compact, mut b)
	}
	return b.str()
}

// cx_write_doc writes one document's canonical CX image and drops the trailing
// newline run the node writers append.
fn cx_write_doc(doc Document, compact bool, mut b strings.Builder) {
	start := b.len
	for n in doc.prolog { cx_emit_node(n, 0, compact, mut b) }
	if dt := doc.doctype { emit_cx_doctype(dt, mut b) }
	for n in doc.elements { cx_emit_node(n, 0, compact, mut b) }
	sb_trim_trailing_nl(mut b, start)
}

fn cx_write_ind(depth int, compact bool, mut b strings.Builder) {
	if compact { return }
	for _ in 0 .. depth { b.write_string('  ') }
}

// cx_emit_node_str renders a SINGLE node to canonical CX text. Used by the
// program-result renderer (code/render.v) so an embedded data-node value
// (raw text `[#…#]`, entity ref `&…;`, a DTD declaration, or `[!DOCTYPE …]`)
// produced by a `node_lit` literal renders identically to the data reading —
// the DATA↔PROGRAM seam. Any trailing newline the node emitter appends is
// trimmed so the caller controls layout.
pub fn cx_emit_node_str(n Node, compact bool) string {
	mut b := strings.new_builder(64)
	cx_emit_node(n, 0, compact, mut b)
	sb_trim_trailing_nl(mut b, 0)
	return b.str()
}

fn cx_emit_node(n Node, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	match n.kind() {
		.invalid          { panic(invalid_node_panic('cx_emit_node')) }
		.element          { cx_emit_element(n.element(), depth, compact, mut b) }
		// #804 leg 2 — a lazy record renders from its span when the scan
		// certified that span IS the canonical image (804-1d, verified
		// with 0 false positives over three corpora); otherwise it
		// materialises and renders like any element. This arm fires on the
		// record's provenance, never on the shape of the program that
		// produced it. Indentation is deliberately not re-applied: a
		// canonical image is complete, and re-indenting it would be the
		// second normalisation the predicate does not model.
		.lazy_record      {
			lr := n.lazy_record()
			if lr.canonical && !compact && depth == 0 {
				b.write_string(lr.canonical_string())
			} else {
				forced := lr.force_or_panic()
				cx_emit_element(&forced, depth, compact, mut b)
			}
		}
		// A held value (lever 8b) renders as the value it stands for: forced
		// once, then emitted like any node of its own kind.
		.native_held      { cx_emit_node(n.force_held(), depth, compact, mut b) }
		.text_node        { b.write_string(cx_quote_text_if_needed(n.text_node().value)) }
		// #1319 — a STRING scalar at document level goes through the SAME
		// predicate the `.text_node` arm above uses, because the two arms
		// must agree or they oscillate against each other.
		//
		// They did. `cx_scalar`'s `.string_kind` arm returns the value RAW,
		// so a string carrying a newline emitted BARE and re-read as a TEXT
		// run; the text arm then quoted it (LF is a control byte, §2.4 / I1
		// L15) and it re-read as a string scalar again. A stable 2-cycle,
		// forever: measured on `mesh-strategy.capture.cx` at 2924 <-> 2917
		// bytes, and reproducible in TEN bytes with `one\ntwo`.
		//
		// This is the same defect `cx_emit_body`'s arm already carries a
		// comment about ("the two must agree or they oscillate against each
		// other", where it routes through `cx_body_text_run` ->
		// `cx_quote_text_if_needed`). Document level never got the same
		// treatment. One predicate, both positions — the #1318 family's
		// thesis applied one arm further.
		.scalar_node      {
			sn := n.scalar_node()
			if sn.data_type == .string_type && sn.value.is_string() {
				// cx-core-data#55, canonical.md §2.3: a string is bare only where
				// its bare image re-reads as that same string, and a bare run at
				// the DOCUMENT TOP reads as a TEXT node, never a string scalar —
				// so a string scalar there always quotes ('é', '7x y@Zz'). Below
				// the top (an item cx_emit_node writes for a body) the text
				// predicate stays the authority (#1319).
				if depth == 0 {
					b.write_string(cx_choose_quote(sn.value.string_value()))
				} else {
					b.write_string(cx_quote_text_if_needed(sn.value.string_value()))
				}
			} else {
				// the document top is an unnamed slot: a kind its bare image does
				// not imply (bytes, an integral decimal, a ≤ i64 bigint) carries its
				// postfix ascription there as in a collection (canonical.md §2.6a;
				// cx-core-data#20: `0x2a::bytes` wrote `0x2a`, the int 42)
				b.write_string(cx_typed_collection_scalar(sn))
			}
		}
		.comment_node     {
			c := n.comment_node()
			if c.is_line {
				// #962 — a line comment runs to end-of-line: the terminating
				// newline is SYNTAX, not layout. Even compact emit must keep
				// it, or the comment swallows everything after it (the
				// document's remaining roots, an element's later siblings) on
				// re-parse. cx_emit_node_str trims a trailing newline, so a
				// STANDALONE comment still renders as bare `# value`.
				cx_write_ind(depth, compact, mut b)
				b.write_string('# ')
				b.write_string(c.value)
				b.write_u8(`\n`)
			} else {
				cx_write_ind(depth, compact, mut b)
				b.write_string('[;')
				b.write_string(c.value)
				b.write_u8(`]`)
				b.write_string(nl)
			}
		}
		.pi_node          { cx_emit_pi(n.pi_node(), depth, compact, mut b) }
		.xml_decl_node    { emit_cx_xml_decl(n.xml_decl_node(), mut b) }
		.cx_directive_node { emit_cx_directive(n.cx_directive_node(), mut b) }
		.entity_ref_node  {
			b.write_u8(`&`)
			b.write_string(n.entity_ref_node().name)
			b.write_u8(`;`)
		}
		.raw_text_node    {
			b.write_string('[#')
			b.write_string(n.raw_text_node().value)
			b.write_string('#]')
			b.write_string(nl)
		}
		.alias_node       {
			cx_write_ind(depth, compact, mut b)
			b.write_string('[*')
			b.write_string(n.alias_node().name)
			b.write_u8(`]`)
			b.write_string(nl)
		}
		// I1 row 9 (L78): the authorable variable hole — bare `$name`.
		// The STRING "$name" spells '$name' (cx_quote_text_if_needed
		// quotes $-leading images), so the two never collide.
		.hole_node        {
			b.write_string('\$')
			b.write_string(n.hole_node().name)
		}
		.entity_decl_node { cx_emit_entity_decl(n.entity_decl_node(), depth, compact, mut b) }
		.element_decl_node {
			ed := n.element_decl_node()
			cx_write_ind(depth, compact, mut b)
			b.write_string('[!ELEMENT ')
			b.write_string(ed.name)
			b.write_u8(` `)
			b.write_string(ed.contentspec)
			b.write_u8(`]`)
			b.write_string(nl)
		}
		.attlist_decl_node { cx_emit_attlist_decl(n.attlist_decl_node(), depth, compact, mut b) }
		.notation_decl_node { cx_emit_notation_decl(n.notation_decl_node(), depth, compact, mut b) }
		.pe_reference_node {
			cx_write_ind(depth, compact, mut b)
			b.write_u8(`%`)
			b.write_string(n.pe_reference_node().name)
			b.write_u8(`;`)
			b.write_string(nl)
		}
		.doctype_decl     { emit_cx_doctype(n.doctype_decl(), mut b) }
		.conditional_sect_node { cx_emit_conditional_sect(n.conditional_sect_node(), depth, compact, mut b) }
		.block_content_node { cx_emit_block_content(n.block_content_node(), depth, compact, mut b) }
		.interpolation_node { cx_emit_interpolation(n.interpolation_node(), depth, compact, mut b) }
		.eval_directive_node { cx_emit_eval_directive(n.eval_directive_node(), depth, compact, mut b) }
		.sequence_node    {
			cx_write_ind(depth, compact, mut b)
			cx_write_sequence_inline(n.sequence_node(), compact, mut b)
			b.write_string(nl)
		}
		.array_node       {
			cx_write_ind(depth, compact, mut b)
			cx_write_array_inline(n.array_node(), compact, mut b)
			b.write_string(nl)
		}
		.map_node         {
			cx_write_ind(depth, compact, mut b)
			cx_write_map_inline(n, compact, mut b)
			b.write_string(nl)
		}
		.iterator_node    {
			// lazy iterators materialize to eager
			// Sequences at the host boundary. The eval pipeline is
			// responsible for pulling the source before render; this
			// arm renders whatever has accumulated in `memo` (paren-
			// comma form, matching SequenceNode).
			cx_write_ind(depth, compact, mut b)
			cx_write_sequence_inline(iterator_to_sequence(n.iterator_node()), compact, mut b)
			b.write_string(nl)
		}
		.path_node        {
			// First-class CXPath AST: the canonical terse form derived from
			// form + steps (canonical.md §2.12; render_path), never the
			// advisory `source` — a decoded PathNode carries none, and it
			// vanished from the emit (cx-core-data#10)
			cx_write_ind(depth, compact, mut b)
			b.write_string(render_path(*n.path_node()))
			b.write_string(nl)
		}
		.match_node       {
			// First-class `[?match]` AST. The
			// terse-CX emit here uses the MatchNode `source` snippet
			// when available (the parser populates it with the full
			// verbatim `[?match …]` form); a structural pretty-printer
			// is a follow-up alongside the ProgramExpr graft.
			cx_write_ind(depth, compact, mut b)
			b.write_string(n.match_node().source or { '' })
			b.write_string(nl)
		}
		.modify_node      {
			// First-class `[?modify]` AST. Same
			// verbatim-source convention as MatchNode at this graft.
			cx_write_ind(depth, compact, mut b)
			b.write_string(n.modify_node().source or { '' })
			b.write_string(nl)
		}
		.document_node    {
			dn := n.document_node()
			// D7 — transparent document carrier: emit prolog, doctype,
			// then elements as bare top-level nodes, exactly as `cx_emit`
			// does for a `Document`. Round-trips multi-root by construction.
			for c in dn.prolog { cx_emit_node(c, depth, compact, mut b) }
			if dt := dn.doctype { emit_cx_doctype(dt, mut b) }
			for c in dn.elements { cx_emit_node(c, depth, compact, mut b) }
		}
	}
}

// cx_emit_sequence_inline renders a `(a, b, c)` literal using canonical
// form: parens, single space after comma, trailing comma
// omitted. Empty sequence: `()`.
pub fn cx_emit_sequence_inline(n SequenceNode, compact bool) string {
	mut b := strings.new_builder(64)
	cx_write_sequence_inline(n, compact, mut b)
	return b.str()
}

fn cx_write_sequence_inline(n SequenceNode, compact bool, mut b strings.Builder) {
	if n.items.len == 0 {
		b.write_string('()')
		return
	}
	b.write_u8(`(`)
	for i, item in n.items {
		if i > 0 { b.write_string(', ') }
		cx_write_collection_item(item, compact, mut b)
	}
	b.write_u8(`)`)
}

// cx_emit_array_inline renders a `[a, b, c]` literal.
// Empty array: `[]`. Trailing commas are omitted per §D14 canonical.
// Single-element arrays emit as `[a]` and rely on context-aware parse
// (EvalDirective ArgArray per resolution 2.i; :table cell per
// read_table_cell's force-array rule) to preserve Array semantics on
// re-parse. In contexts where neither rule applies (raw expression
// position), `[a]` parses as Element per §D1's comma-marker rule —
// this is consistent with the cell-parser's force-array policy
// keeping the canonical-form invariant clean.
pub fn cx_emit_array_inline(n ArrayNode, compact bool) string {
	mut b := strings.new_builder(64)
	cx_write_array_inline(n, compact, mut b)
	return b.str()
}

fn cx_write_array_inline(n ArrayNode, compact bool, mut b strings.Builder) {
	if n.items.len == 0 {
		b.write_string('[]')
		return
	}
	b.write_u8(`[`)
	for i, item in n.items {
		if i > 0 { b.write_string(', ') }
		cx_write_array_item_literal(item, compact, mut b)
	}
	// RULED: KWARR-1 — `[true]` is the ELEMENT `true` ([L83] rule 3), so the
	// array holding the one keyword scalar keeps the comma that makes it an
	// array (canonical.md §2.11.2): `[true,]`, `[null,]`.
	if n.items.len == 1 && array_item_is_keyword_scalar(n.items[0]) {
		b.write_u8(`,`)
	}
	b.write_u8(`]`)
}

// array_item_is_keyword_scalar reports whether an array item is written as a
// bare keyword literal — a bool or the null scalar (RULED: KWARR-1).
fn array_item_is_keyword_scalar(n Node) bool {
	if n.kind() != .scalar_node {
		return false
	}
	dt := n.scalar_node().data_type
	return dt == .bool_type || dt == .null_type
}

// cx_write_array_item_literal renders one item of a BARE ArrayLiteral `[…]`.
// It differs from cx_write_collection_item in ONE way: a bare-name string item
// (`web`, `admin`) is QUOTED. In ArrayLiteral position an unquoted leading
// bareword re-opens the element-head disambiguation (`[web, prod]` → CXER0100,
// 3a / lexicon §collections [L83]) and a lone `[web]` re-parses as the element
// `web`, so a bare string item would not round-trip. Quoting every bareword
// item keeps the canonical form uniform (`['admin', 'user']`) and bijective.
// Sequence `( … )` and map values are unambiguous, so they keep the bare form
// via cx_write_collection_item.
//
// #983 / cx-core-data#4 — the TWO item kinds an array carries are written by
// two rules, because they re-read differently. A bare array item re-reads as a
// TEXT node in the data reading (an array literal is not collection-ITEM
// position: #1420's string reading binds `(…)` items and `{k: v}` values
// only), and a Text node is not a string (cxdm.md §2: Node vs Scalar):
//
//   a TEXT item      bare when its image re-reads as the same Text — never a
//                    bare NAME (`[web, prod]` re-opens the element head, 3a /
//                    lexicon [L83]), never an image the reader takes for an
//                    element head in the first slot (cx_array_item_needs_quote
//                    asks array_literal_at_bracket itself), never a boundary
//                    char, a hole, an auto-typing shape;
//   a STRING item    always QUOTED — the one image that re-reads as a string
//                    in BOTH readings. Until cx-core-data#4 it took the Text
//                    rule, so `['<=x']`, `['.']`, `['//variant']` were written
//                    bare and came back as Text (the data reading) or a path
//                    (`//variant`, the program reading): canonicalize did not
//                    preserve the value, and `['<=x']` shared its Tier-1
//                    address with the Text `[<=x]` (the pre-#4 oph-409). That
//                    address MOVES with this rule (RULED: STREAM-1; oph-409
//                    now pins the two addresses apart; code.md §11.1a R3).
fn cx_write_array_item_literal(n Node, compact bool, mut b strings.Builder) {
	match n.kind() {
		.text_node {
			// In an array literal a comma / whitespace splits items, so a text
			// item is quoted when it is a bare NAME (3a — else it re-parses as a
			// bareword head) OR carries any item-boundary char (comma, whitespace,
			// bracket, quote) OR would auto-type. A safe single bare token — e.g.
			// a program path `//variant` — stays bare. (Data comma string items
			// arrive as string ScalarNodes, handled below.)
			b.write_string(cx_array_item_string(n.text_node().value))
		}
		.scalar_node {
			s := n.scalar_node()
			if s.data_type == .string_type {
				sv := if s.value.is_string() {
					s.value.string_value()
				} else {
					scalar_value_str(s.value)
				}
				// cx-core-data#4 (RULED: STREAM-1): a string SCALAR item is always
				// written quoted — a bare array item re-reads as a TEXT node (the
				// data reading) or an expression (the program reading: `//variant`
				// a path), never the string; the quoted image re-reads as the
				// string in both, so the canonical form is its own fixed point
				b.write_string(cx_choose_quote(sv))
			} else {
				b.write_string(cx_typed_collection_scalar(s))
			}
		}
		else {
			cx_write_collection_item(n, compact, mut b)
		}
	}
}

// cx_emit_map_inline renders a `{k: v, k: v}` literal:
// single space after `:` and after `,`. Entries emit in insertion order
// (runtime preservation); canonical mode handled by the caller / hash path
// when lexicographic ordering is required. Empty map: `{}`.
pub fn cx_emit_map_inline(n MapNode, compact bool) string {
	mut b := strings.new_builder(64)
	cx_write_map_inline(mk_map_node(n), compact, mut b)
	return b.str()
}

// It reads the map in place, either form (cx-private#1925): a shaped map's
// entries come from its shape's keys and its values, with no entry view.
fn cx_write_map_inline(m Node, compact bool, mut b strings.Builder) {
	if m.map_len() == 0 {
		b.write_string('{}')
		return
	}
	b.write_u8(`{`)
	for i in 0 .. m.map_len() {
		entry := m.map_entry_at(i)
		if i > 0 { b.write_string(', ') }
		if entry.is_compound() {
			// CKEY-1: a compound key's text IS its canonical image.
			b.write_string(entry.key_value.string_value())
		} else {
			b.write_string(cx_emit_map_key(entry.key_type, entry.key_value))
		}
		b.write_string(': ')
		// RULED: MSS-4 (#917): a declaration-only entry renders `k: ::T` —
		// declared kind, value ABSENT (never null).
		if entry.decl_kind() != '' {
			b.write_string('::')
			b.write_string(entry.decl_kind())
			continue
		}
		cx_write_collection_item(entry.value, compact, mut b)
	}
	b.write_u8(`}`)
}

// cx_typed_collection_scalar renders a non-string scalar in collection
// position (I1 stream 11, L43/L45): decimal always carries the postfix
// ascription (its bare image would re-type under the bare rules), bigint
// carries it exactly when the bare image would re-type differently (≤ i64;
// over-i64 auto-promotes to bigint per [L20], so bare is canonical there).
// Every other kind keeps its self-evident image.
fn cx_typed_collection_scalar(n ScalarNode) string {
	img := cx_scalar(n)
	if n.data_type == .decimal_type || n.data_type == .bigint_type || n.data_type == .bytes_type {
		// I1 ruling 2b: annotation-iff-retyping — a fixed-point image IS a
		// decimal and an over-i64 image IS a bigint, so both go bare; only
		// an image that would re-type differently (an integral decimal, a
		// ≤ i64 bigint) carries the postfix ascription.
		// #933: bytes joins the same rule — no bytes image auto-types to
		// bytes (`0x…` is the hex INT literal, base64 is name/string-shaped),
		// so a bare bytes image always re-typed on re-parse: canonical
		// `{0x2a::bytes: 1}` emitted `{0x2a: 1}`, whose re-parse is an INT
		// key — canonical was not a fixpoint (canonical.md §2.11.1: a key
		// "whose kind would not follow from its bare image carries its
		// ascription").
		if re := try_autotype(img) {
			if re.data_type == n.data_type {
				return img
			}
		}
		tag := scalar_type_name(n.data_type)
		return '${img}::${tag}'
	}
	return img
}

// cx_body_has_other_item reports whether a body holds an item besides
// `items[idx]` that the reader takes as a discrete typed-list item — anything
// but a comment (a hole counts: `[x 0x41ff::bytes $v]` is a typed list).
fn cx_body_has_other_item(items []Node, idx int) bool {
	for j, item in items {
		if j != idx && !item.is_comment_node() {
			return true
		}
	}
	return false
}

// cx_body_list_needs_postfix reports whether a scalar's kind is one whose bare
// image need not re-type to it — bytes, a <= i64 bigint, an integral decimal.
fn cx_body_list_needs_postfix(sn ScalarNode) bool {
	return sn.data_type == .decimal_type || sn.data_type == .bigint_type
		|| sn.data_type == .bytes_type
}

// cx_body_list_scalar writes a scalar ITEM of a multi-item element body
// (cx-core-data#59; canonical.md §2.6a, RULED: STREAM-1). Such a body reads as
// a typed list (§9 [L25a/b]) whose items are unnamed slots, so the collection
// rule applies: a bytes value, a <= i64 bigint and an integral decimal carry
// the postfix ascription (`[x 0x41ff::bytes 0x::bytes]`). Written bare, two
// bytes values re-read as two ints — `[x 16895 0]`, one content address for
// two kinds. A SOLE body item keeps the glued head (`[x::bytes 0x41ff]`).
fn cx_body_list_scalar(sn ScalarNode) string {
	if cx_body_list_needs_postfix(sn) {
		return cx_typed_collection_scalar(sn)
	}
	return cx_scalar(sn)
}

// cx_typed_collection_scalar_public exposes the collection-position
// scalar rule to the `code` render lane (#917/MSS-7 exposed the gap:
// the PROGRAM render dropped load-bearing decimal/bigint ascriptions in
// item position — `(2::decimal)` emitted `(2)`, a silent re-type to int
// the data lane never had).
pub fn cx_typed_collection_scalar_public(n ScalarNode) string {
	return cx_typed_collection_scalar(n)
}

// cx_write_collection_item renders one item inside a sequence / array / map
// value. Reuses the existing emitter helpers; for nested collections it
// recurses through cx_write_*_inline to keep the inline-canonical form.
fn cx_write_collection_item(n Node, compact bool, mut b strings.Builder) {
	match n.kind() {
		.text_node    { b.write_string(cx_collection_string(n.text_node().value)) }
		.scalar_node  {
			s := n.scalar_node()
			// #790 (RULED: 790-1a, 2026-08-15): a STRING scalar in
			// sequence / map-value position renders BARE-WHEN-SAFE
			// through the SAME cx_collection_string authority as
			// TextNode — one semantic string kind, one canonical
			// spelling, one address (I1 one-value-one-spelling; the
			// semantic projection already erases the Text/Scalar
			// distinction, and conversions.md's lossless round-trip
			// requires the single spelling — json carries one string
			// kind). Quote-needing payloads (#473: number-shaped,
			// boundary chars) still quote and re-parse as string
			// scalars (the kind-faithful parse typing of this batch).
			if s.data_type == .string_type {
				sv := if s.value.is_string() {
					s.value.string_value()
				} else {
					scalar_value_str(s.value)
				}
				b.write_string(cx_collection_string(sv))
			} else {
				b.write_string(cx_typed_collection_scalar(s))
			}
		}
		.entity_ref_node {
			b.write_u8(`&`)
			b.write_string(n.entity_ref_node().name)
			b.write_u8(`;`)
		}
		.hole_node    {
			b.write_string('\$')
			b.write_string(n.hole_node().name)
		}
		.raw_text_node {
			b.write_string('[#')
			b.write_string(n.raw_text_node().value)
			b.write_string('#]')
		}
		.sequence_node { cx_write_sequence_inline(n.sequence_node(), compact, mut b) }
		.array_node   { cx_write_array_inline(n.array_node(), compact, mut b) }
		.map_node     { cx_write_map_inline(n, compact, mut b) }
		.iterator_node { cx_write_sequence_inline(iterator_to_sequence(n.iterator_node()), compact, mut b) }
		.interpolation_node {
			b.write_string('[?=')
			b.write_string(n.interpolation_node().expr)
			b.write_u8(`]`)
		}
		.element {
			start := b.len
			cx_emit_element(n.element(), 0, compact, mut b)
			sb_trim_trailing_nl(mut b, start)
		}
		.eval_directive_node {
			start := b.len
			cx_emit_eval_directive(n.eval_directive_node(), 0, true, mut b)
			sb_trim_trailing_nl(mut b, start)
		}
		else {}
	}
}

// cx_emit_map_key renders an atomic map key in source-text form. Bare-name
// strings emit unquoted when they would re-parse as the same name; other
// strings (and all non-string keys) emit in their typed scalar form.
// RULED: RP-3 (#1206) — `pub` because it is now the ONE map-key rule for both
// readings: the data emitter below and the program result renderer
// (vcx/code/render.v render_map_node). The envelope's second rule,
// `cx_emit_envelope_map_key`, existed only because the envelope erased a
// key's type; it is deleted with the envelope.
pub fn cx_emit_map_key(kt ScalarType, kv ScalarValue) string {
	// RULED: CKEY-1 — a compound key (the ScalarType zero, its canonical
	// image as the value) writes its image: that IS its canonical text.
	if kt == .invalid_type && kv.is_string() {
		return kv.string_value()
	}
	if kt == .string_type {
		s := if kv.is_string() { kv.string_value() } else { scalar_value_str(kv) }
		// A ':' inside a bare STRING key mis-lexes on re-parse (`{cx:seq: v}`
		// splits at the first colon → key `cx`), breaking the §1 emit/parse
		// fixpoint — QName chars are bare-name chars, so cx_is_bare_name
		// alone admits it. Quote such keys.
		// #777 (RULED: 777-1a): a bare-name STRING key whose image would
		// AUTO-TYPE must quote too, or the key changes KIND across the
		// round trip — `{'true': v}` emitted bare re-parses as a BOOL key,
		// and `'null'` likewise. cx_is_bare_name admits those images (they
		// are name-shaped); only the auto-typing question separates them
		// from an ordinary key like `yes`. Number- and date-shaped images
		// are already covered — they do not start with a name char — so
		// this guard closes the name-shaped remainder.
		if cx_is_bare_name(s) && !s.contains(':') && !cx_would_autotype(s) { return s }
		return cx_choose_quote(s)
	}
	// a datetime key carries `:` in its image, and a bare `:` before the entry
	// separator splits the key (`{2026-01-01T00:00:00Z: 1}` read as the key
	// `2026-01-01T00` and a malformed value), so the canonical datetime key is
	// the quoted image with its ascription, which both readers coerce back to
	// the instant: `{'2026-01-01T00:00:00Z'::datetime: 1}` (canonical.md §2.11.1:
	// each key "renders to a spelling that re-parses as its own kind";
	// cx-core-data#3; RULED: STREAM-1)
	if kt == .datetime_type {
		return cx_choose_quote(cx_scalar(ScalarNode{ data_type: kt, value: kv })) + '::datetime'
	}
	// a time key carries `:` too (cx-private#1876): the same quoted image with
	// its ascription, `{'07:32:00'::time: 1}`.
	if kt == .time_type {
		return cx_choose_quote(cx_scalar(ScalarNode{ data_type: kt, value: kv })) + '::time'
	}
	// I1 stream 11 (L47): decimal/bigint keys carry their postfix
	// ascription exactly like collection values.
	return cx_typed_collection_scalar(ScalarNode{ data_type: kt, value: kv })
}

// cx_array_item_needs_quote reports whether a bare text item inside an array
// literal `[…, …]` must be quoted to round-trip as the same string: any
// item-boundary char (whitespace, comma, bracket, quote, `&`), a value that
// would auto-type (number/date/…), or a leading `@`/`:`/`#` sigil forces a
// quote. (Mirrors the program renderer's needs_quote_string_item; the cx module
// cannot import code, so the rule is defined once on each side.)
fn cx_array_item_needs_quote(s string) bool {
	if s.len == 0 {
		return true
	}
	// a C0 control byte or DEL takes the quoted form, whose §2.4 escape pass
	// writes it visibly (`\u0000`, `\u007f`): grammar (4) Char admits no NUL
	// bare, and the array lane is no exception to cx_has_control_byte's rule
	// (canonical.md §2.3, §2.4; RULED: BSESC-1, STREAM-1)
	if cx_has_control_byte(s) {
		return true
	}
	for c in s {
		if c == ` ` || c == `\t` || c == `\n` || c == `\r` || c == `,`
			|| c == `[` || c == `]` || c == `(` || c == `)` || c == `{`
			|| c == `}` || c == `'` || c == `"` || c == `&` {
			return true
		}
	}
	// a digit-led word that is no number (`1e`, `4xx`) is text to the
	// data reader but a refusal to the program reader in an array literal
	// (RULED: 1559-d: an expression slot), so the canonical array item quotes it
	// and stays readable by both (cx-core-data#28, #29; RULED: STREAM-1)
	if cx_digit_led_word(s) {
		return true
	}
	// cx-core-data#4 (RULED: STREAM-1): an item that would re-read as something
	// other than the string — a `$`-led word (a hole), a word opening with a
	// multibyte NAME character (the reader takes it for an element head, so the
	// array refuses as an ambiguous bare array), or one holding ` #` — quotes
	if s[0] == `$` || cx_multibyte_name_lead(s) || s.contains(' #') {
		return true
	}
	if cx_would_autotype(s) {
		return true
	}
	// #1453: the array lane asks whether the image re-parses to the same
	// value, and a `NAME=`-led item does not — `[c ['a=b', 'z']]`
	// canonicalized to `[c [a [=b, 'z']]]`, the item swallowed into an
	// element head. Same predicate, same sentence (canonical.md §2.3), as
	// the element-body rule.
	if cx_text_leads_with_attr_name(s) {
		return true
	}
	if s[0] == `@` || s[0] == `:` || s[0] == `#` {
		return true
	}
	// cx-core-data#4: an image the reader takes for an ELEMENT HEAD in an
	// array's first slot (`é` — an ASCII name start with a combining mark,
	// `a.b`, `null-中文`: a data-reader NAME the ASCII cx_is_bare_name does not
	// see) quotes in every slot — the reader's own disambiguator is asked, so
	// the two cannot drift
	return !array_literal_at_bracket('[${s}, 0]'.bytes(), 0)
}

fn cx_is_bare_name(s string) bool {
	if s.len == 0 { return false }
	if !is_name_start(s[0]) { return false }
	for i in 1 .. s.len {
		if !is_name_char(s[i]) { return false }
	}
	return true
}

// array_render_plan decides the canonical surface for a typed-array element
// body of element-type `base` with `n` scalar items (lexicon.ebnf §9 — D1).
// It is the SINGLE home for the rule — both this canonical-CX emitter and the
// programs renderer (code.render_canonical) call it, so the two renderers
// cannot drift.
//   returns (drop_annotation, use_comma_separator, force_trailing_comma)
//
// A TYPED array ALWAYS keeps its `::T[]` head and emits its items
// whitespace-separated — `[tags::string[] admin user]`, `[scores::int[] 80
// 443]`. This is both LOSSLESS and IDEMPOTENT, which the old drop-annotation
// scheme was not:
//   - dropping `::T[]` and re-signalling the type via the body never recovered
//     the array — a bare comma body `[tags admin, user]` re-parses to an
//     UNTYPED ArrayNode (so `fmt` oscillated typed→comma→bracketed every save),
//     and a whitespace body `[scores 80 443]` re-parses to DISCRETE children,
//     not an array at all (§9: whitespace never auto-arrays);
//   - dropping `::T[]` is also a silent TYPE LOSS whenever the items don't
//     self-identify the declared type — `[xs::float[] 1 2 3]` would re-infer
//     `int`. The explicit `::T[]` head is what makes the whitespace body an
//     array (§9: a `::[]`/`::T[]` head makes an array), so keeping it is the
//     only form that round-trips for every element-type and arity.
// UNTYPED comma arrays (`[tags web, prod]`) are a different AST (a sole
// ArrayNode child) and canonicalise to the bracketed literal `[tags ['web',
// 'prod']]` via the generic element path — unaffected by this plan.
pub fn array_render_plan(base string, n int) (bool, bool, bool) {
	return false, false, false
}

// cx_emit_array_item renders one item of a typed-array body. Dates emit
// unquoted (cx_scalar already does); a dropped-annotation string item quotes
// only when a bare token would split or re-type (cx_quote_text_if_needed).
fn cx_emit_array_item(s ScalarNode, string_item bool) string {
	if string_item && s.value.is_string() {
		v := s.value.string_value()
		// whitespace and a comma split the items of a typed-array body (lexicon
		// §9 [L25d]), so an item carrying one is quoted — the element-body text
		// rule beside it keeps a space bare, which re-read `[xs::string[] 'a b']`
		// as two items (cx-core-data#33; RULED: STREAM-1)
		if v.len == 0 || v.contains_any(' \t\n\r,') {
			return cx_choose_quote(v)
		}
		return cx_quote_text_if_needed(v)
	}
	return cx_scalar(s)
}

// cx_try_write_array_element writes a typed-array element body per decision
// (a) and answers true, or answers false — having written NOTHING — when `e`
// is not an all-scalar typed array (the caller then falls through to the
// generic element emit). Every rejecting guard runs before the first write, so
// the false answer leaves the sink exactly as it found it.
fn cx_try_write_array_element(e Element, depth int, compact bool, mut b strings.Builder) bool {
	dt := e.data_type() or { return false }
	if !dt.ends_with('[]') { return false }
	if e.attrs.len > 0 { return false }
	base := dt#[..-2]
	mut scalars := []ScalarNode{}
	for it in e.items {
		if it.is_scalar_node() {
			scalars << it.scalar_node()
		} else {
			return false
		}
	}
	cnt := scalars.len
	drop_ann, use_comma, trailing := array_render_plan(base, cnt)
	cx_write_ind(depth, compact, mut b)
	b.write_u8(`[`)
	b.write_string(e.name)
	if a := e.anchor() {
		b.write_string(' &')
		b.write_string(a)
	}
	if m := e.merge()  {
		b.write_string(' *')
		b.write_string(m)
	}
	if id := e.id()    {
		b.write_string(' #')
		b.write_string(id)
	}
	if !drop_ann {
		b.write_string('::')
		b.write_string(dt)
	}
	if cnt > 0 {
		sep := if use_comma { ', ' } else { ' ' }
		b.write_u8(` `)
		for i, sc in scalars {
			if i > 0 { b.write_string(sep) }
			b.write_string(cx_emit_array_item(sc, base == 'string' || (base == '' && sc.data_type == .string_type)))
		}
		if trailing { b.write_u8(`,`) }
	}
	b.write_u8(`]`)
	b.write_string(if compact { '' } else { '\n' })
	return true
}

fn cx_emit_element(e &Element, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	// cx-core-data#82: the meta and table accessors answer `none` for an
	// element without metadata, and each `none` is an allocation; the common
	// record has neither, so it asks none of them
	has_meta := !isnil(e.meta)

	// v3.4 (second bullet): body-position [ref @id] form.
	// Emitted as `[ref @<body_ref>]`, no anchors / merge / id meta /
	// attrs / items per the parser's rule that body_ref is set only
	// when the source had exactly that shape.
	if has_meta {
		if br := e.body_ref() {
			cx_write_ind(depth, compact, mut b)
			b.write_string('[ref @')
			b.write_string(br)
			b.write_u8(`]`)
			b.write_string(nl)
			return
		}
	}

	// v3.4: emit :table form when this Element carries TableData.
	// #469: e.items carries the comments the parser retained between the
	// element name and the `[table[` head — passed through so the pooled
	// emitter re-emits them (they were retained but silently dropped here).
	if !isnil(e.table) {
		cx_emit_table_element(*e, e.table, depth, compact, mut b)
		return
	}

	// §9 / decision (a): typed-array body canonical render (a typed array
	// carries its `::T[]` in the metadata).
	if has_meta && cx_try_write_array_element(*e, depth, compact, mut b) {
		return
	}

	has_child_elements := e.items.any(it.is_element())
	has_text := e.items.any(it.is_text_node() || it.is_scalar_node() || it.is_entity_ref_node()
		|| it.is_raw_text_node() || it.is_hole_node())
	// #825: a LINE comment has no inline spelling — §2.9 keeps `# text`
	// terminated at end of line rather than converting it to block form, so
	// putting one on a shared line would swallow every following sibling.
	// Its element takes the multiline lane no matter what else the body
	// holds; block comments need no such help and ride the inline lane.
	has_line_comment := e.items.any(it.is_comment_node() && it.comment_node().is_line)
	is_multiline := !compact && (has_line_comment || (has_child_elements && !has_text))

	if is_multiline {
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`[`)
		b.write_string(e.name)
		cx_write_meta(e, mut b)
		b.write_string(nl)
		for item in e.items {
			// #829 remainder: already written inside the meta run — see
			// cx_meta_zone_comment_index.
			if cx_is_meta_zone_comment(item) {
				continue
			}
			// #825: the multiline lane became reachable for TEXT-bearing
			// bodies (a line comment forces it), and cx_emit_node writes the
			// leaf kinds with neither indent nor newline — correct for the
			// inline lane it was written for, ragged here. Give the leaves
			// the layout their siblings get; every other kind lays itself
			// out already.
			if item.is_text_node() || item.is_scalar_node() || item.is_entity_ref_node()
			   || item.is_hole_node() {
				cx_write_ind(depth + 1, compact, mut b)
				if item.is_scalar_node() && cx_body_list_needs_postfix(item.scalar_node())
					&& e.items.filter(!it.is_comment_node()).len > 1 && e.data_type() == none {
					// cx-core-data#59: one item per line is still a typed list.
					b.write_string(cx_body_list_scalar(item.scalar_node()))
				} else {
					cx_emit_node(item, depth + 1, compact, mut b)
				}
				b.write_string(nl)
				continue
			}
			cx_emit_node(item, depth + 1, compact, mut b)
		}
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`]`)
		b.write_string(nl)
	} else if e.items.len == 0 && e.attrs.len == 0 && (!has_meta || (e.anchor() == none
		&& e.merge() == none && e.data_type() == none && e.id() == none)) {
		// I1 W-1: the bare-name fast path must not swallow a `#id` — an
		// otherwise-empty element with an id declaration routes through
		// cx_write_meta below so the id survives (canonical was emitting
		// `[a]` for `[a #x1]`, un-reparseable back to the same document).
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`[`)
		b.write_string(e.name)
		b.write_u8(`]`)
		b.write_string(nl)
	} else {
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`[`)
		b.write_string(e.name)
		cx_write_meta(e, mut b)
		parent_scalar_typed := if !has_meta {
			false
		} else if dt := e.data_type() {
			!dt.ends_with('[]')
		} else {
			false
		}
		// The body separator is a single space written exactly when the body
		// writes anything — the old `body_sep := if body.len > 0`.
		sep_pos := b.len
		b.write_u8(` `)
		cx_write_inline_body(e.items, compact, parent_scalar_typed, mut b)
		if b.len == sep_pos + 1 {
			b.go_back(1)
		}
		b.write_u8(`]`)
		b.write_string(nl)
	}
}

// v3.4: emit a :table block. Header columns are emitted as
// `name:type` pairs (untyped columns drop the `:type` suffix); rows
// are space-separated cells. Cells use canonical scalar formatting:
// quoted iff the value is empty, contains whitespace, or would
// auto-type differently from its declared column type.
//
// #478: the element's head meta — anchor, merge, id, attributes — is
// ElementMeta like on any other element (grammar [29]: the TableBlock
// occupies only the TypeAnnotation slot) and MUST be re-emitted; this
// lane previously rendered the bare name, dropping every head meta on
// round-trip. The `table` data_type is implied by the `[table[…]]`
// clause and is never rendered as a glued `::table` (the parser rejects
// an explicit annotation on a table-block element). The TableBlock
// closes the head — it always follows the attributes, since the parser
// treats the `[table[` opener as the transition into the row body.
// #469: comments the parser retained (the element's only possible
// items) re-emit between the head meta and the `[table[…]]` clause.
fn cx_emit_table_element(e Element, td TableData, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	name := e.name

	// #469: comments the parser retained between the element name and the
	// `[table[` head (its only possible items) re-emit ahead of the head —
	// the reader's ElementMeta loop collects them back into the same slot,
	// so the emit is a fixpoint and `cx fmt` is lossless for them.
	items := e.items
	has_comments := items.any(it.is_comment_node())

	if compact || td.rows.len == 0 {
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`[`)
		b.write_string(name)
		cx_write_table_meta(e, mut b)
		b.write_u8(` `)
		if has_comments {
			// Inline position: block spelling only — a bare `# …` here
			// would comment out the rest of the record, so a retained
			// line comment normalizes to `[;…]` (content preserved).
			for item in items {
				if cx_is_meta_zone_comment(item) {
					continue // #829 remainder — already in the meta run
				}
				if item.is_comment_node() {
					b.write_string('[;')
					b.write_string(item.comment_node().value)
					b.write_string('] ')
				}
			}
		}
		b.write_string('[table[')
		cx_write_table_header(td, mut b)
		b.write_string(']]')
		sep_pos := b.len
		b.write_u8(` `)
		mut first := true
		for row in td.rows {
			for i, cell in row {
				if !first { b.write_u8(` `) }
				ct := if i < td.cols.len { td.cols[i].type_name } else { '' }
				cx_write_table_cell(cell, ct, mut b)
				first = false
			}
		}
		if b.len == sep_pos + 1 {
			b.go_back(1)
		}
		b.write_u8(`]`)
		b.write_string(nl)
		return
	}

	if has_comments {
		// Multiline home: each retained comment on its own line between
		// the head meta and the `[table[…]]` clause, in its own spelling
		// (`[; … ]` block / `# …` line — cx_emit_node keeps both).
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`[`)
		b.write_string(name)
		cx_write_table_meta(e, mut b)
		b.write_string(nl)
		for item in items {
			if cx_is_meta_zone_comment(item) {
				continue // #829 remainder — already in the meta run
			}
			if item.is_comment_node() {
				cx_emit_node(item, depth + 1, compact, mut b)
			}
		}
		cx_write_ind(depth + 1, compact, mut b)
		b.write_string('[table[')
		cx_write_table_header(td, mut b)
		b.write_string(']]')
		b.write_string(nl)
		cx_write_table_rows(td, depth, compact, nl, mut b)
		cx_write_ind(depth, compact, mut b)
		b.write_u8(`]`)
		b.write_string(nl)
		return
	}

	cx_write_ind(depth, compact, mut b)
	b.write_u8(`[`)
	b.write_string(name)
	cx_write_table_meta(e, mut b)
	b.write_string(' [table[')
	cx_write_table_header(td, mut b)
	b.write_string(']]')
	b.write_string(nl)
	cx_write_table_rows(td, depth, compact, nl, mut b)
	cx_write_ind(depth, compact, mut b)
	b.write_u8(`]`)
	b.write_string(nl)
}

// cx_write_table_meta writes the table element's head meta run — anchor,
// merge, id, attributes. It is the table lane's own meta rule (#478): no
// `::type` is ever written, because the `[table[…]]` clause implies it.
fn cx_write_table_meta(e Element, mut b strings.Builder) {
	if a := e.anchor() {
		b.write_string(' &')
		b.write_string(a)
	}
	if m := e.merge()  {
		b.write_string(' *')
		b.write_string(m)
	}
	if id := e.id()    {
		b.write_string(' #')
		b.write_string(id)
	}
	for a in e.attrs {
		b.write_u8(` `)
		cx_write_attr_scalar(a, mut b)
	}
}

fn cx_write_table_header(td TableData, mut b strings.Builder) {
	for i, col in td.cols {
		if i > 0 { b.write_u8(` `) }
		b.write_string(col.name)
		if col.type_name != '' {
			b.write_string('::')
			b.write_string(col.type_name)
		}
	}
}

fn cx_write_table_rows(td TableData, depth int, compact bool, nl string, mut b strings.Builder) {
	for row in td.rows {
		cx_write_ind(depth + 1, compact, mut b)
		for i, cell in row {
			if i > 0 { b.write_u8(` `) }
			ct := if i < td.cols.len { td.cols[i].type_name } else { '' }
			cx_write_table_cell(cell, ct, mut b)
		}
		b.write_string(nl)
	}
}

// cx_format_table_cell is the string-returning face of cx_write_table_cell,
// kept because cx/diff.v and cx/events_writer.v own their own sinks and call
// it for the VALUE.
fn cx_format_table_cell(v TableCellValue, col_type string) string {
	mut b := strings.new_builder(32)
	cx_write_table_cell(v, col_type, mut b)
	return b.str()
}

// cx_write_table_cell formats one cell value for emission. Bare
// when the value matches the column's declared type and contains
// no whitespace; quoted otherwise. col_type is reserved for future
// per-column-type formatting (e.g., float-precision matching the
// declared :f32 width); currently unused.
fn cx_write_table_cell(v TableCellValue, col_type string, mut b strings.Builder) {
	match v {
		i64       { b.write_string(v.str()) }
		f64       { b.write_string(format_float(v)) }
		bool      { b.write_string(if v { 'true' } else { 'false' }) }
		NullValue { b.write_string('null') }
		string    {
			// #485: the cell context's instantiation of the shared #483
			// collection-string rule (cx_collection_string): quote exactly
			// when the bare image would re-read as a DIFFERENT value in
			// cell position. In a string-family column a bare token
			// re-reads as the same string — grammar [29b]: untyped columns
			// default to ::string, read_table_cell never auto-types them —
			// so type-shaped text (`1h30m`, `36`) stays bare losslessly.
			// What MUST quote is anything the cell reader dispatches away
			// from the bare-token path or that derails the row re-parse:
			//   • a NON-string column (#413: bare coerces per column type),
			//   • the literal `null` (the null cell in ANY column),
			//   • whitespace (the cell separator) and `]` (the row closer),
			//   • a leading collection opener `[` / `{` / `(`
			//     (read_table_cell dispatches array / map / sequence
			//     literals on the first byte — `{a:b}` flipped string→map),
			//   • any quote char, either kind (`"q"` re-read as `q` — the
			//     same both-quote rule cx_collection_string carries).
			// #794 (RULED: 1a, the #795 batch): an atom-typed column's
			// cell emits the ATOM spelling `:name` — the quoted-string
			// render erased the kind (re-parse read string cells under
			// an atom column; read_table_cell's coercion strips the
			// leading ':', so `:ok` round-trips exactly). A value that
			// is NOT a denotable atom name keeps the quoted escape —
			// never mint an atom the grammar cannot spell.
			if col_type == 'atom' && is_atom_name(v) && !is_reserved_atom_token(':' + v) {
				b.write_u8(`:`)
				b.write_string(v)
				return
			}
			string_col := col_type == '' || col_type == 'string' || col_type == 's'
			if v.len == 0 || !string_col || v == 'null'
				|| v.contains(' ') || v.contains('\t')
				|| v.contains('\n') || v.contains('\r')
				|| v.contains("'") || v.contains('"')
				|| v.contains(']')
				|| v.starts_with('[') || v.starts_with('{') || v.starts_with('(') {
				b.write_string(cx_choose_quote(v))
			} else {
				b.write_string(v)
			}
		}
		// collection-typed cells emit
		// in canonical CX literal form. Reuses the existing inline
		// emitters for ArrayNode / MapNode / SequenceNode so the
		// canonical-form rules (lex-sorted map keys, single-space
		// after comma, etc.) apply identically inside a :table cell.
		ArrayNode    { cx_write_array_inline(v, true, mut b) }
		MapNode      { cx_write_map_inline(mk_map_node(v), true, mut b) }
		SequenceNode { cx_write_sequence_inline(v, true, mut b) }
	}
}

// cx_meta_zone_comment_index reports the attribute index a retained
// ELEMENT-META comment sat before (#829 remainder), or none if this node is
// not one. It is THE predicate: cx_write_meta writes exactly the comments it
// answers for, and every body-item loop skips exactly those, so a meta-zone
// comment can never be emitted twice or dropped.
//
// A LINE comment never qualifies. §2.9 terminates `# text` at end of line,
// so writing one into the meta run would swallow every attribute after it
// (the same rule that gives line comments their own multiline lane, #825).
// It keeps the leading-body-item placement it already round-trips through.
// cx_is_meta_zone_comment is cx_meta_zone_comment_index(n) != none without the
// option: the writer asks it of every body item, and an option's `none` is an
// allocation per call (cx-core-data#82).
@[inline]
fn cx_is_meta_zone_comment(n Node) bool {
	if !n.is_comment_node() {
		return false
	}
	c := n.comment_node()
	return !c.is_line && c.meta_attr_index != none
}

fn cx_meta_zone_comment_index(n Node) ?int {
	if !n.is_comment_node() {
		return none
	}
	c := n.comment_node()
	if c.is_line {
		return none
	}
	return c.meta_attr_index
}

fn cx_write_meta(e &Element, mut b strings.Builder) {
	// cx-core-data#82: an element without metadata (the common record) asks no
	// accessor — each one's `none` is an allocation
	if !isnil(e.meta) {
		if a := e.anchor()    {
			b.write_string(' &')
			b.write_string(a)
		}
		if m := e.merge()     {
			b.write_string(' *')
			b.write_string(m)
		}
		if id := e.id()       {
			b.write_string(' #')
			b.write_string(id)
		}
		if dt := e.data_type() {
			b.write_string('::')
			b.write_string(dt)
		}
	}
	for i, a in e.attrs {
		// #829 remainder: a meta-zone comment goes back BETWEEN the
		// attributes. Retaining it by prepending to `items` put it after all
		// of them — `[config [; c ] env=dev]` re-emitted as
		// `[config env=dev [; c ]]`, which §2.9 ("comment placement preserved
		// relative to nodes") forbids. The `[; … ]` form is self-delimiting,
		// so it composes inside the meta run exactly as it does beside any
		// inline sibling. Only comments an attribute FOLLOWS are stamped, so
		// nothing needs writing after the loop.
		for item in e.items {
			if !item.is_comment_node() {
				continue
			}
			if idx := cx_meta_zone_comment_index(item) {
				if idx == i {
					b.write_string(' [;')
					b.write_string(item.comment_node().value)
					b.write_u8(`]`)
				}
			}
		}
		// Attributes are strictly scalar (D2 / #396 ruling 1b) — the v3.5
		// BracketBody round-trip branch is gone with the body channel.
		b.write_u8(` `)
		cx_write_attr_scalar(a, mut b)
	}
}

// cx_run_comment_interleave renders a text run with its MID-RUN comments put
// back where they sat (#829, RULED: 829-1c). The run is ONE TextNode — the
// comments ride it as presentation-only `run_offset`s — so this splits the
// rendered TEXT, never the node, and the Tier-1 hash is untouched (#469).
//
// It answers `none` when the split would not round-trip, and the caller then
// keeps the historical leading placement. Two ways that happens:
//   - a fragment would need QUOTING: `'a b'` + comment + `' c'` re-parses as
//     two separate strings, not one run;
//   - a fragment would AUTO-TYPE: run `x 5` split after `x ` re-parses `5`
//     as an INT, silently changing the value's kind.
// Both are checked per fragment, so the interleave is only taken where the
// emitted bytes provably re-read as the same run.
fn cx_run_comment_interleave(run string, comments []CommentNode) ?string {
	mut cut := []int{}
	for c in comments {
		o := c.run_offset or { return none }
		if o < 0 || o > run.len {
			return none
		}
		cut << o
	}
	if cut.len == 0 {
		return none
	}
	mut frags := []string{}
	mut prev := 0
	for o in cut {
		if o < prev {
			return none
		}
		frags << run[prev..o]
		prev = o
	}
	frags << run[prev..]
	for f in frags {
		trimmed := f.trim_space()
		if trimmed.len == 0 {
			continue
		}
		// The oracle here is try_autotype, the parser's OWN function, not
		// cx_would_autotype: that one deliberately OVER-reports (its #473
		// note calls over-reporting "the safe direction" — it quotes a token
		// that would in fact stay text, e.g. a bare `e`). Over-quoting is
		// harmless when the question is "should this be quoted", but here it
		// silently costs the placement, so ask the parser what the fragment
		// actually re-reads as.
		if _ := try_autotype(trimmed) {
			return none
		}
		if cx_has_control_byte(trimmed) || cx_body_leading_sigil(trimmed)
			|| cx_text_has_boundary_quote(trimmed)
			|| trimmed.contains('[') || trimmed.contains(']')
			|| trimmed.contains('&') || trimmed.contains('\\')
			|| trimmed.contains(',') || trimmed.starts_with(':') {
			return none
		}
	}
	mut sb := strings.new_builder(run.len + 32)
	mut wrote_any := false
	for i, f in frags {
		tf := f.trim_space()
		if tf.len > 0 {
			if wrote_any { sb.write_u8(` `) }
			sb.write_string(tf)
			wrote_any = true
		}
		if i < comments.len {
			if wrote_any { sb.write_u8(` `) }
			sb.write_string(cx_emit_node_str(mk_comment_node(comments[i]), false))
			wrote_any = true
		}
	}
	return sb.str()
}

// cx_write_inline_body writes an element's INLINE body — the parts the old
// shape accumulated into `parts []string` and joined with a single space. The
// `wrote_any` flag reproduces `join(' ')` exactly, separator-before-part,
// including for a zero-length part.
fn cx_write_inline_body(items []Node, compact bool, parent_scalar_typed bool, mut b strings.Builder) {
	mut wrote_any := false
	// #829 (RULED: 829-1c): the comments a run/comment interleave consumed are
	// the ones right after its run, so the body skips up to `skip_to`. An index,
	// not a list: an empty list is an allocation per element body under the
	// collector (cx-core-data#82; a map here was one too, cx-core-data#81).
	mut skip_to := 0
	for idx, item in items {
		if idx < skip_to {
			continue
		}
		// #829 remainder: a stamped ELEMENT-META comment was already written
		// inside the meta run by cx_write_meta — emitting it here too would
		// duplicate it.
		if cx_is_meta_zone_comment(item) {
			continue
		}
		match item.kind() {
			.text_node {
				tn := item.text_node()
				// I1 W-6 + companion (owner-ruled): EVERY string is a value —
				// the empty string emits `''`, whitespace-only strings emit
				// quoted (`' '`). The old whitespace-only skip existed to hide
				// XML-import layout text; that now strips at IMPORT
				// (xml_parser.v), so anything still in the tree is a value.
				// ONE exception: a single-space TextNode BETWEEN two siblings
				// is the parser's reconstructed join space (`[p &amp; &lt;]`
				// round-trips it) — the bare spelling is canonical, so the
				// join renders it rather than a quoted `' '`.
				//
				// #1121 (TF-3): NARROWED to the positions where that premise
				// actually holds. The test was purely POSITIONAL, so it also
				// fired between two ELEMENTS — where re-parsing the joined
				// output does NOT reconstruct anything (`[p [b x] [i y]]` has
				// no text child), so the node was silently DELETED rather than
				// re-spelled. Measured both ways. The carve-out itself stands
				// exactly as ruled (W-6 companion item 10); it just no longer
				// claims a reconstruction that does not happen.
				//
				// Previously unreachable: W-6 strips every whitespace-only run
				// at XML import, and CX source cannot author a BARE one (a
				// quoted `' '` parses to a ScalarNode, which takes the arm
				// below and quotes). `xml:parse-with-opts … {whitespace:
				// :preserve}` makes it reachable — and a "preserve" that drops
				// the very node the caller asked to keep would be the defect
				// this whole campaign is about.
				if tn.value == ' ' && idx > 0 && idx < items.len - 1
					&& cx_joins_a_space(items[idx - 1]) && cx_joins_a_space(items[idx + 1]) {
					continue
				}
				if tn.value.len == 0 {
					if wrote_any { b.write_u8(` `) }
					b.write_string("''")
					wrote_any = true
					continue
				}
				// #829: gather the comments that sat INSIDE this run and put
				// them back. Falls through to the plain emit when the split
				// would not round-trip (see cx_run_comment_interleave).
				// cx-core-data#82: only a comment right after the run can sit
				// inside it, and the list is made only then (an empty list is an
				// allocation per text item under the collector)
				if idx + 1 < items.len && items[idx + 1].is_comment_node() {
					mut inner := []CommentNode{}
					mut j := idx + 1
					for j < items.len {
						nxt := items[j]
						if nxt.is_comment_node() {
							nc := nxt.comment_node()
							if _ := nc.run_offset {
								inner << *nc
								j++
								continue
							}
						}
						break
					}
					if inner.len > 0 {
						if woven := cx_run_comment_interleave(tn.value, inner) {
							if wrote_any { b.write_u8(` `) }
							b.write_string(woven)
							wrote_any = true
							skip_to = idx + 1 + inner.len
							continue
						}
					}
				}
				// #1159 — a bare run absorbs the separator an adjacent sibling
				// contributes on EITHER side, so bare is only round-trip-sound
				// when the run stands alone. See cx_body_text_run.
				if wrote_any { b.write_u8(` `) }
				cx_write_body_text_run(tn.value, cx_has_adjacent_emitted_item(items, idx), mut b)
				wrote_any = true
			}
			.scalar_node {
				sn := item.scalar_node()
				if wrote_any { b.write_u8(` `) }
				// A plain (non-atom) string scalar in mixed / untyped body
				// position quotes under the SAME bijective rule as a TextNode
				// — otherwise `cx fmt` re-parses `'CX is a '` (a string
				// ScalarNode here) and re-emits it BARE, dropping the boundary
				// spaces and oscillating quoted⇄bare. When the parent element
				// carries a disambiguating scalar `::T` head (`[zip::string
				// 90210]`), the annotation already pins the type, so the value
				// stays bare via cx_scalar.
				if !parent_scalar_typed && sn.data_type == .string_type && sn.value.is_string() {
					// #1159 — same absorbed-separator rule as the TextNode arm.
					// A QUOTED source string (`[d 'x' [a 1]]`) parses to a
					// string ScalarNode, so this is in fact the arm that
					// reproduced the non-idempotency; the two must agree or
					// they oscillate against each other.
					// written in place (cx-platform-store#99: a program's
					// `[customer [?str …]]` field is a string scalar, and its
					// quoted copy was an allocation per field of every put);
					// cx_write_body_text_run makes cx_body_text_run's decision
					cx_write_body_text_run(sn.value.string_value(), cx_has_adjacent_emitted_item(items,
						idx), mut b)
				} else if !parent_scalar_typed && cx_body_has_other_item(items, idx) {
					// cx-core-data#59: an item of a multi-item body is an unnamed
					// slot (a typed-list item), so a kind its bare image does not
					// re-type to carries the postfix ascription, as in a collection.
					b.write_string(cx_body_list_scalar(sn))
				} else {
					b.write_string(cx_scalar(sn))
				}
				wrote_any = true
			}
			.entity_ref_node {
				if wrote_any { b.write_u8(` `) }
				b.write_u8(`&`)
				b.write_string(item.entity_ref_node().name)
				b.write_u8(`;`)
				wrote_any = true
			}
			.hole_node    {
				if wrote_any { b.write_u8(` `) }
				b.write_string('\$')
				b.write_string(item.hole_node().name)
				wrote_any = true
			}
			.raw_text_node {
				if wrote_any { b.write_u8(` `) }
				b.write_string('[#')
				b.write_string(item.raw_text_node().value)
				b.write_string('#]')
				wrote_any = true
			}
			.comment_node {
			cn := item.comment_node()
			// #825: the inline body lane dropped comments outright — a
			// canonical form that cannot re-parse to the document it came
			// from, against canonical.md §1.1 ("preserves every node: …
			// comments …") and §2.9's explicit "comment placement preserved
			// relative to nodes".
			//
			// Only the BLOCK form is emitted here. `[; … ]` is
			// self-delimiting, so it composes beside any sibling on one
			// line. A LINE comment cannot: §2.9 requires `# text` to stay a
			// line comment "terminated at end of line, not converted to
			// block form", and emitting one inline would swallow every
			// following sibling into it. An element whose body carries a
			// line comment therefore takes the MULTILINE lane instead —
			// see body_has_line_comment at the caller.
			//
			// Routed through cx_emit_node_str so the spelling has ONE
			// authority shared with the multiline lane and the top level.
			//
			// #962 / R-A7 — the multiline escape hatch is NOT universal: two
			// callers reach this lane holding a LINE comment.
			// `cx_emit_eval_directive` always builds its body inline, and the
			// COMPACT element emit (`cx_emit_node_str(n, true)` — the program
			// lane's data-node render) never takes the multiline branch at
			// all. In both, cx_emit_node_str trimming the comment's trailing
			// newline — correct for a STANDALONE comment, which must render
			// bare — let the comment swallow every following sibling and the
			// closing bracket on re-parse. The newline that terminates a line
			// comment is SYNTAX, not layout, so this lane writes it
			// explicitly; the block form stays inline and self-delimiting.
			if wrote_any { b.write_u8(` `) }
			if cn.is_line {
				b.write_string('# ')
				b.write_string(cn.value)
				b.write_u8(`\n`)
			} else {
				b.write_string(cx_emit_node_str(item, compact))
			}
			wrote_any = true
		}
		.alias_node   {
				// #736: an alias reference in ELEMENT BODY position was
				// dropped outright by this lane's `else` arm — `[b [*n]]`
				// emitted `[b]`, a canonical form that cannot re-parse to
				// the document it came from. The glued `[*name]` spelling
				// is the SAME one cx_emit_node writes at top level and in
				// the MULTILINE body lane — which is exactly why `[*def]`
				// alone and `[b [*n] [c]]` always round-tripped and only
				// the inline lane lost it. It is a self-delimiting bracket
				// form, so it is safe beside any sibling on one line.
				//
				// Lossless canonical preserves aliases by contract
				// (canonical.md §1.1). STRICT canonical never reaches this
				// arm — cx_canonical_doc_text resolves anchors before it
				// emits — so no Tier-1 address depends on this line.
				if wrote_any { b.write_u8(` `) }
				b.write_string('[*')
				b.write_string(item.alias_node().name)
				b.write_u8(`]`)
				wrote_any = true
			}
			.element {
				if wrote_any { b.write_u8(` `) }
				start := b.len
				cx_emit_element(item.element(), 0, compact, mut b)
				sb_trim_trailing_nl(mut b, start)
				wrote_any = true
			}
			.block_content_node {
				if wrote_any { b.write_u8(` `) }
				b.write_string('[|')
				for bi in item.block_content_node().items {
					match bi.kind() {
						.text_node { b.write_string(bi.text_node().value) }
						.element  {
							start := b.len
							cx_emit_element(bi.element(), 0, compact, mut b)
							sb_trim_trailing_nl(mut b, start)
						}
						else {}
					}
				}
				b.write_string('|]')
				wrote_any = true
			}
			.interpolation_node {
				if wrote_any { b.write_u8(` `) }
				b.write_string('[?=')
				b.write_string(item.interpolation_node().expr)
				b.write_u8(`]`)
				wrote_any = true
			}
			.eval_directive_node {
				if wrote_any { b.write_u8(` `) }
				start := b.len
				cx_emit_eval_directive(item.eval_directive_node(), 0, true, mut b)
				sb_trim_trailing_nl(mut b, start)
				wrote_any = true
			}
			.pi_node {
				// #1108 (audit F7): the inline body lane dropped processing
				// instructions outright, so `<r>a<?pi d?>b</r>` imported as
				// `[r a b]` while `<r><a/><?pi d?><b/></r>` — the SAME node,
				// with element siblings instead of text — kept it. Loss that
				// depends on what a node's SIBLINGS are is the least
				// debuggable kind. canonical.md §1.1 and §2.9 preserve PIs by
				// contract, exactly as they do the comments beside them.
				//
				// `[?target data]` is a self-delimiting bracket form, so it
				// composes beside any sibling on one line — the same argument
				// that makes the block comment form safe in this lane.
				if wrote_any { b.write_u8(` `) }
				cx_emit_pi(item.pi_node(), 0, true, mut b)
				wrote_any = true
			}
			.sequence_node {
				if wrote_any { b.write_u8(` `) }
				cx_write_sequence_inline(item.sequence_node(), compact, mut b)
				wrote_any = true
			}
			.array_node    {
				if wrote_any { b.write_u8(` `) }
				cx_write_array_inline(item.array_node(), compact, mut b)
				wrote_any = true
			}
			.map_node      {
				if wrote_any { b.write_u8(` `) }
				cx_write_map_inline(item, compact, mut b)
				wrote_any = true
			}
			.iterator_node {
				if wrote_any { b.write_u8(` `) }
				cx_write_sequence_inline(iterator_to_sequence(item.iterator_node()), compact, mut b)
				wrote_any = true
			}
			.path_node {
				// a PathNode child is its terse form (canonical.md §2.12); the
				// inline lane dropped it, so [a $u/email] emitted [a] and two
				// elements differing only in the path shared an address
				// (cx-core-data#10)
				if wrote_any { b.write_u8(` `) }
				b.write_string(render_path(*item.path_node()))
				wrote_any = true
			}
			else {}
		}
	}
}

fn cx_text_needs_quote(s string) bool {
	// https://github.com/cx-home/cx-platform-store/issues/29: a run of plain
	// bytes answers in one pass — every clause below but cx_would_autotype needs
	// a byte cx_text_is_plain_run refuses, so it is the whole answer
	if cx_text_is_plain_run(s) {
		return cx_would_autotype(s)
	}
	return cx_text_needs_quote_clauses(s)
}

// cx_text_needs_quote_clauses is cx_text_needs_quote's every clause, asked in turn.
fn cx_text_needs_quote_clauses(s string) bool {
	// I1 W-6: the empty string has no bare image — it must quote (`''`)
	// everywhere or it vanishes from the emitted body.
	return s.len == 0 || s.starts_with(' ') || s.ends_with(' ')
		|| s.contains('  ') || cx_has_control_byte(s)
		|| s.contains('[') || s.contains(']') || s.contains('&')
		|| s.contains('\\')
		|| s.contains(',')               // a bare comma is the array signal (§9)
		|| s.starts_with(':')
		|| cx_body_leading_sigil(s)       // `+tls` / `-debug` / `*a` / `@r` …
		// cx-core-data#4 (RULED: STREAM-1): a `#` at a token start opens a line
		// comment, so `a #` written bare lost the rest of the document
		|| s.starts_with('#') || s.contains(' #')
		|| cx_text_leads_with_attr_name(s) // `a=b` would re-read as an ATTRIBUTE
		|| cx_text_has_boundary_quote(s)
		|| cx_would_autotype(s)
		|| cx_text_has_structure_token(s)
		|| cx_text_reads_as_typed_list(s)
}

// cx_text_is_plain_run answers whether s is non-empty, its first byte is a
// letter, a digit, `.`, `_` or a byte of a multi-byte character, and every other
// byte is one of those or `-`, `+`, `:`, `/`. Such a run has no space, control
// byte, bracket, `&`, `\`, `,`, `#`, `=`, quote, `{`, `$` or `(`, and does not
// lead with a sigil or `:`, so of cx_text_needs_quote's clauses only
// cx_would_autotype can answer true for it (cx_text_needs_quote_plain_test.v
// holds the two answers equal).
fn cx_text_is_plain_run(s string) bool {
	if s.len == 0 {
		return false
	}
	c0 := s[0]
	if !(c0.is_letter() || c0.is_digit() || c0 == `.` || c0 == `_` || c0 >= 0x80) {
		return false
	}
	for i := 1; i < s.len; i++ {
		c := s[i]
		if c.is_letter() || c.is_digit() || c >= 0x80 || c == `.` || c == `_` || c == `-`
			|| c == `+` || c == `:` || c == `/` {
			continue
		}
		return false
	}
	return true
}

// cx_text_reads_as_typed_list — cx-core-data#59 (RULED: STREAM-1): a run of two
// or more tokens each of which is a typed-list item (a number, a date, a bool,
// a postfix-ascribed `0x41ff::bytes` …) re-reads as that many discrete typed
// items (§9 [L25a/b]), never as the text it was: the text '1 2' was written
// bare and came back as the ints 1 and 2. The writer asks the reader's own
// classifier, typed_list_body_at, over the run as a body.
fn cx_text_reads_as_typed_list(s string) bool {
	if !s.contains(' ') {
		return false
	}
	mut src := []u8{cap: s.len + 1}
	src << s.bytes()
	src << `]`
	return typed_list_body_at(src, 0, false)
}

// cx_text_has_structure_token — cx-private#1803 item 1 (RULED: STREAM-1): a
// token of the run that opens with `{`, `(` or `$` re-reads as a map literal,
// a sequence literal or a hole (lexicon §9: those are discrete structure
// tokens in an element body, ASP-3 and [L78]), never as the text it was — the
// text '{"a":"b"}' came back from the canonical writer as the map {a: b}, so
// a store keyed it over the wrong bytes and returned a map for the string.
//
// A `(` opens a SEQUENCE only when its group is empty (whitespace allowed) or
// holds a comma before the first `)` — `(1, 2)`, `()`, `( )`, `(x,)`; `(x)`,
// `(1 2)` and prose such as `(§4.4)` stay text in a run. The writer asks the
// reader's own lookahead, sequence_literal_at_paren, rather than a copy.
fn cx_text_has_structure_token(s string) bool {
	for i := 0; i < s.len; i++ {
		if !(i == 0 || s[i - 1] == ` `) {
			continue
		}
		if s[i] == `{` || s[i] == `$` {
			return true
		}
		// The reader's single home of the rule decides (cx-core-data#58): a
		// second copy here took only `()` as the empty sequence, and the reader
		// skips whitespace first, so text '( )' was written bare and re-read as
		// the empty sequence.
		if s[i] == `(` && sequence_literal_at_paren(s.bytes(), i) {
			return true
		}
	}
	return false
}

// cx_text_leads_with_attr_name reports whether the bare image of `s` would
// re-read as an ATTRIBUTE instead of the string it is: a name run followed
// immediately by `=`, which is exactly the attribute opener the element head
// scans for. `canonical.md` §2.3 puts `=` outside the BareChar-eligible set
// (no whitespace, `[`, `]`, `=`, `'`, `"`) and this is the half of that
// sentence body and array-item position never implemented — #1263 restored it
// for attribute-VALUE position (a bracket-led value) and left these two.
//
// Measured, and deliberately no wider than the sentence needs. Bare
// `[c a=b]` re-read as the element `c` with the ATTRIBUTE `a`, `[c item=]`
// did not re-read at all (`expected token`), and `[c ['a=b', 'item=']]`
// canonicalized to `[c [a [=b, item=]]]` — three documents whose `cx:hash`
// over the parsed value and over its own canonical text disagreed, which is a
// broken content address, not a cosmetic quirk.
//
// The rule is LEADING-only because that is where the ambiguity is: a `=` the
// element head never reaches is ordinary text. `=item` (no name before the
// `=`), `1=2` and `/x=1` (no name START), `é=b` (the name set is ASCII),
// `a =b` and `the width = 100` (the run is already open when the `=` arrives)
// and a mid-run `a b=c` all re-read as the same string and keep their bare
// image — and therefore their Tier-1 address. `a.b=c`, `a-b=c`, `a_b=c` and
// `a:b=c` DO quote: `is_name_char` folds `.`, `-`, `_` and `:` into the name,
// so each of those images opens an attribute too.
fn cx_text_leads_with_attr_name(s string) bool {
	if s.len < 2 || !is_name_start(s[0]) {
		return false
	}
	mut i := 1
	for i < s.len && is_name_char(s[i]) {
		i++
	}
	return i < s.len && s[i] == `=`
}

fn cx_quote_text_if_needed(s string) string {
	if !cx_text_needs_quote(s) { return s }
	return cx_choose_quote(s)
}

// cx_text_body_string is the BODY-POSITION quoting authority for a TEXT node —
// `cx_body_text_run`'s rule, exposed so the program RESULT renderer shares it
// (RULED: 1566-c, #1566). It quotes only what a bare run would not round-trip;
// everything else stays bare, which is what makes `cx FILE` and
// `cx --from=cx --to=cx FILE` answer the same bytes for the same document —
// `code.md` §1.3's "a pure data resource evaluates to itself", in the writer.
// Two copies of this rule is what #1566 was.
//
// `has_adjacent_sibling` is NOT a convenience parameter and a caller passing
// `false` for every item re-opens the defect `cx_body_text_run` documents: a
// bare run beside an emitted sibling ABSORBS the separating space on re-read
// (`[d [a 1] x]` reads text `' x'`), so the round-trip the bare spelling is
// chosen for does not hold. Measured while wiring this helper: with the flag
// hard-wired false, `[delegation 'd-1' [tenant 'acme']]` came back as
// `[delegation 'd-1 ' …]` across a store reopen, and `[r 'a' &custom; 'b']`
// collapsed to ONE prose run. The caller answers it the way
// `cx_has_adjacent_emitted_item` does — any other item that is emitted.
pub fn cx_text_body_string(s string, has_adjacent_sibling bool) string {
	return cx_body_text_run(s, has_adjacent_sibling)
}

// cx_array_item_string is the ARRAY-LITERAL-item quoting authority for a
// string payload — `cx_write_array_item_literal`'s rule, exposed so the
// program result renderer's `[a, b]` arm shares it (RULED: FE-7, #1148).
// Array position is stricter than sequence / map-value position: a bare
// NAME re-opens the element-head disambiguation (`[web, prod]`), so it
// quotes where `cx_collection_string` would go bare. See
// `cx_write_array_item_literal` for why the two predicates are independent.
pub fn cx_array_item_string(s string) string {
	if cx_is_bare_name(s) || cx_array_item_needs_quote(s) {
		return cx_choose_quote(s)
	}
	return s
}

// cx_has_control_byte reports whether `s` carries any C0 control byte
// (U+0000–U+001F, which includes LF / CR / tab) or DEL (U+007F). Such a
// value must take a quoted form so the §2.4 escape pass makes every control
// character visible in the canonical bytes (I1 L15 / W-12).
fn cx_has_control_byte(s string) bool {
	for i := 0; i < s.len; i++ {
		if s[i] < 0x20 || s[i] == 0x7f {
			return true
		}
	}
	return false
}

// cx_collection_string renders a STRING payload in map-value / sequence-item
// position (#473). Beyond the element-body rule (cx_text_needs_quote — which
// carries the would-autotype protection: number / float / bool / null / atom /
// date / datetime / duration / period / bigint / hex shaped strings quote so
// the text lane re-imports them as strings), a collection item must also
// quote when the bare image would derail the COLLECTION re-parse: any quote
// char (a mid-token `'` is safe bare prose in element-body position — core
// 035 — but opens quoted text in `{k: it's}`), or a closer that ends the
// collection early (`}` / `)`). Applied to BOTH TextNode and string-
// ScalarNode payloads so a CX-authored value and the same value imported
// from JSON/YAML canonicalize identically (the idempotency fixpoint).
// cx_collection_bare_safe reports whether a STRING may render BARE in
// collection-ITEM position — a `{k: v}` map value or a `(…)` sequence item —
// and re-read as THE SAME STRING in BOTH readings (#831, RULED: 831-1a′).
//
// The old rule computed "safe" for the DATA reading alone, and that is where
// it broke: `is_name_char` folds `.` and `:` into a name and a single interior
// SPACE is legal body text, so the canonical form emitted `{k: a b}`,
// `{k: a.b}`, `{k: https://a.com}` — none of which the PROGRAM reader can read
// back (`expected ':' after map key`). That is lexicon [L11]'s ONE DELIBERATE
// NAME-CHAR MODE FORK showing through a canonical form: the program lexer
// continues names with `is_ident_part`, which excludes `.`/`:`. Canonical text
// that only half the language can read is not canonical, so the safe set is
// the INTERSECTION of the two readings:
//
//   - the first byte is a name START (a leading `/` reads as a path —
//     `//variant`, `/a/b` — and a leading sigil is already excluded below);
//   - every later byte is an `is_ident_part` char or `/` (`a/b` verified to
//     round-trip to the same STRING through the program reading; `a.b` and
//     `a:b` do not).
//
// Array-literal position was never affected: cx_write_array_item_literal
// already applies a stricter boundary predicate, which is exactly why arrays
// are the one collection position where the two lanes always agreed.
//
// #983: that independence is load-bearing, not incidental. This predicate
// says NOTHING about the array emitter — array position asks a different
// question (does the image re-read as the same item?): a STRING item is always
// quoted there and a TEXT item answers cx_is_bare_name / cx_array_item_needs_quote
// (cx-core-data#4; the note on cx_write_array_item_literal).
pub fn cx_collection_bare_safe(s string) bool {
	if s.len == 0 || !is_name_start(s[0]) {
		return false
	}
	for i := 1; i < s.len; i++ {
		if !is_ident_part(s[i]) && s[i] != `/` {
			return false
		}
	}
	return true
}

pub fn cx_collection_string(s string) string {
	if cx_text_needs_quote(s) || !cx_collection_bare_safe(s) {
		return cx_choose_quote(s)
	}
	return s
}

// cx_collection_bare_item_is_string is the READ side of the SAME rule
// (#1420, RULED: 831-1a′). R6 says the bare image "must re-read as the same
// STRING in BOTH readings"; the emitter half landed with the 831-1a′
// addendum and the reader half did not, so `('staff','admins')` canonicalized
// to `(staff, admins)` and came back as ONE coalesced text run — the premise
// R6 rests on was false in the tree, and a `groups` claim persisted through a
// store re-read decided authz on the wrong value (#1420's product surface).
//
// So: a BARE collection item (a `(…)` item, a `{k: v}` value) whose image is
// in the bare-safe set reads as a STRING SCALAR in both readings — the same
// value a quoted `'staff'` reads as, which is what "re-reads as the same
// string" means. The emitter is UNCHANGED (`cx_collection_string` above still
// renders that string bare), so every content address is unchanged.
//
// The two positions R6 governs elsewhere are OUT of scope and unchanged: an
// element-BODY bare word stays a text run (R4 — the bare form loses its
// separator to the next sibling), and an ARRAY-literal item keeps its own
// stricter boundary predicate (R3 — a bare NAME there re-opens the
// element-head disambiguation, so the emitter quotes it and the reader never
// sees one from our own output).
pub fn cx_collection_bare_item_is_string(s string) bool {
	return cx_collection_bare_safe(s)
}

// cx_body_leading_sigil reports whether a bare-emitted body text would be
// re-lexed as a NON-text token because of its first character. At a body /
// head item boundary these sigils introduce structure rather than prose:
// `+`/`-` (retired boolean-flag sigils — grammar [55b]), `*` (alias), `@`
// (body @id ref), `#` (line comment), `%` (PE reference), `$` (binding ref),
// and the collection / grouping openers+closers `( ) { } =`. A string whose
// value starts with one of these MUST be quoted or `cx fmt` would emit syntax
// the parser then rejects or re-reads as a different node (e.g. `[code '+tls']`
// → bare `[code +tls]` → "retired flag sigil"). `[`/`]`/`&`/`:`/quotes are
// already covered by the caller's checks. NOTE: `$`/`%`/`=`/parens are NOT in
// the set — `$v`/`%x` are program binding/PE references and grouping is opened
// by `(`/`{` which begin a structured value, not prose; a data text run that
// genuinely starts with `(`/`{` is rare and the collection openers are handled
// by the parser's structural dispatch, so quoting only the unambiguous prose-
// breaking sigils avoids mangling embedded program expressions (e.g. the
// `[in $v //variant]` body of a `[?for]`).
fn cx_body_leading_sigil(s string) bool {
	if s.len == 0 { return false }
	// I1 row 9 (L78): `$` joins the set — a bare `$name…` body image
	// re-parses as a variable HOLE (or hole + prose), so a STRING whose
	// image is $-leading must quote ('$x' is the string; $x is the hole).
	// Directive interiors ([?for [in $v …]]) are unaffected: directives
	// preserve their source verbatim and never ride this lane.
	return s[0] in [`+`, `-`, `*`, `@`, `#`, `$`]
}

// cx_text_has_boundary_quote reports whether a bare-emitted body text
// would re-open a quoted string on re-parse. A `'` or `"` at the start of
// a body item — position 0 or immediately after whitespace — is parsed as
// a quoted-string opener (parse_body boundary rule), so the value must be
// wrapped to survive a round-trip. A mid-token quote (a contraction such
// as `it's`, or `Bob's`) is literal bare prose and stays unquoted — see
// conformance core 035-apostrophe-in-bare-prose.
fn cx_text_has_boundary_quote(s string) bool {
	for i := 0; i < s.len; i++ {
		c := s[i]
		if c == `'` || c == `"` {
			if i == 0 { return true }
			pc := s[i - 1]
			if pc == ` ` || pc == `\t` || pc == `\n` || pc == `\r` {
				return true
			}
		}
	}
	return false
}

pub fn cx_choose_quote(s string) string {
	mut b := strings.new_builder(s.len + 6)
	cx_write_choose_quote(s, mut b)
	return b.str()
}

// cx_write_choose_quote writes cx_choose_quote(s) into `b` (cx-core-data#82: the
// writer's text items quote in place, without a string per piece).
fn cx_write_choose_quote(s string, mut b strings.Builder) {
	// `'` unless the value holds one and no `"`
	delim := if s.contains("'") && !s.contains('"') { u8(`"`) } else { u8(`'`) }
	// Both quote styles present → single-quoted with the `\'` escape
	// (canonical.md §2.3 "Both" row: the disambiguating tiebreak — the `"`
	// needs no escape inside `'…'`). I1 identity epoch, owner-ruled L16
	// (W-13): the data lane converges on this rule, so the render and data
	// lanes emit ONE spelling per value. Triquote is NEVER emitted (L17 /
	// W-2) — multiline and control-bearing content escapes per §2.4 inside
	// the ordinary quoted forms, so no verbatim container is needed.
	b.write_u8(delim)
	cx_escape_quoted_to(s, delim, mut b)
	b.write_u8(delim)
}

// cx_choose_quote_render is the programs-render lane's quote chooser
// (code.render_canonical → choose_render_quote delegates here so the escape
// rules live in one place). Since the I1 L16 ruling the two lanes share one
// rule — this is now a thin alias kept for the render call-site's name.
pub fn cx_choose_quote_render(s string) string {
	return cx_choose_quote(s)
}

// cx_write_choose_quote_render writes cx_choose_quote_render(s) into `b`, with no string for the
// quoted value (cx-core-code#422: render_canonical quoted every string attribute of a
// 12,000-child element into a string of its own)
pub fn cx_write_choose_quote_render(s string, mut b strings.Builder) {
	cx_write_choose_quote(s, mut b)
}

// cx_escape_quoted escapes the content of a single/double-quoted CX string
// scalar so it round-trips through the parser's escape decode (lexicon.ebnf §5
// [L32], canonical.md §2.4). The decode is LENIENT: a backslash followed by a
// byte that is NOT a recognized escape initial is kept verbatim (both bytes),
// so regex patterns such as `\d` / `\.` / `\w` survive without doubling.
// Therefore a literal backslash is doubled ONLY when it would otherwise be
// consumed as the start of a recognized escape (`\ ' " n r t u U`), it is the
// final byte (where it would pair with the closing delimiter), or the byte
// after it is itself WRITTEN as an escape — a control byte (`\n`, `\r`, `\t`,
// `\u00xx`) or the delimiter — whose own leading backslash would otherwise
// pair with this one on re-read (#1769: `x \<LF> y` wrote `'x \\n y'`, which
// reads back as backslash-n; `cx fmt` declined CXER0301). The decision is made
// on the EMITTED byte that follows, not the raw one. The active
// delimiter byte, if present in the content, is backslash-escaped. This is the
// minimal re-escape that makes parse(emit(x)) ≡ x (conversions.md §1) without
// churning the verbatim regex surface. Triple-quoted emission does NOT use this
// pass — its content is verbatim.
pub fn cx_escape_quoted(s string, delim u8) string {
	mut out := strings.new_builder(s.len + 4)
	cx_escape_quoted_to(s, delim, mut out)
	return out.str()
}

// cx_escape_quoted_to writes cx_escape_quoted(s, delim) into `out`.
fn cx_escape_quoted_to(s string, delim u8, mut out strings.Builder) {
	for i := 0; i < s.len; i++ {
		c := s[i]
		if c == `\\` {
			if i + 1 >= s.len || cx_is_escape_initial(s[i + 1])
				|| cx_escape_emits_backslash(s[i + 1], delim) {
				out << `\\`
				out << `\\`
			} else {
				out << c
			}
		} else if c == delim {
			out << `\\`
			out << c
		} else if c == `\n` {
			// §2.4 (I1 L15 / W-12): control characters are EMITTED as escapes
			// — quoted canonical text never carries raw control bytes, so the
			// same value has one spelling and Windows/Unix line-ending
			// differences are visible in the bytes (W-25).
			out << `\\`
			out << `n`
		} else if c == `\r` {
			out << `\\`
			out << `r`
		} else if c == `\t` {
			out << `\\`
			out << `t`
		} else if c < 0x20 || c == 0x7f {
			// Other C0 controls and DEL: \u00xx, lowercase hex (matching the
			// §2.5 lowercase-hex convention).
			out << `\\`
			out << `u`
			out << `0`
			out << `0`
			hi := c >> 4
			lo := c & 0xf
			out << if hi < 10 { `0` + hi } else { `a` + (hi - 10) }
			out << if lo < 10 { `0` + lo } else { `a` + (lo - 10) }
		} else {
			out << c
		}
	}
}

// cx_escape_emits_backslash reports whether `cx_escape_quoted` writes the raw
// byte `c` as an escape that begins with a backslash: the active delimiter,
// LF, CR, TAB, any other C0 control, and DEL. A literal backslash before such
// a byte must be doubled, or the two backslashes re-read as one escaped
// backslash (#1769).
fn cx_escape_emits_backslash(c u8, delim u8) bool {
	return c == delim || c < 0x20 || c == 0x7f
}

// cx_is_escape_initial reports whether `c` is the byte that, when it follows a
// backslash, forms one of the recognized escape sequences in lexicon §5 [L32]
// (`\\ \' \" \n \r \t \uXXXX \UXXXXXXXX`).
fn cx_is_escape_initial(c u8) bool {
	return c == `\\` || c == `'` || c == `"` || c == `n` || c == `r` || c == `t`
		|| c == `u` || c == `U`
}

// cx_attr_scalar renders a scalar-valued attribute to its canonical CX
// surface token `name…=value` (no leading space). It is the single source
// of truth for typed-attribute emission (D3), shared by the element-attr
// and eval-directive emit paths. Forms, in priority order:
//   • bare `@id` reference                          → `name=@id`
//   • atom                                          → `name=:click`  (sigil)
//   • auto-recoverable type (int/float/bool/date/datetime) → `name=value` (bare;
//     the lexical form re-types it on XML→CX import, no sidecar needed)
//   • a type the lexical form can't recover (u16/i32/f32/decimal/bigint/bytes)
//                                                    → `name::T=value`  (glued)
//   • explicit / default string                     → `name=value`, quoting when
//     the value would otherwise auto-type (`code='007'`)
pub fn cx_attr_scalar(a Attribute) string {
	name_part, val_part := cx_attr_scalar_parts(a)
	return '${name_part}=${val_part}'
}

// cx_write_attr_scalar writes cx_attr_scalar(a) into `b`. A plain string
// attribute (no reference, no ascription, no metadata: a record's `id='5'`) is
// written in place — its name, `=`, and its value bare or quoted by the one
// decision cx_attr_scalar_parts makes — without the scratch strings
// (cx-platform-store#99: the interpolated `name=value` and its quoted copy, per
// attribute of every put); any other attribute takes cx_attr_scalar.
fn cx_write_attr_scalar(a Attribute, mut b strings.Builder) {
	if a.is_ref || a.has_dtype || !isnil(a.meta) || !a.value.is_string() {
		b.write_string(cx_attr_scalar(a))
		return
	}
	cx_write_attr_string(a.name, a.value.string_value(), mut b)
}

// cx_write_attr_string writes `name=` and a string attribute's value as the canonical text
// spells it: bare, or in the quote that reads back as the same string. cx_write_attr_scalar's
// string arm, and the text lane of cx_text_hash (hash_stream.v, cx-core-code#422), which writes
// an attribute it read without a tree — one rule for both.
fn cx_write_attr_string(name string, s string, mut b strings.Builder) {
	b.write_string(name)
	b.write_u8(`=`)
	if cx_would_autotype(s) {
		cx_write_choose_quote(s, mut b)
		return
	}
	match cx_attr_quote_kind(s) {
		0 {
			b.write_string(s)
		}
		1 {
			cx_write_choose_quote(s, mut b)
		}
		else {
			b.write_u8(`'`)
			cx_escape_quoted_to(s, `'`, mut b)
			b.write_u8(`'`)
		}
	}
}

// cx_attr_scalar_parts is the implementation behind `cx_attr_scalar`,
// split into the two sides of the `=`: the NAME side (which carries any
// glued `::T` type annotation) and the VALUE side. `cx_attr_scalar` is
// exactly `name_part + '=' + val_part`.
//
// The split exists so an emitter with a different LAYOUT — the format
// module's pretty / diff-friendly forms, which pad between the `=` and
// the value for :attribute-alignment — can reuse this one type-aware
// value decision instead of re-deriving it from the `ScalarValue` union
// alone. That union cannot express the string-carried kinds (decimal,
// bigint, atom, date, datetime, duration, period all park their verbatim
// CX image in a `string` and ride their type on `data_type`), so a
// value-only match reads every one of them as a string and quotes it —
// the #978 round-trip defect (RULED: CO-3). One decision, one place.
pub fn cx_attr_scalar_parts(a Attribute) (string, string) {
	val_str := a.str_value()
	if a.is_ref {
		return a.name, '@${val_str}'
	}
	if dt := a.data_type() {
		if dt == 'atom' {
			// The atom name is stored bare; the `:` sigil is the canonical
			// surface and round-trips losslessly, so atoms keep it rather
			// than the glued `::atom=` form.
			return a.name, ':${val_str}'
		}
		if dt == 'string' {
			v := if cx_would_autotype(val_str) { cx_choose_quote(val_str) } else { cx_quote_attr_if_needed(val_str) }
			return a.name, v
		}
		if type_name_is_auto_recoverable(dt) {
			return a.name, cx_quote_attr_if_needed(val_str)
		}
		// I1 stream 11 (L45 + ruling 2b): bigint AND decimal drop the
		// annotation exactly when the bare image re-types the same kind on
		// its own — over-i64 bigints auto-promote ([L20]); fixed-point
		// fractions ARE decimals (2b). Integral-image values keep the
		// glued form (bare would re-type int — a different kind).
		if dt == 'bigint' || dt == 'decimal' {
			want := if dt == 'bigint' { ScalarType.bigint_type } else { ScalarType.decimal_type }
			if re := try_autotype(val_str) {
				if re.data_type == want {
					return a.name, val_str
				}
			}
		}
		// Sized numerics / decimal / small bigint / bytes — no self-evident
		// lexical form, so carry the glued annotation.
		return '${a.name}::${dt}', cx_quote_attr_if_needed(val_str)
	}
	v := if cx_would_autotype(val_str) { cx_choose_quote(val_str) } else { cx_quote_attr_if_needed(val_str) }
	return a.name, v
}

pub fn cx_would_autotype(s string) bool {
	// https://github.com/cx-home/cx-platform-connector/issues/55 (P6): the first byte decides
	// a run no shape can type. Every shape try_autotype reads begins with a digit, a sign,
	// `.` (a float `.5`), `:` (an atom) or is one of the three words: hex and the radix ints
	// begin `0` or a sign, a decimal int, float, date, date-time, time and span a digit or a
	// sign (strip_underscores refuses a leading `_`, so the cleaned run begins with the same
	// byte). Any other first byte answers no for the words' sake alone — a long letter-led
	// run is no longer walked about five times (the space test, the underscore copy, the
	// `.`/`e`/`E` tests, the temporal tests) to learn it.
	if s.len > 0 {
		c := s[0]
		if !(c.is_digit() || c == `-` || c == `+` || c == `.` || c == `:`) {
			return s == 'true' || s == 'false' || s == 'null'
		}
		// step 2: a run led by a digit, a sign or `.` is read once, forward, while a shape
		// can still take it — a digit-led hex digest or base64 run (an id, a hash) stops at its
		// first letter no shape reads instead of taking the walks below. A hex prefix types
		// whatever follows it, so it answers first (the space test is the old first test).
		if s.starts_with('0x') || s.starts_with('0X') || s.starts_with('-0x') || s.starts_with('-0X') {
			return !s.contains(' ')
		}
		if c != `:` {
			mut live := u8(7)
			for i in 0 .. s.len {
				live &= cx_autotype_shape_bits(s[i])
				if live == 0 { return false }
			}
		}
	}
	if s.contains(' ') { return false }
	if s.starts_with('0x') || s.starts_with('0X')
		|| s.starts_with('-0x') || s.starts_with('-0X') { return true }
	// cx-private#1819 §16: a binary / octal int image re-reads as an int.
	if _ := radix_int_value(s) { return true }
	if s == 'true' || s == 'false' || s == 'null' { return true }
	// cx-core-data#81: parse_int answers the empty string (0) and a string
	// that begins with a digit, after one optional sign; its refusal of any
	// other string builds an error message, so it is not asked
	// cx-core-data#82: nor about one with a byte past the sign that is no digit
	// and no `_` (`12.5`, a date, a date-time), which it refuses the same way
	if s.len == 0 || s[0].is_digit() || (s.len > 1 && (s[0] == `-` || s[0] == `+`) && s[1].is_digit()) {
		if cx_digits_or_underscores(s) {
			if _ := s.parse_int(10, 64) { return true }
		}
	}
	// #473: align with try_autotype's full shape set — a bare image that
	// re-parses as ANY typed scalar must count, or a string payload with
	// that shape silently type-flips through the CX text lane.
	//   • over-i64 decimal ints auto-promote to bigint ([L20]/D-H) and
	//     underscore-grouped numerics type after strip_underscores. (The
	//     leading-zero `007` class stays covered by parse_int above:
	//     over-reporting quotes a token that would stay text — the safe
	//     direction, and the long-standing surface.)
	if cleaned := strip_underscores(s) {
		if is_v34_decimal_int(cleaned) { return true }
		// a float or decimal is the READER's shape (is_float_token_shape, the
		// lexicon [L20b] mantissa and exponent), never strconv.atof64's: atof64
		// leniently accepts `e5`, `e-1`, `.e1`, `1e`, a lone `e` or `.`, which the
		// reader reads as text, so the writer quoted a text it should write bare
		// and the text had two images (canonical.md §2.3; cx-core-data#28;
		// RULED: STREAM-1)
		if (cleaned.contains('.') || cleaned.contains('e') || cleaned.contains('E'))
			&& is_float_token_shape(cleaned) {
			return true
		}
	}
	if is_datetime(s) { return true }
	if is_date(s) { return true }
	//   • a time of day [L24a] (cx-private#1876): `07:32:00`.
	if is_time(s) { return true }
	//   • duration / period spans ([L25]/[L26]): `1h30m`, `100ms`, `3mo`.
	if _ := temporal_span_kind(s) { return true }
	//   • atom literals ([L40]): `:click`. The reserved `:true`/`:false`/
	//     `:null` are rejected by the auto-typer and re-parse as text.
	if s.len >= 2 && s[0] == `:` && is_atom_pattern_name(s[1..]) {
		name := s[1..]
		if name != 'true' && name != 'false' && name != 'null' { return true }
	}
	return false
}

// cx_autotype_shape_bits names the shape families a byte can stand in, anywhere in a
// digit-, sign- or `.`-led run (https://github.com/cx-home/cx-platform-connector/issues/55 P6):
// 1 the numbers — a decimal int, `_`-grouped, a float (`.` `e` `E` and the signs), a binary or
// octal int (`b` `B` `o` `O`); 2 the temporals — a date, a date-time with its `T`, fraction,
// `Z` or `±HH:MM` zone, a time of day; 4 the spans — integer and unit terms (`ns` `us` `ms` `s`
// `m` `h` `d` `w`, `mo` `y`) after one sign. Each family's set holds every byte any of its
// shapes reads, so a byte outside all three sets means no shape takes the run.
@[inline]
fn cx_autotype_shape_bits(c u8) u8 {
	if c >= `0` && c <= `9` {
		return 7
	}
	return match c {
		`+`, `-` { 7 }
		`.` { 3 }
		`_`, `e`, `E`, `b`, `B`, `O` { 1 }
		`o` { 5 }
		`T`, `:`, `Z` { 2 }
		`n`, `s`, `u`, `m`, `h`, `d`, `w`, `y` { 4 }
		else { 0 }
	}
}

// cx_digits_or_underscores reports whether every byte of `s` after one leading
// sign is a decimal digit or `_` — the only bytes strconv's base-10 parse_int
// reads; any other byte makes it refuse.
fn cx_digits_or_underscores(s string) bool {
	mut i := if s.len > 0 && (s[0] == `-` || s[0] == `+`) { 1 } else { 0 }
	for i < s.len {
		if !(s[i].is_digit() || s[i] == `_`) {
			return false
		}
		i++
	}
	return true
}

fn cx_quote_attr_if_needed(s string) string {
	return match cx_attr_quote_kind(s) {
		0 { s }
		1 { cx_choose_quote(s) }
		else { "'" + cx_escape_quoted(s, `'`) + "'" }
	}
}

// cx_attr_quote_kind is cx_quote_attr_if_needed's decision (cx-platform-store#99:
// one decision, read by the string lane and by the in-place writer): 0 bare, 1
// cx_choose_quote, 2 single quotes around cx_escape_quoted(s, `'`).
fn cx_attr_quote_kind(s string) int {
	// Control-bearing values (newline / CR / tab / other C0 / DEL) take a
	// quoted form and the §2.4 escape pass renders every control character
	// as its escape — the attr stays single-line and canonical never emits
	// triquote (I1 rulings L15+L17; the old verbatim-triquote AttValue
	// branch is gone with the epoch).
	if cx_has_control_byte(s) {
		return 1
	}
	// #563: quote-bearing values MUST go through the shared chooser +
	// escape pass — a verbatim `'…'` wrap around an embedded `'` emits
	// text that re-parses as a different document, or fails to parse at
	// all.
	if s.contains("'") || s.contains('"') {
		return 1
	}
	// The remaining quoted wraps still need the minimal backslash
	// re-escape: a `\n`-shaped byte pair inside `'…'` decodes as an
	// escape on re-parse (lenient decode, §2.4), so `C:\new dir` would
	// otherwise round-trip into a literal newline.
	if s.contains(' ') || s.len == 0 {
		return 2
	}
	// bare `@id` at attribute-value position is a syntactic
	// reference. A literal string starting with '@' must be quoted to
	// preserve the round-trip distinction between is_ref=true (emit as
	// `@id` via cx_write_meta's is_ref branch) and is_ref=false (emit
	// here, must NOT look like a reference token).
	if s.len > 0 && s[0] == `@` {
		return 2
	}
	// a string value of the form `:NAME` would re-parse as an
	// atom literal on round-trip; quote it to preserve the string kind.
	// (Applies symmetrically with the @id case above.) Reserved-name
	// strings (`:true` / `:false` / `:null`) follow the same rule — the
	// auto-typer rejects them as atoms, but the surface text still
	// looks atom-shaped and must be quoted.
	// any other `:`-led value is refused by the reader as the retired colon-typed
	// attribute value (`v=:ok=1`), so it quotes too (cx-core-data#4)
	if s.len > 0 && s[0] == `:` {
		return 1
	}
	// #1263: the bracket set. `[` and `]` are the element-head delimiters, so
	// a bare value carrying either one truncates the document rather than
	// re-typing a value — `has=a]b` closes `[check` at the `]`, and `has=a[b`
	// opens a child that never closes. `(` and `{` are the collection openers,
	// which the DATA reader refuses in attribute position outright (D2,
	// cx-err:E211, conformance/core.cxd 037-041a) — but ONLY in first
	// position, so `a(b` and `a{b` stay bare and their addresses do not move.
	//
	// This is the WRITE side of that same family: the reader refuses a
	// bracket-opened attribute value, so the writer must never produce one.
	// Until now it did, and canonical is the identity — `cx hash FILE` and
	// `[$cx:hash [$cx:parse …]]` answered differently for one document, which
	// is a broken content address, not a cosmetic quirk.
	//
	// Measured, and deliberately no wider: `#`, `$`, `&`, `;`, `!`, `*`, `<`,
	// `|`, `%`, `^`, `?`, `/`, `,`, `=`, a trailing `)` and a mid-value `)`,
	// `}`, `(`, `{` all round-trip bare. The numeric / `true` / `false` /
	// `null` shapes are already carried by `cx_would_autotype`.
	if s.contains('[') || s.contains(']') {
		return 1
	}
	if s[0] == `(` || s[0] == `{` {
		return 1
	}
	return 0
}


// Local byte-classifier matching the CX identifier-continue set,
// scoped to this helper. Keeping it private avoids tangling with the
// parser's identifier scanner in another module.
fn is_ident_cont_byte(c u8) bool {
	if c >= `a` && c <= `z` { return true }
	if c >= `A` && c <= `Z` { return true }
	if c >= `0` && c <= `9` { return true }
	return c == `_` || c == `-` || c == `.`
}

pub fn cx_scalar(s ScalarNode) string {
	// Atom scalar — renders with leading `:`. The payload
	// `value` is the atom's name (UTF-8) stored as a string; the
	// canonical surface is `:NAME`, never bare or quoted.
	if s.data_type == .atom_type {
		name := if s.value.is_string() {
			s.value.string_value()
		} else {
			scalar_value_str(s.value)
		}
		return ':${name}'
	}
	return match s.value.kind() {
		.int_kind    { s.value.int_value().str() }
		.float_kind  { format_float(s.value.float_value()) }
		.bool_kind   { if s.value.bool_value() { 'true' } else { 'false' } }
		.null_kind   { 'null' }
		.string_kind { s.value.string_value() }
	}
}

fn cx_emit_pi(p PINode, depth int, compact bool, mut b strings.Builder) {
	data := p.data or { '' }
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[?')
	b.write_string(p.target)
	if data.len > 0 {
		b.write_u8(` `)
		b.write_string(data)
	}
	b.write_u8(`]`)
	b.write_string(nl)
}

fn emit_cx_xml_decl(x XMLDeclNode, mut b strings.Builder) {
	b.write_string('[?xml version=')
	b.write_string(x.version)
	if enc := x.encoding {
		b.write_string(' encoding=')
		b.write_string(enc)
	}
	if sa := x.standalone {
		b.write_string(' standalone=')
		b.write_string(sa)
	}
	b.write_string(']\n')
}

// v3.5: emit `[?=EXPR]` interpolation. The captured
// expression text round-trips verbatim; no quoting is added because
// the body is opaque to the CX layer (parsed as CXPath by the CX code
// evaluator).
fn cx_emit_interpolation(n InterpolationNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[?=')
	b.write_string(n.expr)
	b.write_u8(`]`)
	b.write_string(nl)
}

// v3.5: emit `[?Name ... ]` evaluation directive. Attrs
// and body items are emitted in source-like form. BracketBody attrs
// (`:then=[…]`) round-trip via cx_write_meta's body-aware branch is
// not reused here because EvalDirective attrs always emit inline.
fn cx_emit_eval_directive(n EvalDirectiveNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[?')
	b.write_string(n.name)
	for a in n.attrs {
		val_str := a.str_value()
		b.write_u8(` `)
		if val_str.len == 0 {
			b.write_string(a.name)
		} else {
			cx_write_attr_scalar(a, mut b)
		}
	}
	if n.items.len > 0 {
		sep_pos := b.len
		b.write_u8(` `)
		cx_write_inline_body(n.items, true, false, mut b)
		if b.len == sep_pos + 1 {
			b.go_back(1)
		}
	}
	b.write_u8(`]`)
	b.write_string(nl)
}

fn emit_cx_directive(cx2 CXDirectiveNode, mut b strings.Builder) {
	b.write_string('[?cx')
	for a in cx2.attrs {
		v := a.str_value()
		b.write_u8(` `)
		if a.name == '' {
			// Quoted positional argument (e.g. the `schema-name` title) —
			// re-quote so it round-trips as a single token.
			b.write_string(cx_quote_attr_if_needed(v))
		} else if v == '' {
			b.write_string(a.name)
		} else {
			b.write_string(a.name)
			b.write_u8(`=`)
			b.write_string(cx_quote_attr_if_needed(v))
		}
	}
	b.write_string(']\n')
}

fn cx_emit_block_content(bc BlockContentNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[|')
	for item in bc.items {
		match item.kind() {
			.text_node { b.write_string(item.text_node().value) }
			.element  {
				start := b.len
				cx_emit_element(item.element(), 0, compact, mut b)
				sb_trim_trailing_nl(mut b, start)
			}
			else {}
		}
	}
	b.write_string('|]')
	b.write_string(nl)
}

fn emit_cx_doctype(d DoctypeDecl, mut b strings.Builder) {
	b.write_string('[!DOCTYPE ')
	b.write_string(d.name)
	if ext := d.external_id {
		if pub_id := ext.public {
			sys := ext.system or { '' }
			b.write_string(" PUBLIC '")
			b.write_string(pub_id)
			b.write_string("' '")
			b.write_string(sys)
			b.write_u8(`'`)
		} else if sys := ext.system {
			b.write_string(" SYSTEM '")
			b.write_string(sys)
			b.write_u8(`'`)
		}
	}
	if d.int_subset.len == 0 {
		b.write_string(']\n')
	} else {
		b.write_string(' [\n')
		for n in d.int_subset { cx_emit_node(n, 1, false, mut b) }
		b.write_string(']]\n')
	}
}

fn cx_emit_entity_decl(e EntityDeclNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[!ENTITY ')
	if e.kind == .pe {
		b.write_string('% ')
	}
	b.write_string(e.name)
	b.write_u8(` `)
	match e.def {
		string {
			b.write_u8(`'`)
			b.write_string(e.def as string)
			b.write_u8(`'`)
		}
		ExternalEntityDef {
			ext := e.def as ExternalEntityDef
			if pub_id := ext.external_id.public {
				sys := ext.external_id.system or { '' }
				b.write_string("PUBLIC '")
				b.write_string(pub_id)
				b.write_string("' '")
				b.write_string(sys)
				b.write_u8(`'`)
			} else {
				sys := ext.external_id.system or { '' }
				b.write_string("SYSTEM '")
				b.write_string(sys)
				b.write_u8(`'`)
			}
			if ndata := ext.ndata {
				b.write_string(' NDATA ')
				b.write_string(ndata)
			}
		}
	}
	b.write_u8(`]`)
	b.write_string(nl)
}

fn cx_emit_attlist_decl(a AttlistDeclNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[!ATTLIST ')
	b.write_string(a.name)
	for d in a.defs {
		b.write_u8(` `)
		b.write_string(d.name)
		b.write_u8(` `)
		b.write_string(d.att_type)
		b.write_u8(` `)
		b.write_string(d.default)
	}
	b.write_u8(`]`)
	b.write_string(nl)
}

fn cx_emit_notation_decl(n NotationDeclNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[!NOTATION ')
	b.write_string(n.name)
	b.write_u8(` `)
	if pub_id := n.public_id {
		b.write_string("PUBLIC '")
		b.write_string(pub_id)
		b.write_u8(`'`)
		if sys := n.system_id {
			b.write_string(" '")
			b.write_string(sys)
			b.write_u8(`'`)
		}
	} else if sys := n.system_id {
		b.write_string("SYSTEM '")
		b.write_string(sys)
		b.write_u8(`'`)
	}
	b.write_u8(`]`)
	b.write_string(nl)
}

fn cx_emit_conditional_sect(c ConditionalSectNode, depth int, compact bool, mut b strings.Builder) {
	nl := if compact { '' } else { '\n' }
	cx_write_ind(depth, compact, mut b)
	b.write_string('[![')
	b.write_string(if c.kind == .include { 'INCLUDE' } else { 'IGNORE' })
	b.write_u8(`[`)
	b.write_string(nl)
	for n in c.subset { cx_emit_node(n, depth + 1, compact, mut b) }
	cx_write_ind(depth, compact, mut b)
	b.write_string(']]]')
	b.write_string(nl)
}

// cx_autotype_kind_name answers the CXDM kind name a BARE image would take
// under §9 auto-typing, or `string` when the image stays text (#777, RULED:
// 777-1a). It is the normalizer that makes an UNSTAMPED envelope key
// comparable with a stamped one: a directly-constructed stdlib entry carries
// no kind, but its key still HAS one — `name` is a string key, `7` an int
// key — and a pattern must match by the same identity either way.
pub fn cx_autotype_kind_name(s string) string {
	if n := try_autotype(s) {
		return scalar_type_name_public(n.data_type)
	}
	return 'string'
}

// cx_joins_a_space reports whether `n` is a TEXT-RUN kind — one of the node
// kinds that sit inside a single run of body text, where the parser rebuilds
// the space that separated them from its neighbour. Element / collection /
// comment siblings are NOT: the space between two of those is grammar, so a
// TextNode there is a value and must be spelled (#1121). Same kind set the
// `has_text` body-shape test uses.
fn cx_joins_a_space(n Node) bool {
	return n.is_text_node() || n.is_scalar_node() || n.is_entity_ref_node()
		|| n.is_raw_text_node() || n.is_hole_node()
}

// ── Body text runs and the absorbed separator (#1159) ───────────────────────

// cx_body_text_run renders a BODY text run, accounting for the join
// separator that a FOLLOWING sibling contributes.
//
// canonical.md §2.3 already states the governing rule — "Bare when the
// bare image re-reads as that same string, else quoted" — and a bare run
// with a following sibling VIOLATES it: the reader absorbs the separator
// between a bare text run and its next sibling, so `[d x [a 1]]` reads
// back with the text `'x '`, not `'x'`.
//
// That made canonical non-idempotent over this shape, which is an
// identity-tier defect rather than a cosmetic one (#1159):
//
//   [d 'x' [a 1]]  --canonical-->  [d x [a 1]]        hash 4690c599…
//   [d x [a 1]]    --canonical-->  [d 'x ' [a 1]]     hash 522697bc…
//
// The VALUE changed (`'x'` became `'x '`) and the Tier-1 hash moved. The
// live consumer that corrupted on it was the journal, which writes
// entries with render_canonical and replays through cx.parse.
//
// Fixed on the EMIT side deliberately. The parse-side alternative — stop
// absorbing the separator — would change the READ value of every
// existing document carrying this shape, and therefore its hash: a mass
// identity move across the corpus and every stored document, on a
// surface whose bytes are frozen (§8 permanence). Emitting a quote where
// the bare form does not round-trip leaves every already-correct
// canonical byte untouched.
//
// The absorption happens on BOTH sides, and symmetrically — a run with a
// sibling BEFORE it absorbs a LEADING space just as one with a sibling
// after absorbs a trailing space:
//
//   [d [a 1] 'x']  --canonical-->  [d [a 1] x]        (bare)
//   [d [a 1] x]    --re-read-->    text is ' x'       (leading space)
//
// So bare is sound only for a run with no emitted sibling on either
// side. A run that already begins or ends in whitespace quotes under the
// ordinary predicate, so the only images this changes are exactly the
// broken ones: bare-eligible, not whitespace-delimited, and adjacent to
// a sibling.
// cx_write_body_text_run writes cx_body_text_run(s, has_adjacent_sibling) into
// `b` (cx-core-data#82).
fn cx_write_body_text_run(s string, has_adjacent_sibling bool, mut b strings.Builder) {
	if has_adjacent_sibling || cx_text_needs_quote(s) {
		cx_write_choose_quote(s, mut b)
	} else {
		b.write_string(s)
	}
}

fn cx_body_text_run(s string, has_adjacent_sibling bool) string {
	if has_adjacent_sibling && !cx_text_needs_quote(s) {
		return cx_choose_quote(s)
	}
	return cx_quote_text_if_needed(s)
}

// cx_has_adjacent_emitted_item reports whether any OTHER item will be
// emitted into this body — before or after `idx` — i.e. whether a join
// separator lands against this run on either side.
//
// Element-meta-zone comments are skipped because cx_write_meta already
// wrote them inside the meta run, so they contribute no separator here.
// Which sibling kinds absorb is MEASURED, not reasoned — the behaviour
// is not guessable from the shape, and two bracketed forms differ:
//
//   [d q [a 1]]     -> 'q '   [d [a 1] q]     -> ' q'   Element: BOTH
//   [r q [?pi d]]   -> 'q '   [r [?pi d] q]   -> ' q'   PI:      BOTH
//   [r q &amp;]     -> 'q '                            Entity:  yes
//   [r q [#raw#]]   -> 'q '                            RawText: yes
//   [r q [;n]]      -> 'q'    [r [;n] q]      -> 'q'    Comment: NEITHER
//   [r q $v]        -> 'q'    [r $v q]        -> 'q'    Hole:    NEITHER
//
// Comments and holes therefore contribute no separator and must not
// force a quote. Both exclusions were found by the corpus rather than by
// inspection: the comment case by
// `test_meta_zone_comment_without_a_following_attr_is_unchanged`, and
// the hole case by `extended.cxd/044-eval-directive-for-3slot`
// (`[in $v //variant]`), when the first cut excluded neither.
//
// Every other kind is treated as absorbing, which is the safe direction
// to be wrong in: an unnecessary quote costs two bytes and preserves the
// value, while a missing one corrupts the value and moves the address.
// A wrong guess in that direction shows up as an over-quoted golden — a
// visible failure — which is exactly how these two were caught.
fn cx_has_adjacent_emitted_item(items []Node, idx int) bool {
	for j, item in items {
		if j == idx {
			continue
		}
		// (the comments a run/comment interleave consumed are comments, which
		// the next test skips; cx-core-data#82 dropped their list)
		if item.is_comment_node() || item.is_hole_node() {
			continue
		}
		if cx_is_meta_zone_comment(item) {
			continue
		}
		return true
	}
	return false
}

// cx_bare_decimal_stays_text reports whether a BARE decimal token re-reads as
// the same STRING in the data reading — the one class `cx_would_autotype`
// deliberately OVER-reports (its own comment says so): the v3.4 leading-zero
// token. `--to=json` of `[a [b 03] [c 3] [d 007]]` answers `"03"`, `3`, `"007"`
// — `03` and `007` never became numbers, while `parse_int(10, 64)` accepts all
// three.
//
// Where it is used, and why the over-report has to stay where it is: quoting a
// token that would stay text is the SAFE direction for the emitter, so
// `cx_would_autotype` keeps it. But a FINGERPRINT that asks "is this bare token
// the same value as its quoted twin" gets a wrong answer from the safe
// direction, and that wrong answer is a formatter DECLINE on a file whose two
// spellings mean one thing (RULED: 1559-a; `examples/config.cx`'s
// `[rotate_at_hour 03]`).
pub fn cx_bare_decimal_stays_text(s string) bool {
	mut t := s
	if t.starts_with('-') {
		t = t[1..]
	}
	// `0` itself IS the integer zero; a leading zero needs a digit after it.
	if t.len < 2 || t[0] != `0` {
		return false
	}
	for c in t {
		if c < `0` || c > `9` {
			return false
		}
	}
	return true
}

// cx_digit_led_word reports whether `s` opens like a number — a digit, or a
// sign or `.` then a digit — and carries a letter: the words the program lexer
// reads with its number rule in an expression slot and refuses as a malformed
// exponent or temporal literal (`1e`, `1e+`, `4xx`, `3rd`; RULED: 1559-d). A
// digits-and-dots run (`0.0.0.0`) is the glued residue run both readers read
// as text, so it is not one of them. An array item of that shape is written
// quoted.
pub fn cx_digit_led_word(s string) bool {
	if s.len == 0 {
		return false
	}
	lead := s[0].is_digit()
		|| (s.len > 1 && (s[0] == `-` || s[0] == `+` || s[0] == `.`) && s[1].is_digit())
	if !lead {
		return false
	}
	for c in s {
		if c.is_letter() {
			return true
		}
	}
	return false
}

// cx_multibyte_name_lead reports whether `s` opens with a multibyte NAME
// character — the lead the reader takes for an element head in an array
// (lexicon I1 L22), so such an item is written quoted; a multibyte
// punctuation lead (`—`) routes to the array lane and stays bare.
pub fn cx_multibyte_name_lead(s string) bool {
	if s.len == 0 || s[0] < 0x80 {
		return false
	}
	cp, sz := utf8_cp_at(s.bytes(), 0)
	return sz > 0 && is_name_char_cp(cp)
}
