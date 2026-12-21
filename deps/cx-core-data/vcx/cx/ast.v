module cx

// ── Node sum type ─────────────────────────────────────────────────────────────

// Node — the RP-1 compact carrier (§3.1). Was a 30-variant sum type: a 16-byte
// {pointer, tag} whose EVERY variant payload was a separate heap object, so one
// integer in a document cost a 16-byte slot, a 24-byte ScalarNode box and an
// 8-byte value box — three objects and two allocations for eight bits of
// information.
//
// Now a 24-byte struct: an 8-byte header (node kind + scalar kind) and a
// 16-byte union. Scalars and the seven single-string kinds are carried INLINE,
// zero allocations per value. The 22 compound kinds keep a heap struct reached
// through a POINTER-TYPED union member — the same aliasing they had as boxed
// variants, so sharing, spine-copy and IteratorNode's identity-by-address are
// unchanged.
//
// §5 rule 1 is why each compound kind gets its OWN pointer member rather than a
// voidptr: the scannable/noscan decision is made from DECLARED types, and a
// declared pointer is what guarantees a []Node is allocated scannable. Verified
// in this tree, not inferred — see the campaign notes.
pub union NodePayload {
	i i64
	f f64
	b bool
	s string
	p_element &Element = unsafe { nil }
	p_comment_node &CommentNode = unsafe { nil }
	p_pi_node &PINode = unsafe { nil }
	p_xml_decl_node &XMLDeclNode = unsafe { nil }
	p_cx_directive_node &CXDirectiveNode = unsafe { nil }
	p_block_content_node &BlockContentNode = unsafe { nil }
	p_entity_decl_node &EntityDeclNode = unsafe { nil }
	p_element_decl_node &ElementDeclNode = unsafe { nil }
	p_attlist_decl_node &AttlistDeclNode = unsafe { nil }
	p_notation_decl_node &NotationDeclNode = unsafe { nil }
	p_doctype_decl &DoctypeDecl = unsafe { nil }
	p_conditional_sect_node &ConditionalSectNode = unsafe { nil }
	p_eval_directive_node &EvalDirectiveNode = unsafe { nil }
	p_sequence_node &SequenceNode = unsafe { nil }
	p_array_node &ArrayNode = unsafe { nil }
	p_map_node &MapNode = unsafe { nil }
	// p_shaped_map — a shape-shared record map under node_flag_shaped (nkind
	// .map_node; cx-core-data#91): its shape and its values, no MapNode.
	p_shaped_map &ShapedMap = unsafe { nil }
	p_path_node &PathNode = unsafe { nil }
	p_match_node &MatchNode = unsafe { nil }
	p_modify_node &ModifyNode = unsafe { nil }
	p_document_node &DocumentNode = unsafe { nil }
	p_iterator_node &IteratorNode = unsafe { nil }
	p_lazy_record &LazyRecord = unsafe { nil }
	// p_native_held — a value another runtime holds (cx-private#1934 lever 8b;
	// cxdm.md §2.10): the holder's handle + materialiser, forced once.
	p_native_held &NativeHeld = unsafe { nil }
	// p_big — a bigint held as its value (BigLimbs) under node_flag_big
	// (cx-core-data#62); the scalar's image is rendered when it is asked.
	p_big &BigLimbs = unsafe { nil }
	// p_parts — a bytes value held as the parts it is made of, end to end
	// (BytesParts) under node_flag_parts (https://github.com/cx-home/cx-private/issues/2119
	// M1); its octets are joined once, when a reader asks for them.
	p_parts &BytesParts = unsafe { nil }
	// d — a decimal held as its value (DecFix) under node_flag_dec
	// (cx-core-data#75); the image is rendered when it is asked.
	d DecFix
	// ia — a small array held as its items alone under node_flag_inline (nkind
	// .array_node; cx-core-data#99): the block of its items and their count,
	// no ArrayNode.
	ia InlineItems
}

// InlineItems — the payload of an array held as its items alone
// (node_flag_inline; https://github.com/cx-home/cx-core-data/issues/99): `data`
// is one heap block of `len` nodes with nothing in front of them. With the
// pointer first it reads as any payload pointer does, and the union stays 16 B.
pub struct InlineItems {
pub:
	data &Node = unsafe { nil }
	len  int
}

pub struct Node {
pub:
	nkind NodeKind
	// flags — the Node header's u16 (cxdm_representation §3.1), in the padding
	// between the kind byte and the scalar kind, so sizeof(Node) stays 24 B.
	// Bit 0 is node_flag_has_err (RULED: 1239-a, cx-core-data#45).
	flags u16
	skind ScalarType // meaningful when nkind == .scalar_node
	u     NodePayload
}

// node_flag_has_err — the contains-err bit (RULED: 1239-a, cx-core-data#45):
// set when the subtree an effect boundary walks (CO-2: an element's items, a
// sequence's or an array's items, a map's entry values) holds an [err]
// element, the node itself included. It is set at CONSTRUCTION — mk_element,
// mk_sequence_node, mk_array_node and mk_map_node OR their children's bits,
// and an element named `err` sets it — so every parser and decoder into CXDM,
// which all build through those funnels, sets it too. The boundary reads the
// root bit and walks only to NAME the path on a hit. A node of any other kind
// never carries it.
pub const node_flag_has_err = u16(1)

// node_flag_big — a bigint scalar whose payload is `p_big`, the value's
// base-10^8 limbs, not its decimal image in `s` (cx-core-data#62): exact
// arithmetic folds limbs from one operation to the next, and the image is
// rendered only when something asks for the string (string_value,
// scalar_value's image, an emitter, a hash). Set only by mk_scalar over an
// sv_big value; meaningful only on a scalar node.
pub const node_flag_big = u16(2)

// node_flag_decl — the inert null placeholder of a declaration-only map entry
// (RULED: MSS-4, #917): its payload `s` is the declared kind. Set only by
// mk_decl_value, read only through MapEntry.decl_kind / is_decl; the node is
// still a null scalar to every other reader.
pub const node_flag_decl = u16(4)

// node_flag_has_fn — a subtree holds a function value (an element named
// fn_value_marker_name), the node itself included (cx-private#1926 slice 1).
// Set at CONSTRUCTION by the same funnels as node_flag_has_err (mk_element,
// mk_element_grown, mk_sequence_node, mk_array_node, mk_map_node and the map
// growth paths OR their children's propagated bits; the marker element sets
// its own). contains_fn_value reads it and WALKS ONLY ON A HIT, to confirm and
// name it — so a bit set for a value that is gone (a vector drop keeps its
// source's bits) costs a walk, never a wrong answer; a bit CLEAR over a
// present value is the error class the -d cx_flagcheck cross-check and
// fn_compound_flag_test.v's corpus pass catch.
pub const node_flag_has_fn = u16(8)

// node_flag_compound — a map entry with a compound key under the node: the
// map's own entries, or a map under an element's, a sequence's or an array's
// items (a declaration-only entry's value is never looked into). The same
// discipline as node_flag_has_fn; has_compound_key reads it.
pub const node_flag_compound = u16(16)

// node_flag_dec — a decimal scalar whose payload is `d`, the value's
// {sign, mantissa, scale} fixed point, not its base-10 image in `s`
// (cx-core-data#75, the shape of node_flag_big): exact arithmetic folds the
// fixed point from one operation to the next, and the image is rendered only
// when something asks for the string (string_value, scalar_value's image, an
// emitter, a hash) — byte for byte the image the digit path would have
// written. Set only by mk_scalar over an sv_dec value; meaningful only on a
// scalar node.
pub const node_flag_dec = u16(32)

// node_flag_shaped — a map node whose payload is a ShapedMap (p_shaped_map), not
// a MapNode (cx-core-data#91): a shape-shared record, its shape and its values
// only. Set only by mk_shaped_map_node; meaningful only on a .map_node. It
// describes the node itself and never propagates.
pub const node_flag_shaped = u16(64)

// node_flag_inline — an array node whose payload is its items alone (`ia`), not
// an ArrayNode (https://github.com/cx-home/cx-core-data/issues/99): a pair is one
// 48 B block where the ArrayNode and its V array header in front of two nodes
// made it 80. Set only by mk_array_inline; meaningful only on an .array_node. It
// describes the node itself and never propagates. Readers go through
// array_items / array_len / array_id, which allocate nothing; array_node()
// answers a view built for the caller.
pub const node_flag_inline = u16(128)

// node_flag_oct — a bytes scalar whose payload `s` is the value's octets, not
// its `0x…` image (https://github.com/cx-home/cx-private/issues/2052, the shape
// of node_flag_big and node_flag_dec): a read hands its octets on without
// writing two digits an octet, a reader that wants the octets (bytes_octets)
// takes them without decoding the digits, and the image — the one form every
// other reader holds (cx-core-data#56) — is rendered only when something asks
// for the string (string_value, scalar_value's image, an emitter, a hash),
// byte for byte the lower-case image. Set only by mk_scalar over an sv_octets
// value ascribed bytes; meaningful only on a scalar node.
pub const node_flag_oct = u16(256)

// node_flag_parts — beside node_flag_oct: a bytes scalar whose payload is
// `p_parts`, its octets as the parts they were made of, end to end, not joined
// (BytesParts; https://github.com/cx-home/cx-private/issues/2119 M1 — a concat that
// is only written never holds a second copy of its parts). Every reader that
// wants the octets (bytes_octets, string_value, scalar_value's octets) gets them
// joined once, the first time one asks; a writer takes the parts where they are
// (bytes_parts). Set only by mk_scalar over an sv_parts value ascribed bytes.
pub const node_flag_parts = u16(512)

// node_flag_propagated — the bits a container ORs from its children at
// construction. node_flag_big, node_flag_dec, node_flag_oct and node_flag_decl
// describe the node itself and never propagate.
pub const node_flag_propagated = node_flag_has_err | node_flag_has_fn | node_flag_compound

// mk_decl_value is a declaration-only entry's value: the null placeholder
// carrying `kind` (node_flag_decl). An empty kind is the plain null.
pub fn mk_decl_value(kind string) Node {
	if kind == '' {
		return mk_null()
	}
	return Node{ nkind: .scalar_node, flags: node_flag_decl, skind: .null_type, u: NodePayload{ s: kind } }
}

// has_err reports the contains-err bit (node_flag_has_err).
@[inline]
pub fn (n Node) has_err() bool {
	return n.flags & node_flag_has_err != 0
}

// has_fn_bit reports the contains-fn-value bit (node_flag_has_fn) as set —
// contains_fn_value is the answer; this is its fast path's input.
@[inline]
pub fn (n Node) has_fn_bit() bool {
	return n.flags & node_flag_has_fn != 0
}

// has_compound_bit reports node_flag_compound as set (has_compound_key is the
// answer).
@[inline]
pub fn (n Node) has_compound_bit() bool {
	return n.flags & node_flag_compound != 0
}

// pflags answers the node's propagated bits — what a container that grows
// without rescanning (mk_element_grown, the map growth paths, the array
// verbs' vectors) ORs into its own.
@[inline]
pub fn (n Node) pflags() u16 {
	return n.flags & node_flag_propagated
}

// nodes_flags ORs the propagated bits of a container's items.
fn nodes_flags(items []Node) u16 {
	mut f := u16(0)
	for it in items {
		f |= it.flags & node_flag_propagated
		if f == node_flag_propagated {
			break
		}
	}
	return f
}

// entry_flags answers the propagated bits one map entry contributes: its
// value's, plus node_flag_compound when its key is compound.
pub fn entry_flags(e MapEntry) u16 {
	mut f := e.value.flags & node_flag_propagated
	if e.is_compound() {
		f |= node_flag_compound
	}
	return f
}

// entries_flags ORs entry_flags over a map's entries.
pub fn entries_flags(entries []MapEntry) u16 {
	mut f := u16(0)
	for e in entries {
		f |= entry_flags(e)
		if f == node_flag_propagated {
			break
		}
	}
	return f
}

// table_flags ORs the propagated bits of a `:table` element's cells that hold
// nodes (what contains_fn_value looked into before the bit existed).
fn table_flags(td &TableData) u16 {
	mut f := u16(0)
	for row in td.rows {
		for cell in row {
			match cell {
				ArrayNode { f |= nodes_flags(cell.items) }
				MapNode { f |= entries_flags(cell.entries()) }
				SequenceNode { f |= nodes_flags(cell.items) }
				else {}
			}
		}
	}
	return f
}

// own_name_flags: the bits an element's own name sets.
@[inline]
fn own_name_flags(name string) u16 {
	if name == 'err' {
		return node_flag_has_err
	}
	if name == fn_value_marker_name {
		return node_flag_has_fn
	}
	return 0
}

// ── Document ──────────────────────────────────────────────────────────────────

pub struct Document {
pub mut:
	prolog   []Node
	doctype  ?DoctypeDecl
	elements []Node
mut:
	// view_src: the source a parse_view tree's string values are views of — the Document holds it
	// (parse_view's contract; https://github.com/cx-home/cx-core-code/issues/422 S2). Empty for parse.
	view_src string
}

// ── Element ───────────────────────────────────────────────────────────────────
//
// Element header diet (gate 30.5 /).
//
// The previous Element carried seven `?string` fields + an inline
// `?TableData` directly, totalling ~536 bytes per element struct.
// Spine-copy under [?modify] paid that cost on every spine-frame copy
// — driving heap-per-match well above the 1 KB / 100 KB perf gates.
//
// The diet pools the eight rarely-set optional fields (anchor, merge,
// data_type, id, body_ref, lang_resolved, local, ns_uri) behind a
// single `meta` pointer to a heap-allocated `ElementMeta`, and turns
// the inline `?TableData` into a `&TableData` pointer. The common
// metadata-free element pays only one nil-byte for each — sizeof
// drops to ~96 B (5.6× reduction). Spine-copy now copies two
// pointers instead of eight option slots, automatically sharing
// metadata across the new and old spine.
//
// Public access is via accessor methods (e.g. `el.anchor() ?string`)
// — readers do `if a := el.anchor() { ... }` instead of the legacy
// direct-field unwrap. Mutators use `set_anchor` / `set_merge` etc.,
// which lazy-allocate `meta` on first set.
//
// ABI/wire layout is unaffected: ast_bin encoding inspects fields
// through the same accessor surface; the binary tag space and field
// presence rules are unchanged.

@[heap]
pub struct Element {
pub mut:
	name  string
	attrs []Attribute
	items []Node
	// Pooled optional metadata. `nil` when the element
	// carries no anchor/merge/id/body_ref/lang/namespace/data-type
	// data — the overwhelming majority of parsed elements. Allocated
	// lazily by parser / namespace-resolver / mutator helpers.
	meta  &ElementMeta = unsafe { nil }
	// Pointer-ized table payload. `nil` for non-table
	// elements (i.e. nearly all elements); a heap-allocated TableData
	// for elements that parsed `:table` blocks.
	table &TableData = unsafe { nil }
}

// OpaqueValue is a host-language value carried transparently inside a Node —
// currently a `code.Closure` riding on the `__cx_closure__` function-value
// sentinel (§8.6). `cx` is the lowest layer and cannot name `code.Closure`, so
// the payload travels behind this interface and `code` implements it on
// `Closure`. The value is carried BY REFERENCE (the interface boxes it on the
// heap), so an ESCAPING closure travels WITH its value — resolved wherever it is
// applied, against its own defining scope, with no id→table registry
// (cx-private #45). It never reaches a serialization boundary: the sentinel
// raises CXER0291 first (`is_fn_value`), and no emitter/codec ever inspects this
// field — the binary codec enumerates the named meta fields only.
pub interface OpaqueValue {
	opaque_kind() string
}

// ElementMeta pools the eight optional fields that used to live
// inline on Element. Allocated lazily — every element with at least
// one metadata bit set carries one `ElementMeta`; metadata-free
// elements carry no allocation.
@[heap]
pub struct ElementMeta {
pub mut:
	// opaque carries a host-language value (a closure) on the function-value
	// sentinel only — nil on every ordinary element. See OpaqueValue (#45).
	opaque ?OpaqueValue
	// v3.4: anchor / merge — declared via `[name &anchor]`
	// and `[name @anchor]` surface forms.
	anchor    ?string
	merge     ?string
	// v3.4: ascribed data-type label (e.g. `:int`, `:date`, `:user`).
	data_type ?string
	// key_kind — the CXDM kind of a `__cx_map__` ENTRY element's KEY (#777,
	// RULED: 777-1a). Meaningful ONLY on an envelope entry, where the
	// element is synthetic and never emitted as an element; `none`
	// everywhere else, and on every entry whose kind follows from its image.
	// It is deliberately NOT `data_type`: that slot is the element's own
	// ascription and IS read downstream (tool/schema projections, `[?str]`),
	// so borrowing it for the key silently retyped the entry's VALUE.
	key_kind ?string
	// decl_kind — RULED: MSS-4 (#917): on a `__cx_map__` ENTRY element only,
	// marks the entry as a DECLARATION (`{k: ::T}` — declared kind T, value
	// ABSENT, never null). Like key_kind it is synthetic-envelope-only and
	// inert everywhere else.
	decl_kind ?string
	// v3.4: syntactic ID — `[user #u-1 ...]`.
	id        ?string
	// v3.4 (second bullet): `[ref @id]` body-position
	// reference. body_ref carries the target id; name is 'ref'.
	body_ref  ?string
	// Z-row: in-scope BCP 47 language tag (cx-core-code:spec/03-approved/stdlib/i18n.md §1.3).
	lang_resolved ?string
	// v3.4: expanded local name. Empty when local == name
	// (no namespace prefix); populated by resolve_namespaces() when
	// the source carried a `prefix:local` form.
	local  string
	// v3.4: resolved namespace URI from the in-scope
	// xmlns declaration. none when no binding is in scope.
	ns_uri ?string
	// literal_err — this `[err …]` element was WRITTEN (parsed from source text,
	// or built by a program's own element literal), not produced by a runtime
	// refusal (#1099, RULED: 1099-a). The run surface's exit verdict counts
	// only COMPUTED errs; a literal err anywhere in a result is data echoing
	// itself. Set by the two readers at construction; never by mk_err; not
	// serialized, so a re-parsed err is literal again (it IS data then).
	literal_err bool
	// pos — the element's source position, PRESENTATION ONLY (#792).
	// Populated only by a position-tracking parse (parse_cx_positioned);
	// `none` on every ordinary parse and on every constructed element.
	//
	// Identity-adjacent care: this NEVER reaches canonical bytes or
	// Tier-1 identity — the same standing the anchor/comment trivia have.
	// The canonical emitters read meta field-by-field through the
	// accessors (emitter_cx.v: anchor()/merge()/id()/data_type()), so a
	// field they do not name is inert by construction, and
	// identity_positions_do_not_move_the_hash pins that: the same source
	// parsed with and without tracking hashes identically.
	//
	// Tracking is OPT-IN because meta is lazily allocated: setting a
	// position on every element would force an ElementMeta allocation
	// per element, and the parser's allocation pressure is already a
	// measured share of parse self-time. Only the validator's door asks
	// for it, and only it pays.
	pos ?Position
}

// ── Element accessors ────────────────────────────────────────────────────────
//
// The accessor methods preserve the legacy read pattern:
//   if a := el.anchor() { ... }   — was: if a := el.anchor { ... }
// Returning the same `?string` shape lets callers migrate by appending
// `()` to existing field reads. Mutators are separate `set_*` methods
// that lazy-allocate `meta` on first non-none set.

pub fn (e Element) anchor() ?string {
	if isnil(e.meta) { return none }
	return e.meta.anchor
}

pub fn (e Element) merge() ?string {
	if isnil(e.meta) { return none }
	return e.meta.merge
}

pub fn (e Element) data_type() ?string {
	if isnil(e.meta) { return none }
	return e.meta.data_type
}

pub fn (e Element) id() ?string {
	if isnil(e.meta) { return none }
	return e.meta.id
}

pub fn (e Element) body_ref() ?string {
	if isnil(e.meta) { return none }
	return e.meta.body_ref
}

pub fn (e Element) lang_resolved() ?string {
	if isnil(e.meta) { return none }
	return e.meta.lang_resolved
}

// local returns the element's local name. Defaults to `name` when no
// namespace metadata is present (no prefix in the source). Mirrors the
// pre-diet behavior: namespace-resolver populates ElementMeta.local
// only when the source had a 'prefix:local' form.
pub fn (e Element) local() string {
	if isnil(e.meta) || e.meta.local == '' { return e.name }
	return e.meta.local
}

pub fn (e Element) ns_uri() ?string {
	if isnil(e.meta) { return none }
	return e.meta.ns_uri
}

// opaque returns the host-language value carried on a function-value sentinel
// (a `code.Closure`), or none for an ordinary element. See OpaqueValue (#45).
pub fn (e Element) opaque() ?OpaqueValue {
	if isnil(e.meta) { return none }
	return e.meta.opaque
}

// table_opt returns the table payload as an option. nil pointer
// becomes `none`. Callers migrate `if td := el.table { ... }` to
// `if td := el.table_opt() { ... }` — the unwrap shape is preserved.
// (The struct field stays named `table` for ast_bin / wire / direct
// pointer-equality checks; `table_opt` is the optional-unwrap API.)
pub fn (e Element) table_opt() ?&TableData {
	if isnil(e.table) { return none }
	return e.table
}

// lang returns the BCP 47 language tag in scope at this Element, per
// cx-core-code:spec/03-approved/stdlib/i18n.md §1.3 inherited-scope semantics. Returns "" when no
// cx:lang is in scope.
pub fn (e Element) lang() string {
	return e.lang_resolved() or { '' }
}

// ── Element mutators ─────────────────────────────────────────────────────────
//
// Mutators lazy-allocate ElementMeta on first non-none set. Setting a
// field to `none` does NOT deallocate meta (the bookkeeping cost of
// reference-counting other fields outweighs the rare benefit).

fn (mut e Element) ensure_meta() {
	if isnil(e.meta) {
		e.meta = &ElementMeta{}
	}
}

pub fn (mut e Element) set_anchor(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.anchor = v
}

pub fn (mut e Element) set_merge(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.merge = v
}

// pos returns the element's source position when the document was read
// by a position-tracking parse (parse_cx_positioned), else none (#792).
// Presentation only — never an identity input.
pub fn (e Element) pos() ?Position {
	if isnil(e.meta) { return none }
	return e.meta.pos
}

pub fn (mut e Element) set_pos(v ?Position) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.pos = v
}

pub fn (mut e Element) set_data_type(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.data_type = v
}

pub fn (mut e Element) set_id(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.id = v
}

pub fn (mut e Element) set_body_ref(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.body_ref = v
}

pub fn (mut e Element) set_lang_resolved(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.lang_resolved = v
}

pub fn (mut e Element) set_local(v string) {
	if isnil(e.meta) && v == '' { return }
	e.ensure_meta()
	e.meta.local = v
}

pub fn (mut e Element) set_ns_uri(v ?string) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.ns_uri = v
}

// set_opaque attaches a host-language value (a closure) to a function-value
// sentinel — the only caller (mk_closure_value in `code`). See OpaqueValue (#45).
pub fn (mut e Element) set_opaque(v ?OpaqueValue) {
	if isnil(e.meta) && v == none { return }
	e.ensure_meta()
	e.meta.opaque = v
}

// new_element constructs an Element with the optional metadata fields
// expressed as a single ElementMeta literal. The helper auto-allocates
// `meta` only when at least one metadata slot is set. Use this for
// callers that previously built `Element{ name: ..., anchor: a, merge: m, ... }`
// inline — the diet keeps the call ergonomic without paying the
// 480-byte-per-element option-tax of the pre-diet layout.
pub fn new_element(name string, m ElementMeta, attrs []Attribute, items []Node) Element {
	if element_meta_is_empty(m) {
		return Element{
			name:  name
			attrs: attrs
			items: items
		}
	}
	return Element{
		name:  name
		attrs: attrs
		items: items
		meta:  &ElementMeta{ ...m }
	}
}

// with_table is a fluent helper: attaches a TableData pointer to an
// Element (typically right after `new_element(...)`). Returns the
// element by value with the `table` field set.
pub fn (e Element) with_table(td &TableData) Element {
	return Element{
		name:  e.name
		attrs: e.attrs
		items: e.items
		meta:  e.meta
		table: td
	}
}

fn element_meta_is_empty(m ElementMeta) bool {
	if m.anchor != none || m.merge != none || m.data_type != none
	   || m.id != none || m.body_ref != none || m.lang_resolved != none
	   || m.ns_uri != none || m.opaque != none || m.pos != none || m.literal_err {
		return false
	}
	return m.local == ''
}

// set_literal_err marks the element as a WRITTEN `[err …]` (#1099, RULED:
// 1099-a) — see ElementMeta.literal_err.
pub fn (mut e Element) set_literal_err() {
	e.ensure_meta()
	e.meta.literal_err = true
}

// is_literal_err reports whether this `[err …]` was written rather than
// computed — false on every element mk_err built and on every element
// without metadata.
pub fn (e Element) is_literal_err() bool {
	if isnil(e.meta) {
		return false
	}
	return e.meta.literal_err
}

// TableColumn describes one column of a :table block.
pub struct TableColumn {
pub mut:
	name      string  // column name, required
	type_name string  // long-form type name ('string', 'int', 'i32',
	                  // 'decimal', etc.); empty means :string default
}

// TableData carries the parsed contents of a :table block. Columns
// declared once in the header; rows are parallel sequences of
// TableCellValue per column, in declaration order.
//
// Cell values may be either scalar (bool / i64 / f64 / string /
// NullValue — the existing ScalarValue variants) OR collection-
// literal Items (ArrayNode / MapNode / SequenceNode
// §D1 +). Scalar cells preserve their declared column
// type per TableColumn.type_name; collection cells carry their
// structure inline (the column type's collection-production
// `arr[T]` / `map[K, V]` / `seq[T]` informs
// emitters but is not enforced at AST level).
@[heap]
pub struct TableData {
pub mut:
	cols []TableColumn
	rows [][]TableCellValue
	// from_chunked is true when this TableData was materialized from a
	// chunked (`0x63`) data_bin payload. Streaming events check this flag
	// to decide between StartElement+per-cell-Scalar+EndElement (false)
	// and StartTable+RowGroup*+EndTable (true) per spec/03-approved/core/streaming.md §1.1.
	// CX text source and non-chunked data_bin (`0x60` / `0x61`) leave it
	// false. Runtime provenance only — NOT serialized in ast_bin (the
	// table CONTENT rides the v9 Element table record, tag 0x17, per
	// binary.v / ast-bin.md §4.8 (#464); decoded tables restore false);
	// set by the data_bin chunked reader path.
	from_chunked bool
}

// TableCellValue is the value type for a single :table cell. Flat
// sum of ScalarValue variants + collection-literal Node kinds, so
// consumers can match on the concrete variant directly without
// nested unwrapping. The collection variants reuse ArrayNode /
// MapNode / SequenceNode defined alongside the rest of the AST so
// emitters and ast_bin can dispatch via the existing collection-
// literal codepaths.
pub type TableCellValue = bool
                        | i64
                        | f64
                        | string
                        | NullValue
                        | ArrayNode
                        | MapNode
                        | SequenceNode

// scalar_value_from_cell extracts the cell's value as a ScalarValue
// if and only if the cell holds a scalar variant. Returns none for
// collection cells (ArrayNode / MapNode / SequenceNode). Used by
// existing scalar-only consumers (CSV emit, data_bin scalar-cell
// encoding) that want to preserve their pre-collection-cells code
// path for scalar cells while branching to a separate code path
// for collections.
pub fn scalar_value_from_cell(c TableCellValue) ?ScalarValue {
	return match c {
		bool      { sv_bool(c) }
		i64       { sv_int(c) }
		f64       { sv_float(c) }
		string    { sv_string(c) }
		NullValue { sv_null() }
		else      { none }
	}
}

// cell_value_from_scalar wraps a ScalarValue as a TableCellValue.
// Convenience constructor for parser / decoder code paths that
// produce ScalarValue and store cells via the new sum type.
//
// TableCellValue is still a SUM TYPE — it is not part of RP-1's flip — so this
// is where the inline scalar is unpacked back into one.
pub fn cell_value_from_scalar(s ScalarValue) TableCellValue {
	match s.vkind {
		.bool_kind { return TableCellValue(s.bool_value()) }
		.int_kind { return TableCellValue(s.int_value()) }
		.float_kind { return TableCellValue(s.float_value()) }
		.string_kind { return TableCellValue(s.string_value()) }
		.null_kind { return TableCellValue(NullValue{}) }
	}
}

// scalar_rows_from_cells projects a [][]TableCellValue back to the
// pre-collection-cells [][]ScalarValue shape. Errors if any cell
// is a collection-literal (Array / Map / Sequence). Used by the
// legacy scalar-only code paths (data_bin wire format, CSV emit,
// scalar-only consumers) to preserve their existing behavior while
// the Phase 2 collection-cell rollout extends each path to handle
// the new variants natively. This helper will be deleted once
// Phase 2.2 (ast_bin) + Phase 2.3 (emitters) + Phase 2.4 (Table
// API) complete and every consumer accepts TableCellValue directly.
pub fn scalar_rows_from_cells(cells [][]TableCellValue) ![][]ScalarValue {
	mut out := [][]ScalarValue{cap: cells.len}
	for row_idx, row in cells {
		mut srow := []ScalarValue{cap: row.len}
		for col_idx, c in row {
			s := scalar_value_from_cell(c) or {
				return error('row ${row_idx} col ${col_idx}: collection-cell value not supported on this code path yet')
			}
			srow << s
		}
		out << srow
	}
	return out
}

// cell_rows_from_scalars wraps each ScalarValue cell as a
// TableCellValue. Inverse of scalar_rows_from_cells for the data
// flow direction (decoder → AST). Used by ast_bin / data_bin
// decoder code paths that currently produce [][]ScalarValue.
pub fn cell_rows_from_scalars(rows [][]ScalarValue) [][]TableCellValue {
	mut out := [][]TableCellValue{cap: rows.len}
	for row in rows {
		mut crow := []TableCellValue{cap: row.len}
		for s in row {
			crow << cell_value_from_scalar(s)
		}
		out << crow
	}
	return out
}

// ── Attribute ─────────────────────────────────────────────────────────────────
//
// Attribute struct diet (gate 30.5 /).
//
// The previous Attribute carried four cold optional/string fields
// inline (`data_type ?ScalarType`, `local string`, `ns_uri ?string`, and
// the since-removed `body ?[]Node`) totalling 208 B per attribute struct. Spine-copy
// under [?modify] cloned the attribute slice on every spine-frame,
// paying that cost on every attribute of every spine element.
//
// The diet pools the four cold fields behind a single `meta` pointer
// to a heap-allocated `AttributeMeta`, leaving only the hot fields
// (`name`, `value`, `is_ref`) inline. The common metadata-free
// attribute pays only one nil pointer for `meta` — sizeof drops to
// ~48 B (4× reduction). The is_ref flag stays inline because (a) it
// is a single bool, near-zero cost; (b) it is read on every emit
// path so promoting it to an accessor would add a nil-check per call.
//
// Public access is via accessor methods (e.g. `a.data_type() ?string`)
// — readers do `if dt := a.data_type() { ... }` instead of the legacy
// direct-field unwrap. Mutators use `set_data_type` etc.,
// which lazy-allocate `meta` on first non-empty set.
//
// ABI/wire layout is unaffected: ast_bin encoding inspects fields
// through the same accessor surface; binary tag space and field
// presence rules are unchanged.

pub struct Attribute {
pub mut:
	name   string
	value  ScalarValue
	is_ref bool
	// RP-4: the ascribed scalar type, carried INLINE. `has_dtype` is a separate
	// flag and not `dtype`'s zero value on purpose — ScalarType's first member
	// is `int_type`, so a zero `dtype` would silently claim to be an integer
	// (#1211, the same hazard in its other form).
	//
	// This is why it matters: the XML reader autotypes every attribute and used
	// to record the result by allocating an AttributeMeta to hold the type's
	// NAME AS A STRING. On the 32k-record corpus that was 96,000 allocations of
	// 112 bytes — 10.7 MB, more than a third of the lane's live set — to say
	// "this attribute is an int" about attributes the parser had just typed.
	// Both new fields fit in the padding `is_ref` already left behind, so
	// Attribute is the same 56 bytes it was.
	has_dtype bool
	dtype     ScalarType
	// Pooled cold metadata, now needed only for what the inline kind cannot
	// express: the SIZED numerics (u16, f32, …) that ScalarType collapses to a
	// base kind, plus namespace data.
	meta &AttributeMeta = unsafe { nil }
}

// AttributeMeta pools the four cold optional fields that used to
// live inline on Attribute. Allocated lazily — every attribute with
// at least one metadata bit set carries one `AttributeMeta`;
// metadata-free attributes carry no allocation.
//
// Not @[heap] (cx-core-data#103): the record is always made by `&AttributeMeta{}`
// where it is kept, and a @[heap] struct heap-copied every by-value use too —
// new_attribute's parameter cost 112 B a call, namespace or not.
pub struct AttributeMeta {
pub mut:
	// v3.4: ascribed scalar data-type, carried as the canonical long
	// type NAME (e.g. `int`, `date`, `u16`, `decimal`, `atom`). none for
	// default-typed/string attributes.
	//
	// D3: widened from `?ScalarType` (a closed enum that could
	// not name the sized numerics) to `?string` so a typed attribute can
	// preserve sized-int / decimal / bigint / bytes / atom types across
	// the CX⇄XML round-trip via the `cx:attr-types` sidecar. The runtime
	// value model still collapses sized numerics to their base kind —
	// see `scalar_type_from_name`.
	data_type ?string
	// v3.4: expanded local name. Empty when local == name
	// (no namespace prefix); populated by resolve_namespaces() when
	// the source carried a `prefix:local` form.
	local string
	// v3.4: resolved namespace URI from the in-scope
	// xmlns declaration. none when no binding is in scope.
	// Note that per XML namespaces 1.0 §6.2, default namespaces
	// do NOT apply to unprefixed attributes — `ns_uri` stays none
	// for unprefixed attrs even when a default ns is in scope.
	ns_uri ?string
	// (The v3.5 `body ?[]Node` BracketBody channel was REMOVED here —
	// #396 owner ruling 1b, 2026-07-13: attributes are strictly scalar,
	// one value channel. D2/lexicon §10 is the normative home.)
}

// ── Attribute accessors ──────────────────────────────────────────────────────
//
// Returning the same option/string shapes as the legacy direct-field
// reads lets callers migrate by appending `()` to existing reads.

pub fn (a Attribute) data_type() ?string {
	// The inline kind answers first — that is the case the XML autotyper
	// produces, and it is now allocation-free.
	if a.has_dtype {
		return scalar_type_name(a.dtype)
	}
	if isnil(a.meta) {
		return none
	}
	return a.meta.data_type
}

// local returns the attribute's local name. Defaults to '' when no
// namespace metadata is present, matching the pre-diet shape: the
// namespace-resolver only sets `local` for attributes that originally
// carried a prefix.
// local mirrors Element.local(): the meta slot is EMPTY when local ==
// name (the AttributeMeta contract above), so an unset slot resolves to
// the name itself. Before #804 the resolver wrote the name into every
// attribute's meta to keep this accessor from answering '', which cost
// an AttributeMeta allocation per attribute — on gate-15's corpus, six
// per record — to store a string the attribute already had.
pub fn (a Attribute) local() string {
	if isnil(a.meta) || a.meta.local == '' { return a.name }
	return a.meta.local
}

pub fn (a Attribute) ns_uri() ?string {
	if isnil(a.meta) { return none }
	return a.meta.ns_uri
}

// ── Attribute mutators ───────────────────────────────────────────────────────
//
// Mutators lazy-allocate AttributeMeta on first non-empty set.

fn (mut a Attribute) ensure_meta() {
	if isnil(a.meta) {
		a.meta = &AttributeMeta{}
	}
}

pub fn (mut a Attribute) set_data_type(v ?string) {
	if name := v {
		// Rides inline only if the name ROUND-TRIPS exactly. scalar_type_from_name
		// is lossy by design — it maps u16, i8 and f32 onto int/int/float, because
		// the runtime value model collapses sized numerics to their base kind. The
		// NAME is what the cx:attr-types sidecar round-trips, so storing the base
		// kind inline for `u16` would answer `int` and destroy the precision the
		// pooled ?string exists to preserve. Verified, not assumed: u16 -> int,
		// f32 -> float, i8 -> int all fail this guard and stay pooled.
		if t := scalar_type_from_name(name) {
			if scalar_type_name(t) == name {
				a.has_dtype = true
				a.dtype = t
				// A previously-pooled name would otherwise shadow the inline
				// kind in data_type(), which reads inline FIRST.
				if !isnil(a.meta) {
					a.meta.data_type = none
				}
				return
			}
		}
		// A sized numeric (u16, f32, …) or another name ScalarType cannot
		// express: these still need the pool, and they are rare.
		a.has_dtype = false
		a.ensure_meta()
		a.meta.data_type = v
		return
	}
	// Clearing.
	a.has_dtype = false
	if isnil(a.meta) {
		return
	}
	a.meta.data_type = none
}

pub fn (mut a Attribute) set_local(v string) {
	if isnil(a.meta) && v == '' { return }
	a.ensure_meta()
	a.meta.local = v
}

pub fn (mut a Attribute) set_ns_uri(v ?string) {
	if isnil(a.meta) && v == none { return }
	a.ensure_meta()
	a.meta.ns_uri = v
}

// new_attribute constructs an Attribute with the optional metadata
// fields expressed as a single AttributeMeta literal. Use this for callers
// that previously built `Attribute{ name, value, data_type, local, ns_uri }`
// inline.
//
// The type NAME goes through set_data_type, so a name the inline kind can
// round-trip exactly (`int`, `atom`, `date`, `duration`, …) rides in the
// 56-byte Attribute and allocates nothing (#1275). Before this every parser
// that autotyped an attribute — the CX element reader, logfmt, the binary and
// event readers — handed the name in through `m.data_type` and paid one
// AttributeMeta record per typed attribute for it: 128,000 records on the
// 32k-record `cxel` corpus, to say what `has_dtype`/`dtype` already say.
// The pool is allocated only for what the inline kind cannot express: a sized
// numeric or another non-round-tripping name, and the namespace fields.
pub fn new_attribute(name string, value ScalarValue, m AttributeMeta) Attribute {
	mut a := Attribute{
		name:  name
		value: value
	}
	if m.local != '' || m.ns_uri != none {
		a.meta = &AttributeMeta{
			local:  m.local
			ns_uri: m.ns_uri
		}
	}
	if m.data_type != none {
		a.set_data_type(m.data_type)
	}
	return a
}

fn (a Attribute) str_value() string {
	return scalar_value_str(a.value)
}

// ── Scalar types ──────────────────────────────────────────────────────────────

// `invalid_type` is the ZERO and not a type (#1211, the ScalarType face of
// #1219). `int_type` used to sit at 0, so a `ScalarNode{ value: sv }` that
// omitted `data_type` — four sites did, `read_result_field` among them, on
// every attribute read back through it — claimed to be an integer whatever it
// held, and "forgot to set it" was indistinguishable from "explicitly an int".
// The compact Node made that a header byte every reader consults. An unset
// ascription now reads as `invalid_type`; `mk_scalar` derives the type from
// the value when it sees one, and no emitter, codec or name table accepts it.
pub enum ScalarType {
	invalid_type
	int_type
	float_type
	bool_type
	null_type
	string_type
	date_type
	datetime_type
	bytes_type
	// v3.4 additions
	decimal_type
	bigint_type
	// D-A4 / new type: temporal-span refinements (lexicon [L25]/[L26]).
	// Both carry their verbatim CX form as a string ScalarValue (like
	// decimal/bigint). `duration` is an EXACT span ({ns,us,ms,s,m,h,d,w} →
	// i64 ns); `period` is a CALENDAR span ({mo,y}, needs an anchor date).
	// XML image is ISO 8601 (PT1H30M / P10D ; P1Y2M).
	duration_type
	period_type
	// atom — tag-shaped scalar, surface `:NAME`. Type-strict at the
	// IDENTITY layer (strict-canonical form, hash, structural node
	// equality: an atom and the same-named string are distinct values
	// with distinct addresses). The [$eq] builtin is the OTHER notion —
	// VALUE equality under the atomization policy (compare atomizes), so
	// there `:ops` and 'ops' compare equal (RULED: CO-11). The
	// ScalarValue payload is a `string` carrying the atom's name
	// (without the leading `:`). See spec/03-approved/core/cxdm.md §2.2 / §4.1.
	atom_type
	// cx-private#1876 (RULED: STREAM-1, #1875 §13 option (a)): a time of
	// day — `HH:MM:SS[.fraction]`, no date, no zone; the zoneless clock of
	// a datetime's time part. TOML local time, SQL TIME and xs:time read as
	// it. Carries its verbatim CX form as a string ScalarValue (like date).
	// Appended last so every earlier kind keeps its ordinal.
	time_type
}

fn scalar_type_name(t ScalarType) string {
	return match t {
		.invalid_type  { 'invalid' }
		.int_type      { 'int' }
		.float_type    { 'float' }
		.bool_type     { 'bool' }
		.null_type     { 'null' }
		.string_type   { 'string' }
		.date_type     { 'date' }
		.datetime_type { 'datetime' }
		.bytes_type    { 'bytes' }
		.decimal_type  { 'decimal' }
		.bigint_type   { 'bigint' }
		.duration_type { 'duration' }
		.period_type   { 'period' }
		.atom_type     { 'atom' }
		.time_type     { 'time' }
	}
}

// scalar_type_name_public exposes the long type name for a ScalarType
// to other modules (and to code that bridges the closed enum into the
// string-named attribute carrier introduced by D3).
pub fn scalar_type_name_public(t ScalarType) string {
	return scalar_type_name(t)
}

// opt_scalar_type_name bridges an optional ScalarType into the optional
// type-NAME form the attribute carrier uses (D3). `none` and `string`
// both yield `none` (the unannotated default).
pub fn opt_scalar_type_name(t ?ScalarType) ?string {
	st := t or { return none }
	if st == .string_type { return none }
	return scalar_type_name(st)
}

// scalar_type_from_name maps a canonical long type-name string back to a
// runtime ScalarType. Sized numerics collapse to their base kind
// (`u8..u64`/`i8..i64` → int, `f16/f32/f64` → float) because the runtime
// value model has no sized representation — the precise name is preserved
// only on the attribute carrier / element `data_type` string. `string`,
// unknown names, and array suffixes (`T[]`) yield `none`.
pub fn scalar_type_from_name(name string) ?ScalarType {
	if name.ends_with('[]') {
		return none
	}
	return match name {
		'int', 'u8', 'u16', 'u32', 'u64', 'i8', 'i16', 'i32', 'i64' {
			ScalarType.int_type
		}
		'float', 'f16', 'f32', 'f64' { ScalarType.float_type }
		'bool'     { ScalarType.bool_type }
		'null'     { ScalarType.null_type }
		'date'     { ScalarType.date_type }
		'datetime' { ScalarType.datetime_type }
		'bytes'    { ScalarType.bytes_type }
		'decimal'  { ScalarType.decimal_type }
		'bigint'   { ScalarType.bigint_type }
		'duration' { ScalarType.duration_type }
		'period'   { ScalarType.period_type }
		'atom'     { ScalarType.atom_type }
		'time'     { ScalarType.time_type }
		else       { none }
	}
}

// type_name_is_auto_recoverable reports whether a bare CX scalar of this
// type round-trips through XML WITHOUT a `cx:attr-types` sidecar entry —
// i.e. the XML→CX attribute auto-typer reconstructs it from the lexical
// form alone. Only the default lexical types qualify: a bare `5` re-types
// to `int` (never `u16`, `i8`, `bigint` below the i64 ceiling), so the
// sized / non-lexical kinds always need the sidecar. (D3)
//
// The FRACTION half of that sentence used to read "`1.5` to `float`
// (never `decimal`/`f32`)" and that is not what the auto-typer does
// (issue 1251). Under OWNER RULING 2b (I1 stream 11) a bare FIXED-POINT
// fraction is a DECIMAL — exact, scale preserved — and only an
// exponent-form literal is a float, which is why a canonical float
// always carries its exponent (`1.5e0`). `try_autotype` in parser.v is
// the authority; read its "numeric fraction" arm.
//
// The XML `cx:attr-types` sidecar no longer reads this list: it decides per
// IMAGE, one rule for every type (RULED: SIDEC-1, #1585 — emitter_xml.v's
// `xml_attr_import_type`). The canonical CX annotation still reads it.
pub fn type_name_is_auto_recoverable(name string) bool {
	return name in ['int', 'float', 'bool', 'null', 'date', 'datetime', 'time']
}

// ScalarValue — the RP-1 inline scalar (§3.1). Was a five-variant sum type,
// which cost a heap box per value; now a 24-byte struct carrying its payload
// INLINE in a union. The name is kept (§3.1 calls it `Scalar`) so the three
// fields typed by it — Attribute.value, ScalarNode.value, MapEntry.key_value —
// and every type annotation in the tree stay exactly as they are.
//
// The pointer-typed member is what keeps this scannable: V's `contains_ptr`
// sees through the union, so a []Node or []Attribute is allocated with the
// SCANNABLE array constructor and vgc finds the string payloads. Verified in
// this tree, not assumed (§5 rules 1-2).
pub union ScalarPayload {
	i     i64
	f     f64
	b     bool
	s     string
	p_big &BigLimbs = unsafe { nil }
	d     DecFix
	// p_parts — a bytes value held as its parts (BytesParts; ScalarValue.parts)
	p_parts &BytesParts = unsafe { nil }
}

pub struct ScalarValue {
pub:
	vkind ScalarValueKind
	// big — the string-kind payload is `p_big`, a bigint's limbs, and the
	// image is rendered on string_value() (cx-core-data#62). It sits in the
	// padding after the kind byte, so sizeof(ScalarValue) stays 24 B.
	big bool
	// dec — the string-kind payload is `d`, a decimal's fixed point, and the
	// image is rendered on string_value() (cx-core-data#75). Same padding.
	dec bool
	// oct — the string-kind payload `s` is a bytes value's octets, and the
	// `0x…` image is rendered on string_value()
	// (https://github.com/cx-home/cx-private/issues/2052). Same padding.
	oct bool
	// parts — beside oct: the payload is `p_parts`, the value's octets as the parts they
	// were made of (BytesParts), joined once when a reader asks
	// (https://github.com/cx-home/cx-private/issues/2119 M1). Same padding.
	parts bool
	u     ScalarPayload
}

// DecFix — a decimal held as its value (cx-core-data#75): the sign, the
// magnitude as a u64 mantissa and the AUTHORED scale (the fraction length,
// trailing zeros included: `1.10` is {1, 110, 2}); a zero magnitude is never
// negative. 16 bytes, so it fits the payload union beside the string. Built
// only through numeric_exact_fix.v's constructors, which admit a fixed point
// only when its image renders (so every reader of the string gets one).
pub struct DecFix {
pub:
	neg   bool
	scale i32
	mant  u64
}

// BigLimbs — a bigint's value: its sign and its magnitude as little-endian
// base-10^8 limbs, no high zero limbs (none for zero, which is never
// negative). Immutable once built; nodes share it.
@[heap]
pub struct BigLimbs {
pub mut:
	// mut for the owned operations only (numeric_exact_big.v, cx-core-data#69):
	// a record is written solely by the caller holding its one reference
	neg   bool
	limbs []u64
}

pub struct NullValue {}

// scalar_value_str_public exposes scalar_value_str for binding code
// that needs the canonical string form of a ScalarValue (e.g.,
// lang/v/native/table.v for map-key emission to JSON). Just a
// re-export of the internal function.
pub fn scalar_value_str_public(v ScalarValue) string {
	return scalar_value_str(v)
}

fn scalar_value_str(v ScalarValue) string {
	return match v.kind() {
		.int_kind    { v.int_value().str() }
		.float_kind  { format_float(v.float_value()) }
		.bool_kind   { if v.bool_value() { 'true' } else { 'false' } }
		.null_kind   { 'null' }
		.string_kind { v.string_value() }
	}
}

fn format_float(v f64) string {
	// I1 L18 (W-14-float): the float surface is Tier-1 identity — the
	// CX-owned Ryū renderer (ryu_f64.v) owns the bytes; V's `f64.str()`
	// formatting policy can no longer re-hash stored documents.
	return cx_format_float(v)
}

// ── Leaf node types ───────────────────────────────────────────────────────────

pub struct TextNode {
pub mut:
	value string
}

pub struct ScalarNode {
pub mut:
	data_type ScalarType
	value     ScalarValue
}

pub struct AliasNode {
pub mut:
	name string
}

// HoleNode — the authorable VARIABLE HOLE `$name` (I1 row 9, E1 L78 +
// the audit-C4 collision MUST): a structural node kind, like AliasNode
// (NOT a 12th scalar kind — L60 makes that a major-version event). Bare
// `$x` in a data body is a hole; the STRING "$x" spells `'$x'` (its
// quotes are canonical — needs-quote covers $-leading images), so
// `[total $x]` and `[total '$x']` carry different bytes and different
// Tier-1 addresses. `[?quote]` results lower bare bindings to this node,
// which is how quoted trees acquire authorable canonical text (and
// addresses); `[?eval]` lowers it back to a ProgramBinding. The XML
// projection is the emitter-internal `cx:var` carrier.
pub struct HoleNode {
pub mut:
	name string
}

@[heap]
pub struct CommentNode {
pub mut:
	value   string
	is_line bool   // true for `# line` form; false for `[- block ]` form
	// run_offset — where this comment sat INSIDE the preceding text run,
	// as a byte offset into that run's value (#829, RULED: 829-1c).
	// PRESENTATION ONLY, like `pos` (#792): canonical form strips comments
	// (lexicon [L2]/[L3]), so this never reaches a hash. It exists so the
	// LOSSLESS lane can re-place a mid-run comment without SPLITTING the
	// run into two text nodes — #469 closed exactly that split, because
	// splitting moves the strict-canonical hash. `none` on every comment
	// that is not mid-run.
	run_offset ?int
	// meta_attr_index — where this comment sat inside the ELEMENT-META
	// zone, as the number of attributes that preceded it (#829 remainder).
	// The meta zone is a second place a comment can sit that is neither a
	// text run nor a body-item position, so `run_offset` does not reach it:
	// `[config [; c ] env=dev]` re-emitted as `[config env=dev [; c ]]`,
	// because meta-zone comments are retained by PREPENDING them to the
	// element's items and the emitter writes attributes before items.
	//
	// PRESENTATION ONLY on the same terms as run_offset — canonical strips
	// comments, so no hash sees this, and the node stays exactly where it
	// is in `items`; only the CX emitter consults the stamp and lifts the
	// comment back into the meta run.
	//
	// Set ONLY when at least one attribute FOLLOWS the comment (index <
	// attrs.len). A meta-zone comment with nothing after it is already
	// emitted correctly as a leading body item, and that is the shape the
	// multiline lane renders as its own line — `[a [;c] [b 1]]` round-trips
	// today and must keep doing so.
	meta_attr_index ?int
}

@[heap]
pub struct PINode {
pub mut:
	target string
	data   ?string
}

@[heap]
pub struct XMLDeclNode {
pub mut:
	version    string
	encoding   ?string
	standalone ?string
}

@[heap]
pub struct CXDirectiveNode {
pub mut:
	attrs []Attribute
	// Directives may carry an `&anchor` and/or nested elements.
	// Historically used by the RETIRED standalone-fragment form
	// `[?cx frag &name [body :TYPE :flags]]` (I5 stream 1: fragments
	// are anchored top-level type declarations, spec/03-approved/core/schema.md §8);
	// the capacity stays for any future directive that nests a body,
	// and legacy texts still PARSE into it (schema load rejects them).
	// Other directives populate these as none / empty. ast_bin format
	// version 4 carries them; v1-3 decoders see the attrs-only shape.
	anchor ?string
	items  []Node
}

pub struct EntityRefNode {
pub mut:
	name string
}

// InterpolationNode carries a CX value-interpolation form `[?=EXPR]`
// (grammar v3.5 [58]). The CX parser captures EXPR as opaque
// text — bracket-balanced characters between `[?=` and the matching
// `]` — and stores it here. The program evaluator parses EXPR
// as CXPath at evaluation time; pre-evaluator tooling (formatters,
// hashers, diff) treats this node as opaque preserved structure.
pub struct InterpolationNode {
pub mut:
	// Captured expression text (the `EXPR` body, leading/trailing
	// whitespace trimmed). Stored verbatim; not parsed as CXPath at
	// CX-parse time.
	expr string
}

// EvalDirectiveNode carries a program evaluation directive form
// `[?Name (S Attribute)* (S BodyItem)* S? ]` (grammar v3.5 [59],
// ). Reserved EvalNames (`if`, `for`, `with`,
// `cond`, `include`, `def`, `use`, `let`, `fn`, `match`, `try`) parse
// into this node. The program evaluator dispatches on `name` and
// reads `attrs` (with BracketBody values where present) and `items`.
// Inert outside program evaluation context; round-trips as opaque
// preserved structure R5.
@[heap]
pub struct EvalDirectiveNode {
pub mut:
	name  string
	attrs []Attribute
	items []Node
}

pub struct RawTextNode {
pub mut:
	value string
}

@[heap]
pub struct BlockContentNode {
pub mut:
	items []Node
}

// DocumentNode carries a whole CX document as one Node value (design D7 /
// codec.md §1). Field layout mirrors `Document` exactly so the converters
// below are field copies.
@[heap]
pub struct DocumentNode {
pub mut:
	prolog   []Node
	doctype  ?DoctypeDecl
	elements []Node
}

// doc_to_node wraps a parsed `Document` as a transparent `DocumentNode`.
pub fn doc_to_node(doc Document) Node {
	return mk_document_node(DocumentNode{
		prolog:   doc.prolog
		doctype:  doc.doctype
		elements: doc.elements
	})
}

// node_to_doc unwraps any Node to a `Document` for emission. A `DocumentNode`
// restores its prolog/doctype/elements verbatim; any other node becomes a
// single-element document (the bare-node convenience form).
pub fn node_to_doc(n Node) Document {
	if n.is_document_node() {
		d := n.document_node()
		return Document{
			prolog:   d.prolog
			doctype:  d.doctype
			elements: d.elements
		}
	}
	return Document{
		elements: [n]
	}
}

// ── Collection literal nodes (grammar v3.6) ─────────────────────────
//
// Three new container Item kinds per spec/03-approved/core/cxdm.md §2.4–§2.6:
//   - SequenceNode: source `(a, b, c)`. Flat per CXDM §1 sequence-flat
//     principle; nested SequenceNodes flatten on construction at the parse /
//     AST-build layer (the parser delivers the flattened form). Used for
//     query results, union expressions, iteration sources.
//   - ArrayNode: source `[a, b, c]`. Nested-preserving; arrays inside arrays
//     keep their structure. Used for positional directive slots, structured
//     data, JSON-array round-trip.
//   - MapNode: source `{k: v, k: v}`. Atomic-keyed entries; duplicate keys
//     are W014 / parse error. Used for JSON-object round-trip and
//     keyword-style directive parameters.
//
// Wire-level encoding: ast_bin v6 tags 0x0F / 0x10 / 0x11 (spec/03-approved/core/ast-bin.md
// §4.1). Capability bit 29 (spec/03-approved/core/abi.md §1.5) signals support.
@[heap]
pub struct SequenceNode {
pub mut:
	items []Node
}

@[heap]
pub struct ArrayNode {
pub mut:
	items []Node
}

// MapEntry carries one `key: value` pair inside a MapNode. The key is held
// as a flattened scalar (type-tag + value) per ast_bin §4.3; reconstruction
// into a typed AST node happens at host-language materialization time.
pub struct MapEntry {
pub mut:
	key_type  ScalarType   // string | int | float | bool | date | datetime | bytes
	key_value ScalarValue  // canonical-string-formatted scalar value
	// RULED: MSS-4 (#917) — a DECLARATION-ONLY entry `{k: ::T}` declares the
	// field with kind T and its value is ABSENT (not null;
	// check-null-absence-conflation). Its `value` is the inert null
	// placeholder mk_decl_value(T) builds — a null scalar whose flags carry
	// node_flag_decl and whose payload is the kind — and consumers MUST NOT
	// read it: value reads of a declared entry are ABSENT (#584 presence
	// semantics). e.decl_kind() answers T ('' for a valued entry) and
	// e.is_decl() whether it is one. The kind draws from [157] KindName
	// (is_valid_kind_tag), optionally `[]`-suffixed.
	//
	// The kind used to be a `decl_kind string` field of its own: 16 B on
	// every entry of every map for a shape almost no map has, which made an
	// entry 72 B instead of 56 (cx-core-code#133: a set member is an entry;
	// cx-private#1869: a parsed JSON object is one per field).
	value Node
}

@[heap]
pub struct MapNode {
pub mut:
	// es — the entries, in insertion order. READ THEM THROUGH entries() (or
	// len()): a set-shaped grown map may hold its members in its MapGrow's
	// key store instead (cx-core-code#133), and then `es` is empty and only
	// entries() answers them. Writers build `es` on a node they own.
	es []MapEntry
	// idx — the lookup indexes for a WIDE map (#1240-Q1, RULED 2026-09-05),
	// or nil. Behind a POINTER because two inline `map[string]int` fields cost
	// their allocation on every map whether indexed or not: `bench/repr`
	// measured the json and cx lanes at 22.5× live against a pinned 7.95×,
	// ≈900 B per map over 32,000 four-entry records, before this was a
	// pointer. Now a small map pays 8 bytes and allocates nothing.
	//
	// A LOOKUP CACHE, not representation: insertion order (cxdm §2.6),
	// `nodes_equal`, canonical bytes and iteration order all read `entries`
	// and never this field, and `runtime_representation.md` §2's transparency
	// rule covers it.
	//
	// Immutable once published: mk_map_node is the single funnel, every
	// mutation path rebuilds through it, and nothing writes it later — so a
	// map shared across par_eval workers needs no synchronization. The one
	// exception is a GROWN map (map_grow.v, cx-private#1820 §2): its `idx.grow`
	// tables gain the slots of entries appended past its own length, by the
	// single writer that claim protocol admits, and every lookup through it
	// ignores a position at or past its own length — read through
	// MapIndexes.image_pos / kind_pos, never the two maps directly.
	idx &MapIndexes = unsafe { nil }
}

// ShapedMap is a SHAPE-SHARED record map (cx-private#1925, RP-6 = (a);
// cx-core-data#91): the map whose entries are (shape.keys[i]'s key, vals[i])
// in order. A reader that makes many records of one key vector (a CSV header,
// a page of JSON objects, an SQL result's columns) builds the vector ONCE and
// each record carries its values only. A node holds it under node_flag_shaped
// (p_shaped_map, nkind .map_node). 16 B: a shaped record used to be a whole
// MapNode of 88 (its `es`, `idx` and `mat` unused, and a 32-byte array header
// over a length the shape already holds).
//
// Representation, not semantics (runtime_representation.md §2): every
// observable is the entry view. `map_node()` answers it MATERIALIZED (a fresh
// MapNode with those entries), so a reader of `.entries` is correct untouched;
// hot readers go through map_is_shaped / map_shape_or_nil / map_shaped_vals.
// `map_raw()` refuses it. A shaped map is never a grown map (map_grow.v): a put
// of an absent key copies it out to plain entries first. Immutable once
// published: `vals` is set before mk_shaped_map_node and never written after.
@[heap]
pub struct ShapedMap {
pub:
	shape &MapShape // never nil
	vals  &Node     // shape.keys.len values, in key order
}

// MapShape is the key vector a family of shape-shared maps shares
// (cx-private#1925). Immutable once built: its keys are plain (no
// declaration entry, no compound key, no two entries with one kind-qualified
// key), and `idx`, for a wide shape, indexes the positions once for every map
// of the shape. Built by mk_map_shape only.
@[heap]
pub struct MapShape {
pub:
	keys []MapEntry
	idx  &MapIndexes = unsafe { nil }
}

// MapIndexes holds a wide map's two lookup indexes. TWO, because the two
// identities in the language are different and both must be exact:
//
//   • by_image — key IMAGE → the FIRST entry with that image. What
//     `Node.map_get` / `map_has` compare (`key_image_is`, kind-agnostic).
//   • by_kind — `<kind>\0<normalized image>` → the FIRST entry with that key.
//     What the map SURFACE compares: `[$map:get]` / `[$map:contains]` are
//     kind-strict, so `[$map:get {1: a, '1': b} '1']` answers `b`.
//
// `map_index_key` is the one place the qualified key is spelled, and the
// code-layer normalization (`map_native_norm_image`) delegates to it, so the
// probe and the index cannot drift.
//
// An INT-KEYED map (every key a plain int — a join lookup, cx-core-data#87)
// answers both questions from ONE int-keyed table instead (`int_keyed`): an
// int's image and its qualified key are both its canonical decimal, so a probe
// that is no int's canonical decimal is no entry's key, and any other is
// exactly one int (keyed_probe_int). The two string maps held a fresh key
// string per entry each, ~345 B an entry; the table is ~15.
//
// Read every index through image_pos / kind_pos; an index map_build_indexes
// built and its holder owns alone grows through append_entry.
pub struct MapIndexes {
pub mut:
	by_image map[string]int
	by_kind  map[string]int
	// grow — a grown map's shared growth buffer and its tables (map_grow.v,
	// cx-private#1820 §2), nil for an index mk_map_node built. When set, the
	// two maps above are empty and image_pos / kind_pos read the tables.
	grow &MapGrow = unsafe { nil }
	// lazy — a LAZY map's source and what it built (map_lazy.v,
	// cx-core-code#272), nil otherwise. When set, every other field is empty:
	// image_pos / kind_pos ask the index the source's entries build, on the
	// first lookup.
	lazy &MapLazy = unsafe { nil }
	// rlog — set only on the ONE index a grown buffer's replace log hands its
	// values (map_grow.v, cx-core-code#411): a map whose idx carries it reads
	// its entries as the buffer's first es.len slots overlaid by the log's
	// first es.cap - es.len records, and its `es` carries no data until
	// entries() builds it.
	rlog &MapRlog = unsafe { nil }
mut:
	// int_keyed / ints / slots / mask — the int-keyed index (above): `ints[p]`
	// is entry p's int, and `slots` an open-addressing table over them
	// (int_hash; slot → the FIRST position holding that int, + 1; 0 = empty;
	// load <= 2/3). When set, by_image / by_kind are empty.
	int_keyed bool
	ints      []i64
	slots     []u32
	mask      int
}

// map_index_threshold — the entry count at which a map gains its lookup
// indexes. Below it the ordered scan is cheaper than the probe plus the
// indexes' own cost; above it the scan is the O(n) #1240 names.
pub const map_index_threshold = 64

// ── Iterator value kind ───────────────────────────────────────────
//
// IteratorNode is the lazy + memoized stream value kind, sitting
// alongside the existing Sequence / Array / Map kinds (CXDM
// §2). Two foundational properties:
//
//   - LAZY: items are not computed until consumed. `iterate(IteratorNode)`
//     materializes — until then the source is just a description.
//   - MEMOIZED: once consumed, items are stashed in `memo`. Subsequent
//     pulls of the same iterator (e.g. `[?def $foo ITER]` re-walked)
//     return the memoized snapshot rather than re-evaluating.
//
// Identity-only equality — two IteratorNode values are
// equal iff they share the same backing heap allocation. The struct
// is `@[heap]`-annotated so V allocates each construction on the heap
// and propagates the pointer through sum-type copies; `nodes_equal()`
// compares the pointer addresses. This sidesteps "should two freshly-
// constructed iterators with identical sources compare equal?" in
// favour of pointer-style identity (Python's `iter(x) != iter(x)`
// model).
//
// W3a / W3b foundation surface — the `source_kind` discriminator
// catalogs which generator the iterator wraps. For W3a only
// `iter_range` is supported (range(start, end, step) sugar / builtin);
// W3c grafts the combinator family (`iter_map`, `iter_filter`,
// `iter_take`, `iter_drop`, `iter_concat`) when [?map] / [?filter] /
// [?take] / [?drop] gain result-form return types.
//
// `source_args` carries the already-evaluated argument list captured at
// iterator construction time — for `iter_range` that's [start, end,
// step] scalar nodes. The eval-side `pull_iterator_to_end()` helper
// (vcx/code/eval.v) dispatches on `source_kind` to do the actual pull.
//
// `single_use` (D25) marks iterators backed by an external stream
// (network / large file) whose source cannot be re-walked — once
// `exhausted == true` the memo is the only valid snapshot, and a
// second consumer that arrives *during* iteration is an error. W4-C
// wires this for HTTP body streaming; W3a constructs all iterators
// with `single_use = false`.
//
// Render-materialize semantics: every host-language emitter (cx, json,
// xml, md, semantic, yaml/toml — and the test-side renderer) FORCE-
// MATERIALIZES the iterator before serializing. This is 
// "lazy iterators become eager Sequences at the host boundary." The
// emitter calls `iterate(Node(iter))` (which appends to memo + flips
// `exhausted`) and then renders the resulting `[]Node` in the paren-
// comma `(a, b, c)` form matching SequenceNode.
@[heap]
pub struct IteratorNode {
pub mut:
	// Discriminator selecting which generator backs this iterator.
	// W3a ships `iter_range` only; combinator kinds land in W3c.
	source_kind IteratorSourceKind
	// Evaluated source arguments. For `iter_range` this is the
	// [start, end, step] scalar tuple. For combinators (W3c) this is
	// the upstream iterator(s) + the projection / predicate function.
	source_args []Node
	// Memoization buffer. Appended on each pull; full on `exhausted`.
	memo []Node
	// Marks the iterator as fully pulled — `iterate()` returns `memo`
	// as-is on subsequent calls instead of re-pulling.
	exhausted bool
	// Incremental pull cursors (stream 17 W1, EV-PULL): how far into
	// the SOURCE this combinator has read (`consumed`), plus the
	// position inside the current inner collection for nesting kinds
	// (`consumed_inner` — flatten/chunks). memo remains the yielded
	// prefix; sources memoize, so a child re-reads source.memo by
	// index — no buffering beyond the memos.
	consumed       i64
	consumed_inner i64
	// err_terminal marks a combinator whose pull hit an err-valued
	// transform/predicate result (§9.2 short-circuit surfacing at the
	// FORCE point under EV-PULL): memo holds exactly the err value;
	// the program-result boundary unwraps it BARE.
	err_terminal bool
	// external-stream marker. W4-C wires this; W3a
	// constructs all iterators with `single_use = false`.
	single_use bool
	// trim marks a SINGLE-READER iterator (code.md §6.7, cx-private#1866
	// (a)): one written in place as a combinator's source — never bound,
	// stored, captured or returned — so the one combinator reading it is
	// the only reader there can be. Each read drops the memo prefix below
	// the item read; memo_base is the absolute index of memo[0] (0 for
	// every iterator that is not trimmed, so memo[i] is item i as before).
	trim      bool
	memo_base i64
	// host — the evaluator's per-iterator state, opaque to Ring 0 (in
	// cx-core-code: the parked transform closure, its IterClosureEntry).
	// The iterator OWNS it: the collector keeps it exactly as long as the
	// iterator is reachable and reclaims the two together (cx-private#1895 —
	// a process-wide id -> entry registry kept every dead iterator's
	// transform and captured scope alive, ~4.4 KB each, so a per-record lazy
	// chain grew without bound). A declared pointer member, so the
	// IteratorNode allocation is scanned. Never serialized: ast_bin carries
	// source_args only.
	host voidptr
}

// IteratorSourceKind catalogs which generator backs an IteratorNode.
// W3a shipped `iter_range`; W3c grafts the combinator family per
//
// Combinator slot semantics — what `source_args` carries per kind:
//
//   iter_range        [start, end, step?] scalar ints
// iter_range_open [start, step?] scalar ints; the
//                     end is implicit (unbounded). Materialising the
//                     iterator without :take/:take-while is an error.
//   iter_map          [src_iter, closure_sentinel]
//   iter_filter       [src_iter, closure_sentinel]
//   iter_take         [src_iter, count_scalar]
//   iter_drop         [src_iter, count_scalar]
//   iter_concat       [src_iter_1, src_iter_2, ...]
//   iter_chain        alias of iter_concat — recorded as iter_concat at
//                     construction time so the dispatch is uniform
//   iter_zip          [src_iter_1, src_iter_2, ...] — emits per-position
//                     sequence tuples up to shortest-source length
//   iter_enumerate    [src_iter] — emits (i, item) pairs
//   iter_chunks       [src_iter, count_scalar] — emits sub-sequences of
//                     `count` items each (final chunk may be short)
//   iter_cycle        [src_iter, max_scalar] — repeats source up to
// `max` total items (bounded; no
//                     unbounded cycle currently)
//   iter_scan         [src_iter, closure_sentinel, init_value] — emits
//                     running fold prefixes (init, f(init, a), f(.., b)..)
//   iter_flatten      [src_iter] — flattens one level of sequence nesting
//   iter_partition    [src_iter, closure_sentinel] — emits 2-tuple of
//                     (truthy_seq, falsy_seq); terminal-ish but typed
//                     as iterator-of-two-sequences
//   iter_group_by     [src_iter, closure_sentinel] — emits map of
//                     key -> sub-sequence
//   iter_reduce       reserved slot — `[?reduce]` is terminal (returns
//                     a scalar). Listed for completeness; constructing
//                     an IteratorNode with this kind is invalid (the
//                     reduce directive materialises promptly).
pub enum IteratorSourceKind {
	iter_none       // unset / placeholder
	iter_range      // range(start, end, step) — W3a
	iter_range_open // range(start, _open_end_, step?) — W4-A
	                // Unbounded; source_args is [start, step?] (no end).
	                // Materialising without `:take` / `:take-while` raises
	                // CXER0100.
	iter_map        // [?map src :using f]                       — W3c
	iter_filter     // [?filter src :where pred]                 — W3c
	iter_take       // [?take n src]                              — W3c
	iter_drop       // [?drop n src]                              — W3c
	iter_concat     // [?concat A B C] / [?chain A B C]           — W3c
	iter_chain      // alias slot (concat semantics)              — W3c
	iter_zip        // [?zip A B …]                               — W3c
	iter_enumerate  // [?enumerate src]                           — W3c
	iter_chunks     // [?chunks n src]                            — W3c
	iter_cycle      // [?cycle src :max N]                        — W3c
	iter_scan       // [?scan src :using f :init v]               — W3c
	iter_flatten    // [?flatten src]                             — W3c
	iter_partition  // [?partition src :where pred]               — W3c
	iter_group_by   // [?group-by src :key f]                     — W3c
	iter_reduce     // [?reduce] terminal — reserved              — W3c
	iter_iterate    // [$iterate f seed] — functional progression — gen-reshape
	                // source_args is [f_value, seed]; statically infinite
	                // (emits seed, f(seed), …); forcing whole without a
	                // bound raises CXER0100. Closure applied per pull.
	iter_unfold     // [$unfold f seed] — general anamorphism      — gen-reshape
	                // source_args is [f_value, seed]; f returns () (stop) or a
	                // 2-element [value, next-state] Array. Force-realizable
	                // (runs to () with a host budget backstop).
	iter_net_accept // [$net:accept-iter listener] — pulls one accepted [socket]
	                // per iteration (net.md §3.3); source_args is [listener-handle].
	                // Statically infinite (terminates only on listener close /
	                // a [?take]/[?while] bound). The accept lives in eval.v.
	iter_http_accept // [$http:accept-iter server] — pulls one accepted connection
	                 // per iteration and yields an [exchange] (http.md §3.5);
	                 // source_args is [http-server-handle]. Same lifecycle as
	                 // iter_net_accept; the accept + exchange-wrap live in eval.v.
	iter_sse_events  // [$http:sse-events source] — reads one SSE frame off the
	                 // held-open [sse-source] connection per iteration and yields
	                 // the parsed [event] (http.md §3.6); source_args is
	                 // [sse-source-handle]. Single-use; clean EOF = absence. The
	                 // live frame read + auto-reconnect live in eval.v.
	iter_ws_messages // [$http:ws-messages conn] — reads frames off the held-open
	                 // [ws-conn] connection per iteration and yields one ASSEMBLED
	                 // [message] (http.md §3.7); source_args is [ws-conn-handle].
	                 // Single-use; Ping/Pong are consumed and answered silently and
	                 // a Close ends the walk, so clean end-of-stream is absence.
	                 // The mirror of iter_sse_events one protocol over: the live
	                 // frame read lives in the same pack's walker.
	iter_net_line    // [$net:line-iter sock] — yields one CRLF/LF-stripped line off
	                 // the socket per iteration until EOF (net.md §3.4); source_args
	                 // is [socket-handle]. The read lives in eval.v.
	iter_smtp_accept // [$smtp:accept-iter server] — drives the PURE smtp state
	                 // machine per accepted connection and yields one
	                 // [smtp-exchange] per completed DATA — NOT per connection,
	                 // because a connection can carry several messages
	                 // (smtp.md §3.6); source_args is [smtp-server-handle].
	                 // Same unbounded-server lifecycle as iter_http_accept.
	iter_imap_pull   // [$imap:fetch …] / [$imap:idle …] / [$imap:accept-iter S]
	                 // — ONE pull source for all three of cx-platform/imap's
	                 // live iterators (imap.md §3.4, §3.7); source_args is
	                 // [an [imap-pull handle= kind=] value]. A FETCH 1:* is
	                 // unbounded server data, an IDLE is a held-open stream
	                 // and an accept loop never ends, so none is eagerly
	                 // materialised: all three are consumed by [?for].
	iter_net_chunk   // [$net:chunk-iter sock n] — yields one up-to-n-byte chunk off
	                 // the socket per iteration until EOF (net.md §3.4); source_args
	                 // is [socket-handle, n]. The read lives in eval.v.
	iter_host_pull   // a FINITE live source the code layer pulls one item at a
	                 // time (cx-core-data#66) — [$io:line-iter H] first (io.md
	                 // §3.4, cx-core-code#102); source_args is [name, state…],
	                 // the name a pull hook the code layer registers. Bounded by
	                 // its source (a file by its size), so statically finite:
	                 // never refused by the generator budget, materialisable
	                 // ([$count], a bound value). Single-use after its first
	                 // walk. A live walk: no §4.7 wire code (encodes 0xFF).
}

// new_iterator constructs an IteratorNode wrapping `source_kind` with
// the already-evaluated `source_args` list. The iterator starts empty
// (`memo = []`, `exhausted = false`, `single_use = false`).
//
// Identity is the heap-allocation address: because IteratorNode is
// `@[heap]`, V allocates each construction on the heap and propagates
// the pointer through sum-type copies (the Node sum holds the struct
// by reference, not by value). Two IteratorNode values compare equal
// in `nodes_equal()` iff their backing pointers match.
// The `id` field is left as a derived nonce (currently always 0 — the
// heap address is the real identity); reserved for future explicit
// labeling if needed.
pub fn new_iterator(source_kind IteratorSourceKind, source_args []Node) Node {
	return mk_iterator_node(IteratorNode{
		source_kind: source_kind
		source_args: source_args
	})
}

// iterator_to_sequence is the host-boundary materialization helper
// Returns the iterator's already-memoized items as
// a SequenceNode. This is the SHALLOW form — it does NOT pull from
// the source generator (that lives in `code/eval.v` because the
// generator dispatch depends on the program-AST sum type which is
// not visible from the `cx` module).
//
// Emitters call this when they encounter an IteratorNode mid-render;
// the eval pipeline is responsible for pulling the iterator first
// (via `iterate()`) so by the time the value reaches an emitter the
// `memo` already holds the full snapshot. The emitter's call here is
// a defence-in-depth render of whatever has accumulated — if the
// iterator was never pulled, the emitter emits the empty sequence
// `()`. The exhaustive-pull path runs in eval before host handoff.
pub fn iterator_to_sequence(iter IteratorNode) SequenceNode {
	return SequenceNode{ items: iter.memo.clone() }
}

// ── Declaration types ─────────────────────────────────────────────────────────

pub enum EntityKind {
	ge
	pe
}

pub type EntityDef = string | ExternalEntityDef

pub struct ExternalEntityDef {
pub mut:
	external_id ExternalID
	ndata       ?string
}

pub struct ExternalID {
pub mut:
	public ?string
	system ?string
}

@[heap]
pub struct DoctypeDecl {
pub mut:
	name        string
	external_id ?ExternalID
	int_subset  []Node
}

@[heap]
pub struct EntityDeclNode {
pub mut:
	kind EntityKind
	name string
	def  EntityDef
}

@[heap]
pub struct ElementDeclNode {
pub mut:
	name        string
	contentspec string
}

pub struct AttDef {
pub mut:
	name     string
	att_type string
	default  string
}

@[heap]
pub struct AttlistDeclNode {
pub mut:
	name string
	defs []AttDef
}

@[heap]
pub struct NotationDeclNode {
pub mut:
	name      string
	public_id ?string
	system_id ?string
}

// PEReferenceNode carries a parameter-entity reference `%name;`
// (grammar [68]) that appears as a DeclSep [39] inside a DOCTYPE
// internal subset. Stored OPAQUE — the name only — and NEVER
// expanded (CX has no PE machinery); it round-trips verbatim to
// `%name;` in both CX and XML. Adding this node fixes the prior
// defect where a `%name;` in the int-subset broke the CX parse loop
// (and was silently dropped by the XML reader).
pub struct PEReferenceNode {
pub mut:
	name string
}

pub enum ConditionalKind {
	include
	ignore
}

@[heap]
pub struct ConditionalSectNode {
pub mut:
	kind   ConditionalKind
	subset []Node
}

// ── The node access API (RP-2, cxdm_representation.md §4) ────────────────────
//
// Every read, test and construction of a `Node` outside this file goes through
// these functions; the representation is touched ONLY here (§5 rule 4). At the
// RP-1 flip these BODIES changed and not one call site moved — which is the
// property the whole pre-pass was for, and it held across ~7,600 sites.
//
// One naming rule, thirty instances: variant `Foo` gives kind `.foo`, predicate
// `n.is_foo()`, accessor `n.foo()`, constructor `mk_foo(v)`.
//
// TWO RETURN CONVENTIONS, and the reason is the representation, not taste:
//   - the 22 COMPOUND kinds live behind a pointer, so `n.element()` returns
//     `&Element` and ALIASES the payload, exactly as the boxed variant did;
//   - the 8 INLINE kinds have no heap object to point at, so `n.text_node()`
//     returns `TextNode` BY VALUE, built from the header. Measured before
//     choosing: those kinds have 545 reads and 1 mutation across the tree, so a
//     24-byte copy on read costs nothing and there was nothing to alias.
//
// An accessor called on the wrong kind panics, exactly as `as` did.


// NodeKind names the CXDM node kinds. Declared `as u8` so the Node header is
// two bytes of tag rather than eight — that is what keeps the struct at 24.
//
// `invalid` is the ZERO, on purpose, and it is not a kind (#1219). A `Node`
// nobody assigned — a `[]Node{len: n}` slot, a struct field left unset, a
// `map[string]Node` miss — is all zero bytes; whatever member sits at 0 is
// what that node CLAIMS to be. When that member was `element`, an unassigned
// node answered `is_element()` true over a nil payload, and the 22 compound
// accessors had to paper over it by handing back an empty payload. The sum
// type never had this hole (its zero was a real empty `Element{}`), the compact
// carrier does, and the only sound answer is a zero that claims NOTHING: every
// kind predicate says no, `kind()` says `.invalid`, and an accessor on it
// panics by name instead of dereferencing nil. Nothing constructs `.invalid`
// deliberately; `mk_*` are the only constructors and each names its kind.
pub enum NodeKind as u8 {
	invalid
	element
	text_node
	scalar_node
	alias_node
	hole_node
	comment_node
	pi_node
	xml_decl_node
	cx_directive_node
	entity_ref_node
	raw_text_node
	block_content_node
	entity_decl_node
	element_decl_node
	attlist_decl_node
	notation_decl_node
	pe_reference_node
	doctype_decl
	conditional_sect_node
	interpolation_node
	eval_directive_node
	sequence_node
	array_node
	map_node
	path_node
	match_node
	modify_node
	document_node
	iterator_node
	lazy_record
	native_held
}
// kind returns the node's CXDM kind.
pub fn (n Node) kind() NodeKind {
	return n.nkind
}

// name returns the kind's spelling — for diagnostics and error messages.
pub fn (k NodeKind) name() string {
	match k {
		.invalid { return 'Invalid' }
		.element { return 'Element' }
		.text_node { return 'TextNode' }
		.scalar_node { return 'ScalarNode' }
		.alias_node { return 'AliasNode' }
		.hole_node { return 'HoleNode' }
		.comment_node { return 'CommentNode' }
		.pi_node { return 'PINode' }
		.xml_decl_node { return 'XMLDeclNode' }
		.cx_directive_node { return 'CXDirectiveNode' }
		.entity_ref_node { return 'EntityRefNode' }
		.raw_text_node { return 'RawTextNode' }
		.block_content_node { return 'BlockContentNode' }
		.entity_decl_node { return 'EntityDeclNode' }
		.element_decl_node { return 'ElementDeclNode' }
		.attlist_decl_node { return 'AttlistDeclNode' }
		.notation_decl_node { return 'NotationDeclNode' }
		.pe_reference_node { return 'PEReferenceNode' }
		.doctype_decl { return 'DoctypeDecl' }
		.conditional_sect_node { return 'ConditionalSectNode' }
		.interpolation_node { return 'InterpolationNode' }
		.eval_directive_node { return 'EvalDirectiveNode' }
		.sequence_node { return 'SequenceNode' }
		.array_node { return 'ArrayNode' }
		.map_node { return 'MapNode' }
		.path_node { return 'PathNode' }
		.match_node { return 'MatchNode' }
		.modify_node { return 'ModifyNode' }
		.document_node { return 'DocumentNode' }
		.iterator_node { return 'IteratorNode' }
		.lazy_record { return 'LazyRecord' }
		.native_held { return 'NativeHeld' }
	}
}

fn node_kind_panic(want string, n Node) string {
	if n.nkind == .invalid {
		// The zero value (#1219): a Node nobody assigned. Name it as such — the
		// caller is reading an unset field, an unfilled slot or a map miss.
		return 'cx: node accessor `${want}()` called on an INVALID (zero-valued, never-assigned) node'
	}
	return 'cx: node accessor `${want}()` called on a ${n.kind().name()} node'
}

// node_nil_payload_panic names a compound node whose kind is set but whose
// payload pointer is nil. No constructor produces one (every `mk_*` boxes a
// value), so reaching it means the header and the payload disagree — a torn
// or corrupted node — and the sound response is to say so, not to hand back an
// empty payload that lets the caller continue on a fiction.
fn node_nil_payload_panic(kind string, n Node) string {
	return 'cx: ${kind} node has a nil payload — header/payload disagree (torn or corrupted node)'
}

// invalid_node_panic is the message for a kind dispatch (an emitter, a codec)
// that meets the zero Node. The node is not malformed input — no parser makes
// one — it is an unset field, an unfilled slot or a map miss that escaped its
// producer, and the dispatch names itself so the producer can be found.
pub fn invalid_node_panic(where string) string {
	return 'cx: ${where}: an INVALID (zero-valued, never-assigned) node reached a kind dispatch — an unset field, an unfilled slot or a map miss escaped its producer (#1219)'
}

// invalid_scalar_type_panic is the same message for a ScalarType dispatch that
// meets `invalid_type`. Every scalar constructor resolves the ascription before
// it stores one, so a scalar node never carries it; a bare ScalarType can.
pub fn invalid_scalar_type_panic(where string) string {
	return 'cx: ${where}: ScalarType.invalid_type (an unset ascription) reached a type dispatch — the caller passed a data_type it never set (#1211)'
}

// str renders a Node for a diagnostic. It exists because the flip made the
// AUTOGENERATED one a segfault, and nothing catches that: `Node` carries a
// `union`, V's derived `str()` prints EVERY member of a union, and reading
// `u.s` (a string header) out of a node whose payload is an i64 dereferences
// a garbage pointer. It is unreachable by grep — `${n}` names no method —
// and a deprecation probe on `str` does not fire for interpolation either;
// the crash is in V-generated code that only the runtime ever sees. Worse,
// the derived `Element`/`Document`/`MapEntry` printers recurse INTO it, so
// `${el}` in an assert message crashed just as hard as `${node}` did.
//
// Defining it here removes the whole class at once: V prefers a declared
// `str()` over the derived one for nested fields too, so `${el}` and
// `${doc}` are safe again by construction rather than by a sweep that has
// no way to be complete. `ScalarValue` has carried exactly this method
// since before the flip (nav.v) — for exactly the same reason.
//
// The form is the kind, plus the payload for the kinds that HAVE a small
// one. The sum type's derived printer dumped the whole subtree; nothing in
// the tree parsed that dump, and a recursive spill is the wrong thing to
// put behind an accidental interpolation. Callers that want the document
// text ask for it by name (`cx_emit_node_str`).
pub fn (n Node) str() string {
	return match n.nkind {
		.scalar_node {
			'Node(${scalar_type_name(n.skind)} ${scalar_value_str(n.scalar_value())})'
		}
		.text_node, .alias_node, .hole_node, .entity_ref_node, .raw_text_node,
		.pe_reference_node, .interpolation_node {
			'Node(${n.kind().name()} ${unsafe { n.u.s }})'
		}
		else {
			'Node(${n.kind().name()})'
		}
	}
}

// ── predicates ──────────────────────────────────────────────────────────────

// is_valid reports whether n is a node at all — false for the zero value
// (#1219): an unset field, an unfilled `[]Node{len: n}` slot, a map miss. The
// kind predicates below all answer false for it too; this is the one to ask
// when "unset" is a legitimate state a site wants to name.
pub fn (n Node) is_valid() bool {
	return n.nkind != .invalid
}

// is_element reports whether n is a Element.
pub fn (n Node) is_element() bool {
	return n.nkind == .element
}

// is_text_node reports whether n is a TextNode.
pub fn (n Node) is_text_node() bool {
	return n.nkind == .text_node
}

// is_scalar_node reports whether n is a ScalarNode.
pub fn (n Node) is_scalar_node() bool {
	return n.nkind == .scalar_node
}

// is_alias_node reports whether n is a AliasNode.
pub fn (n Node) is_alias_node() bool {
	return n.nkind == .alias_node
}

// is_hole_node reports whether n is a HoleNode.
pub fn (n Node) is_hole_node() bool {
	return n.nkind == .hole_node
}

// is_comment_node reports whether n is a CommentNode.
pub fn (n Node) is_comment_node() bool {
	return n.nkind == .comment_node
}

// is_pi_node reports whether n is a PINode.
pub fn (n Node) is_pi_node() bool {
	return n.nkind == .pi_node
}

// is_xml_decl_node reports whether n is a XMLDeclNode.
pub fn (n Node) is_xml_decl_node() bool {
	return n.nkind == .xml_decl_node
}

// is_cx_directive_node reports whether n is a CXDirectiveNode.
pub fn (n Node) is_cx_directive_node() bool {
	return n.nkind == .cx_directive_node
}

// is_entity_ref_node reports whether n is a EntityRefNode.
pub fn (n Node) is_entity_ref_node() bool {
	return n.nkind == .entity_ref_node
}

// is_raw_text_node reports whether n is a RawTextNode.
pub fn (n Node) is_raw_text_node() bool {
	return n.nkind == .raw_text_node
}

// is_block_content_node reports whether n is a BlockContentNode.
pub fn (n Node) is_block_content_node() bool {
	return n.nkind == .block_content_node
}

// is_entity_decl_node reports whether n is a EntityDeclNode.
pub fn (n Node) is_entity_decl_node() bool {
	return n.nkind == .entity_decl_node
}

// is_element_decl_node reports whether n is a ElementDeclNode.
pub fn (n Node) is_element_decl_node() bool {
	return n.nkind == .element_decl_node
}

// is_attlist_decl_node reports whether n is a AttlistDeclNode.
pub fn (n Node) is_attlist_decl_node() bool {
	return n.nkind == .attlist_decl_node
}

// is_notation_decl_node reports whether n is a NotationDeclNode.
pub fn (n Node) is_notation_decl_node() bool {
	return n.nkind == .notation_decl_node
}

// is_pe_reference_node reports whether n is a PEReferenceNode.
pub fn (n Node) is_pe_reference_node() bool {
	return n.nkind == .pe_reference_node
}

// is_doctype_decl reports whether n is a DoctypeDecl.
pub fn (n Node) is_doctype_decl() bool {
	return n.nkind == .doctype_decl
}

// is_conditional_sect_node reports whether n is a ConditionalSectNode.
pub fn (n Node) is_conditional_sect_node() bool {
	return n.nkind == .conditional_sect_node
}

// is_interpolation_node reports whether n is a InterpolationNode.
pub fn (n Node) is_interpolation_node() bool {
	return n.nkind == .interpolation_node
}

// is_eval_directive_node reports whether n is a EvalDirectiveNode.
pub fn (n Node) is_eval_directive_node() bool {
	return n.nkind == .eval_directive_node
}

// is_sequence_node reports whether n is a SequenceNode.
pub fn (n Node) is_sequence_node() bool {
	return n.nkind == .sequence_node
}

// is_array_node reports whether n is a ArrayNode.
pub fn (n Node) is_array_node() bool {
	return n.nkind == .array_node
}

// is_map_node reports whether n is a MapNode.
pub fn (n Node) is_map_node() bool {
	return n.nkind == .map_node
}

// is_path_node reports whether n is a PathNode.
pub fn (n Node) is_path_node() bool {
	return n.nkind == .path_node
}

// is_match_node reports whether n is a MatchNode.
pub fn (n Node) is_match_node() bool {
	return n.nkind == .match_node
}

// is_modify_node reports whether n is a ModifyNode.
pub fn (n Node) is_modify_node() bool {
	return n.nkind == .modify_node
}

// is_document_node reports whether n is a DocumentNode.
pub fn (n Node) is_document_node() bool {
	return n.nkind == .document_node
}

// is_iterator_node reports whether n is a IteratorNode.
pub fn (n Node) is_iterator_node() bool {
	return n.nkind == .iterator_node
}

// is_lazy_record reports whether n is a LazyRecord.
pub fn (n Node) is_lazy_record() bool {
	return n.nkind == .lazy_record
}

// is_native_held reports whether n is a NativeHeld (a value another runtime holds).
pub fn (n Node) is_native_held() bool {
	return n.nkind == .native_held
}

// ── accessors ───────────────────────────────────────────────────────────────
//
// Every compound accessor checks the kind and then the payload pointer. The
// kind check is the contract (`as` panicked the same way); the nil check is a
// tripwire for a node whose header and payload disagree.
//
// History, because the shape of these bodies was chosen by a defect: at the
// flip, `.element` was NodeKind's ZERO, so a `cx.Node` nobody assigned — a
// struct field, an array slot, a map miss — answered `is_element()` true over a
// nil payload. `XapComponent.emits` ("a sequence, or empty") walked into
// `xap_seq_items` -> `n.element_head().name` and took the code-fixture lane out with
// a SIGSEGV. The first response was to make every compound accessor return an
// EMPTY payload on nil, restoring the sum type's zero — a mitigation that kept
// the invalid zero and made it silent. #1219 gave NodeKind an `invalid` zero
// instead: an unassigned node now claims nothing, the kind check above refuses
// it by name, and a nil payload behind a VALID kind is a corruption the
// accessor reports rather than papers over.

// element returns a reference to the Element payload (aliases).
pub fn (n Node) element() &Element {
	if n.nkind != .element {
		panic(node_kind_panic('element', n))
	}
	p := unsafe { n.u.p_element }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('Element', n))
	}
	// cxdm.md §2.5a (cx-core-data#44): an array a persistent vector backs has
	// no items of its own; every reader gets its flat twin, built once. So has
	// a shaped record list (columns_value.v, cx-core-data#76): its twin is the
	// records as maps.
	if p.items.len == 0 && !isnil(p.meta) {
		if t := pvec_flat_twin(p) {
			return t
		}
		if t := shaped_list_twin(p) {
			return t
		}
	}
	return p
}

// comment_node returns a reference to the CommentNode payload (aliases).
pub fn (n Node) comment_node() &CommentNode {
	if n.nkind != .comment_node {
		panic(node_kind_panic('comment_node', n))
	}
	p := unsafe { n.u.p_comment_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('CommentNode', n))
	}
	return p
}

// pi_node returns a reference to the PINode payload (aliases).
pub fn (n Node) pi_node() &PINode {
	if n.nkind != .pi_node {
		panic(node_kind_panic('pi_node', n))
	}
	p := unsafe { n.u.p_pi_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('PINode', n))
	}
	return p
}

// xml_decl_node returns a reference to the XMLDeclNode payload (aliases).
pub fn (n Node) xml_decl_node() &XMLDeclNode {
	if n.nkind != .xml_decl_node {
		panic(node_kind_panic('xml_decl_node', n))
	}
	p := unsafe { n.u.p_xml_decl_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('XMLDeclNode', n))
	}
	return p
}

// cx_directive_node returns a reference to the CXDirectiveNode payload (aliases).
pub fn (n Node) cx_directive_node() &CXDirectiveNode {
	if n.nkind != .cx_directive_node {
		panic(node_kind_panic('cx_directive_node', n))
	}
	p := unsafe { n.u.p_cx_directive_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('CXDirectiveNode', n))
	}
	return p
}

// block_content_node returns a reference to the BlockContentNode payload (aliases).
pub fn (n Node) block_content_node() &BlockContentNode {
	if n.nkind != .block_content_node {
		panic(node_kind_panic('block_content_node', n))
	}
	p := unsafe { n.u.p_block_content_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('BlockContentNode', n))
	}
	return p
}

// entity_decl_node returns a reference to the EntityDeclNode payload (aliases).
pub fn (n Node) entity_decl_node() &EntityDeclNode {
	if n.nkind != .entity_decl_node {
		panic(node_kind_panic('entity_decl_node', n))
	}
	p := unsafe { n.u.p_entity_decl_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('EntityDeclNode', n))
	}
	return p
}

// element_decl_node returns a reference to the ElementDeclNode payload (aliases).
pub fn (n Node) element_decl_node() &ElementDeclNode {
	if n.nkind != .element_decl_node {
		panic(node_kind_panic('element_decl_node', n))
	}
	p := unsafe { n.u.p_element_decl_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('ElementDeclNode', n))
	}
	return p
}

// attlist_decl_node returns a reference to the AttlistDeclNode payload (aliases).
pub fn (n Node) attlist_decl_node() &AttlistDeclNode {
	if n.nkind != .attlist_decl_node {
		panic(node_kind_panic('attlist_decl_node', n))
	}
	p := unsafe { n.u.p_attlist_decl_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('AttlistDeclNode', n))
	}
	return p
}

// notation_decl_node returns a reference to the NotationDeclNode payload (aliases).
pub fn (n Node) notation_decl_node() &NotationDeclNode {
	if n.nkind != .notation_decl_node {
		panic(node_kind_panic('notation_decl_node', n))
	}
	p := unsafe { n.u.p_notation_decl_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('NotationDeclNode', n))
	}
	return p
}

// doctype_decl returns a reference to the DoctypeDecl payload (aliases).
pub fn (n Node) doctype_decl() &DoctypeDecl {
	if n.nkind != .doctype_decl {
		panic(node_kind_panic('doctype_decl', n))
	}
	p := unsafe { n.u.p_doctype_decl }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('DoctypeDecl', n))
	}
	return p
}

// conditional_sect_node returns a reference to the ConditionalSectNode payload (aliases).
pub fn (n Node) conditional_sect_node() &ConditionalSectNode {
	if n.nkind != .conditional_sect_node {
		panic(node_kind_panic('conditional_sect_node', n))
	}
	p := unsafe { n.u.p_conditional_sect_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('ConditionalSectNode', n))
	}
	return p
}

// eval_directive_node returns a reference to the EvalDirectiveNode payload (aliases).
pub fn (n Node) eval_directive_node() &EvalDirectiveNode {
	if n.nkind != .eval_directive_node {
		panic(node_kind_panic('eval_directive_node', n))
	}
	p := unsafe { n.u.p_eval_directive_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('EvalDirectiveNode', n))
	}
	return p
}

// sequence_node returns a reference to the SequenceNode payload (aliases).
pub fn (n Node) sequence_node() &SequenceNode {
	if n.nkind != .sequence_node {
		panic(node_kind_panic('sequence_node', n))
	}
	p := unsafe { n.u.p_sequence_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('SequenceNode', n))
	}
	return p
}

// array_node returns a reference to the ArrayNode payload (aliases).
//
// An array held as its items alone (node_flag_inline, cx-core-data#99) has no
// ArrayNode: it answers a VIEW built for the caller and not kept on the node, as
// a shaped map's entry view — its `items` are the array's own (a write of an
// item is seen by every holder; the view's cap is its len, so a push grows the
// view alone and the array stays as it was). A reader that only reads the items
// takes array_items(), which allocates nothing.
pub fn (n Node) array_node() &ArrayNode {
	if n.nkind != .array_node {
		panic(node_kind_panic('array_node', n))
	}
	if n.flags & node_flag_inline != 0 {
		return &ArrayNode{
			items: unsafe { inline_items_view(n.u.ia) }
		}
	}
	p := unsafe { n.u.p_array_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('ArrayNode', n))
	}
	return p
}

// map_node returns a reference to the MapNode payload (aliases).
pub fn (n Node) map_node() &MapNode {
	if n.nkind == .map_node && n.flags & node_flag_shaped != 0 {
		return n.shaped_map().entry_view()
	}
	return n.map_raw()
}

// shaped_map returns the ShapedMap payload of a shape-shared map
// (node_flag_shaped; cx-core-data#91). Readers outside map_shape.v go through
// map_is_shaped / map_shape_or_nil / map_shaped_vals.
pub fn (n Node) shaped_map() &ShapedMap {
	if n.nkind != .map_node || n.flags & node_flag_shaped == 0 {
		panic(node_kind_panic('shaped map', n))
	}
	p := unsafe { n.u.p_shaped_map }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('ShapedMap', n))
	}
	return p
}

// entry_view is a shaped map's entry view, built for the caller and NOT kept on
// the node (cx-private#1925, perf-pair convert.json_300k): cached on MapNode.mat
// for the map's life, every whole-tree walk of a parsed document (the JSON
// sidecar pass, the non-finite check, the marker flattening, the writers) left
// each same-keyed record holding its shape-shared values AND a full entry list —
// `--from=json --to=json` on 300,000 records marked 210 MB against 118 before the
// shapes and peaked at 414 MB against 268 (arenas 4 -> 6). Built per call it is
// garbage after the walk: the same convert marks 109 MB. (The MapNode.mat field
// that cache lived in is gone with cx-core-data#91: nothing published into it.)
//
// Every whole-tree pass of a conversion (the declaration guard, the lossless
// and sidecar passes, the marker flattening, the anchor scan, the compound-key
// guard, the JSON writer) reads a shaped map in place instead — built per call,
// the views those passes asked for made `--from=json --to=json` on 300,000
// records 3.6x slower (the loop's perf-pair red on ea3f6ea6c, convert.json_300k
// 609.9 -> 1629.7 ms). map_shape_test counts the views a conversion builds.
fn (p &ShapedMap) entry_view() &MapNode {
	$if test {
		map_entry_views_built++
	}
	return p.materialized()
}

// map_raw returns a PLAIN map's MapNode payload as stored. A shape-shared map
// (node_flag_shaped, cx-core-data#91) has none: it is refused, loudly, so a
// reader that never asked map_is_shaped fails in the corpus instead of reading
// an empty map. Readers that handle both forms (map_len / map_entry_at,
// map_get, the writers) ask map_is_shaped first; every other reader takes
// map_node()'s entry view.
pub fn (n Node) map_raw() &MapNode {
	if n.nkind != .map_node {
		panic(node_kind_panic('map_node', n))
	}
	if n.flags & node_flag_shaped != 0 {
		panic(node_kind_panic('plain map_node (map_raw of a shaped map)', n))
	}
	p := unsafe { n.u.p_map_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('MapNode', n))
	}
	return p
}

// path_node returns a reference to the PathNode payload (aliases).
pub fn (n Node) path_node() &PathNode {
	if n.nkind != .path_node {
		panic(node_kind_panic('path_node', n))
	}
	p := unsafe { n.u.p_path_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('PathNode', n))
	}
	return p
}

// match_node returns a reference to the MatchNode payload (aliases).
pub fn (n Node) match_node() &MatchNode {
	if n.nkind != .match_node {
		panic(node_kind_panic('match_node', n))
	}
	p := unsafe { n.u.p_match_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('MatchNode', n))
	}
	return p
}

// modify_node returns a reference to the ModifyNode payload (aliases).
pub fn (n Node) modify_node() &ModifyNode {
	if n.nkind != .modify_node {
		panic(node_kind_panic('modify_node', n))
	}
	p := unsafe { n.u.p_modify_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('ModifyNode', n))
	}
	return p
}

// document_node returns a reference to the DocumentNode payload (aliases).
pub fn (n Node) document_node() &DocumentNode {
	if n.nkind != .document_node {
		panic(node_kind_panic('document_node', n))
	}
	p := unsafe { n.u.p_document_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('DocumentNode', n))
	}
	return p
}

// iterator_node returns a reference to the IteratorNode payload (aliases).
pub fn (n Node) iterator_node() &IteratorNode {
	if n.nkind != .iterator_node {
		panic(node_kind_panic('iterator_node', n))
	}
	p := unsafe { n.u.p_iterator_node }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('IteratorNode', n))
	}
	return p
}

// lazy_record returns a reference to the LazyRecord payload (aliases).
pub fn (n Node) lazy_record() &LazyRecord {
	if n.nkind != .lazy_record {
		panic(node_kind_panic('lazy_record', n))
	}
	p := unsafe { n.u.p_lazy_record }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('LazyRecord', n))
	}
	return p
}

// native_held returns a reference to the NativeHeld payload (aliases).
pub fn (n Node) native_held() &NativeHeld {
	if n.nkind != .native_held {
		panic(node_kind_panic('native_held', n))
	}
	p := unsafe { n.u.p_native_held }
	if p == unsafe { nil } {
		panic(node_nil_payload_panic('NativeHeld', n))
	}
	return p
}

// text_node returns the TextNode payload BY VALUE — it is carried inline.
pub fn (n Node) text_node() TextNode {
	if n.nkind != .text_node {
		panic(node_kind_panic('text_node', n))
	}
	return TextNode{ value: unsafe { n.u.s } }
}

// alias_node returns the AliasNode payload BY VALUE — it is carried inline.
pub fn (n Node) alias_node() AliasNode {
	if n.nkind != .alias_node {
		panic(node_kind_panic('alias_node', n))
	}
	return AliasNode{ name: unsafe { n.u.s } }
}

// hole_node returns the HoleNode payload BY VALUE — it is carried inline.
pub fn (n Node) hole_node() HoleNode {
	if n.nkind != .hole_node {
		panic(node_kind_panic('hole_node', n))
	}
	return HoleNode{ name: unsafe { n.u.s } }
}

// entity_ref_node returns the EntityRefNode payload BY VALUE — it is carried inline.
pub fn (n Node) entity_ref_node() EntityRefNode {
	if n.nkind != .entity_ref_node {
		panic(node_kind_panic('entity_ref_node', n))
	}
	return EntityRefNode{ name: unsafe { n.u.s } }
}

// raw_text_node returns the RawTextNode payload BY VALUE — it is carried inline.
pub fn (n Node) raw_text_node() RawTextNode {
	if n.nkind != .raw_text_node {
		panic(node_kind_panic('raw_text_node', n))
	}
	return RawTextNode{ value: unsafe { n.u.s } }
}

// pe_reference_node returns the PEReferenceNode payload BY VALUE — it is carried inline.
pub fn (n Node) pe_reference_node() PEReferenceNode {
	if n.nkind != .pe_reference_node {
		panic(node_kind_panic('pe_reference_node', n))
	}
	return PEReferenceNode{ name: unsafe { n.u.s } }
}

// interpolation_node returns the InterpolationNode payload BY VALUE — it is carried inline.
pub fn (n Node) interpolation_node() InterpolationNode {
	if n.nkind != .interpolation_node {
		panic(node_kind_panic('interpolation_node', n))
	}
	return InterpolationNode{ expr: unsafe { n.u.s } }
}

// scalar_node returns the ScalarNode BY VALUE — kind and payload are both
// carried in the header, so there is no box to point at.
pub fn (n Node) scalar_node() ScalarNode {
	if n.nkind != .scalar_node {
		panic(node_kind_panic('scalar_node', n))
	}
	return ScalarNode{ data_type: n.skind, value: n.scalar_value() }
}

// ── constructors ────────────────────────────────────────────────────────────

// mk_element wraps a Element as a Node.
pub fn mk_element(v Element) Node {
	mut f := nodes_flags(v.items) | own_name_flags(v.name)
	if !isnil(v.table) {
		f |= table_flags(v.table)
	}
	return Node{ nkind: .element, flags: f, u: NodePayload{ p_element: &v } }
}

// mk_element_grown wraps an Element whose contains-err bit the caller already
// knows — an amortized-growth path (an array append that shares its buffer)
// publishes a value of n+1 items whose bit is the grown-from value's bit OR the
// appended item's, O(1); mk_element would rescan the n items and make n
// appends quadratic again (RULED: 1239-a, cx-core-data#45). `flags` is the OR
// of the items' pflags() the caller tracked (node_flag_has_fn and
// node_flag_compound ride with it since cx-private#1926 slice 1); it must be
// exactly what mk_element would compute; err_flag_test.v pins the paths.
pub fn mk_element_grown(v Element, flags u16) Node {
	f := (flags & node_flag_propagated) | own_name_flags(v.name)
	return Node{ nkind: .element, flags: f, u: NodePayload{ p_element: &v } }
}

// element_packed_max — the most items mk_element_packed lays out inside the
// element's own heap block.
pub const element_packed_max = 4

// mk_element_packed wraps an element of name, attrs and items as a Node with the
// Element and its items buffer in ONE heap block: a child like `[customer 'c-1']`
// is one block where mk_element makes two (the Element and its items buffer), and
// every collection marks each block once while it lives
// (https://github.com/cx-home/cx-platform-store/issues/29: a store batch in flight
// holds thousands of such rows). The items are copied, so the caller's buffer is
// not aliased. The packed buffer never grows in place (cap == len): a push grows
// into a fresh buffer, as for any full array; `.nofree` keeps an explicit free from
// releasing the block (it is the element's own), and it carries no array data
// header (`.managed` off). With items.len 0 or over element_packed_max it is
// mk_element. Graded by packed_element_test.v.
pub fn mk_element_packed(name string, attrs []Attribute, items []Node) Node {
	n := items.len
	if n == 0 || n > element_packed_max {
		return mk_element(Element{
			name:  name
			attrs: attrs
			items: items
		})
	}
	blk := unsafe { vcalloc(element_packed_bytes(n)) }
	return mk_element_packed_at(blk, 0, name, attrs, items)
}

// element_packed_bytes answers the bytes mk_element_packed's block takes for n items
// (1..element_packed_max): the Element, rounded to 8, then the n Nodes.
pub fn element_packed_bytes(n int) int {
	return int(((sizeof(Element) + 7) & ~u32(7)) + u32(n) * sizeof(Node))
}

// mk_element_packed_at lays the packed element of name, attrs and items
// (1..element_packed_max of them) out at byte `off` of the heap block `blk` — zeroed,
// at least off + element_packed_bytes(items.len) long, `off` a multiple of 8 — and
// wraps it as a Node. A caller that knows a parent's children before it builds them
// gives the parent and every child ONE block: the row of a document and its field
// children (https://github.com/cx-home/cx-platform-store/issues/29). A child's Element
// is then an interior address of the block, which keeps the whole block, as any
// interior pointer does. mk_element_packed is this at offset 0 of a block of its own.
// Graded by packed_element_test.v.
pub fn mk_element_packed_at(blk voidptr, off int, name string, attrs []Attribute, items []Node) Node {
	n := items.len
	esz := (sizeof(Element) + 7) & ~u32(7)
	isz := u32(n) * sizeof(Node)
	at := unsafe { voidptr(&u8(blk) + off) }
	data := unsafe { voidptr(&u8(at) + esz) }
	unsafe { vmemcpy(data, items.data, int(isz)) }
	mut its := unsafe { items }
	mut h := unsafe { &array(&its) }
	h.data = data
	h.offset = 0
	h.len = n
	h.cap = n
	h.flags.clear(.managed)
	h.flags.clear(.noslices)
	h.flags.clear(.noscan_data)
	h.flags.clear(.nogrow)
	h.flags.clear(.is_slice)
	h.flags.set(.nofree)
	mut el := unsafe { &Element(at) }
	el.name = name
	el.attrs = attrs
	el.items = its
	$if vgc_concurrent ? {
		vgc_wb_store_into(blk) // the copied items, as array.ensure_cap's grown buffer
	}
	f := nodes_flags(items) | own_name_flags(name)
	return Node{ nkind: .element, flags: f, u: NodePayload{ p_element: el } }
}

// mk_comment_node wraps a CommentNode as a Node.
pub fn mk_comment_node(v CommentNode) Node {
	return Node{ nkind: .comment_node, u: NodePayload{ p_comment_node: &v } }
}

// mk_pi_node wraps a PINode as a Node.
pub fn mk_pi_node(v PINode) Node {
	return Node{ nkind: .pi_node, u: NodePayload{ p_pi_node: &v } }
}

// mk_xml_decl_node wraps a XMLDeclNode as a Node.
pub fn mk_xml_decl_node(v XMLDeclNode) Node {
	return Node{ nkind: .xml_decl_node, u: NodePayload{ p_xml_decl_node: &v } }
}

// mk_cx_directive_node wraps a CXDirectiveNode as a Node.
pub fn mk_cx_directive_node(v CXDirectiveNode) Node {
	return Node{ nkind: .cx_directive_node, u: NodePayload{ p_cx_directive_node: &v } }
}

// mk_block_content_node wraps a BlockContentNode as a Node.
pub fn mk_block_content_node(v BlockContentNode) Node {
	return Node{ nkind: .block_content_node, u: NodePayload{ p_block_content_node: &v } }
}

// mk_entity_decl_node wraps a EntityDeclNode as a Node.
pub fn mk_entity_decl_node(v EntityDeclNode) Node {
	return Node{ nkind: .entity_decl_node, u: NodePayload{ p_entity_decl_node: &v } }
}

// mk_element_decl_node wraps a ElementDeclNode as a Node.
pub fn mk_element_decl_node(v ElementDeclNode) Node {
	return Node{ nkind: .element_decl_node, u: NodePayload{ p_element_decl_node: &v } }
}

// mk_attlist_decl_node wraps a AttlistDeclNode as a Node.
pub fn mk_attlist_decl_node(v AttlistDeclNode) Node {
	return Node{ nkind: .attlist_decl_node, u: NodePayload{ p_attlist_decl_node: &v } }
}

// mk_notation_decl_node wraps a NotationDeclNode as a Node.
pub fn mk_notation_decl_node(v NotationDeclNode) Node {
	return Node{ nkind: .notation_decl_node, u: NodePayload{ p_notation_decl_node: &v } }
}

// mk_doctype_decl wraps a DoctypeDecl as a Node.
pub fn mk_doctype_decl(v DoctypeDecl) Node {
	return Node{ nkind: .doctype_decl, u: NodePayload{ p_doctype_decl: &v } }
}

// mk_conditional_sect_node wraps a ConditionalSectNode as a Node.
pub fn mk_conditional_sect_node(v ConditionalSectNode) Node {
	return Node{ nkind: .conditional_sect_node, u: NodePayload{ p_conditional_sect_node: &v } }
}

// mk_eval_directive_node wraps a EvalDirectiveNode as a Node.
pub fn mk_eval_directive_node(v EvalDirectiveNode) Node {
	return Node{ nkind: .eval_directive_node, u: NodePayload{ p_eval_directive_node: &v } }
}

// mk_sequence_node wraps a SequenceNode as a Node.
pub fn mk_sequence_node(v SequenceNode) Node {
	return Node{ nkind: .sequence_node, flags: nodes_flags(v.items), u: NodePayload{ p_sequence_node: &v } }
}

// mk_array_node wraps a ArrayNode as a Node.
pub fn mk_array_node(v ArrayNode) Node {
	return Node{ nkind: .array_node, flags: nodes_flags(v.items), u: NodePayload{ p_array_node: &v } }
}

// array_packed_max — the most items mk_array_packed lays out inside the
// ArrayNode's own heap block.
pub const array_packed_max = 64

// mk_array_packed wraps an array of items as a Node with the ArrayNode and its
// items buffer in ONE heap block, where mk_array_node makes two (the ArrayNode
// and the buffer): an interpreter that answers a new small array per step (the
// fused join of slices, one per fannkuch-redux flip,
// https://github.com/cx-home/cx-core-code/issues/297) allocates once for it, and
// every collection marks one block for it while it lives. The items are copied,
// so the caller's buffer (a stack buffer) is not aliased. As mk_element_packed's:
// cap == len, so a push grows into a fresh buffer; `.nofree` keeps an explicit
// free from releasing the block; no array data header (`.managed` off). With
// items.len 0 or over array_packed_max it is mk_array_node. Graded by
// packed_array_test.v.
pub fn mk_array_packed(items []Node) Node {
	n := items.len
	if n == 0 || n > array_packed_max {
		return mk_array_node(ArrayNode{
			items: items
		})
	}
	asz := (sizeof(ArrayNode) + 7) & ~u32(7)
	isz := u32(n) * sizeof(Node)
	blk := unsafe { vcalloc(int(asz + isz)) }
	data := unsafe { voidptr(&u8(blk) + asz) }
	unsafe { vmemcpy(data, items.data, int(isz)) }
	mut its := unsafe { items }
	mut h := unsafe { &array(&its) }
	h.data = data
	h.offset = 0
	h.len = n
	h.cap = n
	h.flags.clear(.managed)
	h.flags.clear(.noslices)
	h.flags.clear(.noscan_data)
	h.flags.clear(.nogrow)
	h.flags.clear(.is_slice)
	h.flags.set(.nofree)
	mut an := unsafe { &ArrayNode(blk) }
	an.items = its
	$if vgc_concurrent ? {
		vgc_wb_store_into(blk) // the copied items, as mk_element_packed's
	}
	return Node{ nkind: .array_node, flags: nodes_flags(items), u: NodePayload{ p_array_node: an } }
}

// array_inline_max — the most items mk_array_inline holds as the items alone.
pub const array_inline_max = 8

// mk_array_inline wraps a small array's items as a Node that holds the items
// alone (https://github.com/cx-home/cx-core-data/issues/99; bar: a two-element
// array costs no more memory than CPython's 64 B 2-tuple): ONE heap block of
// items.len nodes, nothing in front of them — a pair is 48 B, where
// mk_array_packed's block (the ArrayNode, i.e. a 32 B V array header, then the
// items) is 80 and mk_array_node's two blocks are more. The block and the count
// ride in the node's payload (`ia`) under node_flag_inline. The items are
// copied, so the caller's buffer is not aliased. Such an array is never grown
// in place: it has no header to point at a new buffer. With items.len 0 or over
// array_inline_max it is mk_array_node. Graded by inline_array_test.v.
pub fn mk_array_inline(items []Node) Node {
	n := items.len
	if n == 0 || n > array_inline_max {
		return mk_array_node(ArrayNode{
			items: items
		})
	}
	isz := n * int(sizeof(Node))
	blk := unsafe { vcalloc(isz) }
	unsafe { vmemcpy(blk, items.data, isz) }
	$if vgc_concurrent ? {
		vgc_wb_store_into(blk) // the copied items, as mk_array_packed's
	}
	return Node{
		nkind: .array_node
		flags: nodes_flags(items) | node_flag_inline
		u:     NodePayload{
			ia: InlineItems{
				data: unsafe { &Node(blk) }
				len:  n
			}
		}
	}
}

// inline_items_view — an inline array's items as a V array over the block
// itself: no allocation, cap == len (a push grows into a fresh buffer and
// leaves the block alone), `.nofree` (an explicit free does not release the
// block), no array data header.
@[inline]
fn inline_items_view(ia InlineItems) []Node {
	mut its := unsafe { inline_no_nodes }
	unsafe {
		its.data = voidptr(ia.data)
		its.len = ia.len
		its.cap = ia.len
		its.flags = .nofree
	}
	return its
}

// inline_no_nodes — the empty []Node inline_items_view copies its header from
// (an array literal there would be a heap block a view).
const inline_no_nodes = []Node{}

// array_is_inline reports whether n is an array held as its items alone
// (node_flag_inline; https://github.com/cx-home/cx-core-data/issues/99).
@[inline]
pub fn (n Node) array_is_inline() bool {
	return n.nkind == .array_node && n.flags & node_flag_inline != 0
}

// array_items answers an array node's items, whichever way the array is held,
// and allocates nothing (https://github.com/cx-home/cx-core-data/issues/99): the
// ArrayNode's own `items`, or a V array over an inline array's block. The
// reader's spelling of `n.array_node().items`.
@[inline]
pub fn (n Node) array_items() []Node {
	if n.flags & node_flag_inline != 0 && n.nkind == .array_node {
		return unsafe { inline_items_view(n.u.ia) }
	}
	return n.array_node().items
}

// array_len answers how many items an array node holds; allocates nothing.
@[inline]
pub fn (n Node) array_len() int {
	if n.flags & node_flag_inline != 0 && n.nkind == .array_node {
		return unsafe { n.u.ia.len }
	}
	return n.array_node().items.len
}

// array_id answers the address that names this array among all live arrays: two
// nodes answer the same address exactly when they are one array. An ArrayNode's
// own address, or an inline array's block (array_node() of an inline array is a
// fresh view at every call, so its address names nothing).
@[inline]
pub fn (n Node) array_id() voidptr {
	if n.flags & node_flag_inline != 0 && n.nkind == .array_node {
		return unsafe { voidptr(n.u.ia.data) }
	}
	return voidptr(n.array_node())
}

// mk_map_node wraps a MapNode as a Node.
pub fn mk_map_node(v MapNode) Node {
	// #1240-Q1: the ONE funnel every map value passes through — the carrier
	// constructors, the JSON/XML/binary/lossless readers, and every
	// `MapNode{ ...m, entries: … }` respin. Building here (rather than in
	// mk_map) is what makes a parser-built wide object indexed too, and
	// makes a stale index impossible: the field is always rebuilt, never
	// carried over from the value that was copied.
	mut m := v
	// Always ASSIGNED, never carried over: a `MapNode{ ...m, entries: … }`
	// respin holds the source's index, which describes the source's entries.
	if m.len() >= map_index_threshold {
		m.idx = map_build_indexes(m.entries())
	} else {
		m.idx = unsafe { nil }
	}
	f := entries_flags(m.entries())
	return Node{ nkind: .map_node, flags: f, u: NodePayload{ p_map_node: &m } }
}

// map_build_indexes builds both lookup indexes in ONE pass over the entries.
// FIRST position wins in both, so an index hit names exactly the entry the
// ordered scan would have found — including the `{1: a, '1': b}` image
// collision, where `by_image` answers the int entry and `by_kind` keeps the
// two apart. An int-keyed map's index is the one int-keyed table instead
// (cx-core-data#87), with the same first-position answers.
fn map_build_indexes(entries []MapEntry) &MapIndexes {
	if map_entries_int_keyed(entries) {
		mut ints := []i64{cap: entries.len}
		for e in entries {
			ints << e.key_value.int_value()
		}
		mut ixi := &MapIndexes{
			int_keyed: true
			ints:      ints
		}
		ixi.int_rehash(ints.len)
		return ixi
	}
	mut ix := map[string]int{}
	mut kx := map[string]int{}
	for i, e in entries {
		// CKEY-1: a compound key is never a name-keyed probe's answer
		// (key_image_is is false for it), so it stays out of by_image.
		k := e.key_str()
		if k !in ix && !e.is_compound() {
			ix[k] = i
		}
		qk := map_index_key(e)
		if qk !in kx {
			kx[qk] = i
		}
	}
	return &MapIndexes{
		by_image: ix
		by_kind:  kx
	}
}

// map_index_key is the ONE spelling of an entry's kind-qualified index key:
// the kind name, NUL, and the key's NORMALIZED image — NFC for a string,
// the canonical re-render of a strict coercion for every other kind. This is
// exactly the identity the map surface's probe computes for its lookup
// argument (map_native_key_of → map_native_norm_image, which delegates here),
// so the index and the probe cannot drift apart.
//
// A kind that is inadmissible as a lookup ARGUMENT (atom, null, duration,
// period) still gets a key; the probe never produces one, so such an entry is
// simply unreachable through the qualified index — the same answer the
// kind-strict scan gives.
pub fn map_index_key(e MapEntry) string {
	// CKEY-1: a compound key's image IS its canonical, normalized identity.
	if e.is_compound() {
		return e.key_kind() + '\x00' + e.key_value.string_value()
	}
	kind := scalar_type_name(e.key_type)
	return kind + '\x00' + map_normalized_key_image(kind, scalar_value_str(e.key_value))
}

// map_normalized_key_image normalizes a map key's image for its kind — the
// rule `[$map:get]`'s argument normalization and `map_index_key` share.
pub fn map_normalized_key_image(kind string, image string) string {
	if kind == 'string' {
		return cx_nfc_name(image)
	}
	sn := coerce_scalar_strict(kind, image) or { return image }
	return scalar_value_str(sn.value)
}

// mk_path_node wraps a PathNode as a Node.
pub fn mk_path_node(v PathNode) Node {
	return Node{ nkind: .path_node, u: NodePayload{ p_path_node: &v } }
}

// mk_match_node wraps a MatchNode as a Node.
pub fn mk_match_node(v MatchNode) Node {
	return Node{ nkind: .match_node, u: NodePayload{ p_match_node: &v } }
}

// mk_modify_node wraps a ModifyNode as a Node.
pub fn mk_modify_node(v ModifyNode) Node {
	return Node{ nkind: .modify_node, u: NodePayload{ p_modify_node: &v } }
}

// mk_document_node wraps a DocumentNode as a Node.
pub fn mk_document_node(v DocumentNode) Node {
	return Node{ nkind: .document_node, u: NodePayload{ p_document_node: &v } }
}

// mk_iterator_node wraps a IteratorNode as a Node.
pub fn mk_iterator_node(v IteratorNode) Node {
	return Node{ nkind: .iterator_node, u: NodePayload{ p_iterator_node: &v } }
}

// mk_lazy_record wraps a LazyRecord as a Node.
pub fn mk_lazy_record(v LazyRecord) Node {
	return Node{ nkind: .lazy_record, u: NodePayload{ p_lazy_record: &v } }
}

// mk_native_held wraps a NativeHeld as a Node.
pub fn mk_native_held(v NativeHeld) Node {
	return Node{ nkind: .native_held, u: NodePayload{ p_native_held: &v } }
}

// mk_text_node carries the TextNode payload inline.
pub fn mk_text_node(v TextNode) Node {
	return Node{ nkind: .text_node, u: NodePayload{ s: v.value } }
}

// mk_alias_node carries the AliasNode payload inline.
pub fn mk_alias_node(v AliasNode) Node {
	return Node{ nkind: .alias_node, u: NodePayload{ s: v.name } }
}

// mk_hole_node carries the HoleNode payload inline.
pub fn mk_hole_node(v HoleNode) Node {
	return Node{ nkind: .hole_node, u: NodePayload{ s: v.name } }
}

// mk_entity_ref_node carries the EntityRefNode payload inline.
pub fn mk_entity_ref_node(v EntityRefNode) Node {
	return Node{ nkind: .entity_ref_node, u: NodePayload{ s: v.name } }
}

// mk_raw_text_node carries the RawTextNode payload inline.
pub fn mk_raw_text_node(v RawTextNode) Node {
	return Node{ nkind: .raw_text_node, u: NodePayload{ s: v.value } }
}

// mk_pe_reference_node carries the PEReferenceNode payload inline.
pub fn mk_pe_reference_node(v PEReferenceNode) Node {
	return Node{ nkind: .pe_reference_node, u: NodePayload{ s: v.name } }
}

// mk_interpolation_node carries the InterpolationNode payload inline.
pub fn mk_interpolation_node(v InterpolationNode) Node {
	return Node{ nkind: .interpolation_node, u: NodePayload{ s: v.expr } }
}

// mk_scalar_node carries the scalar inline: kind in the header, payload in the
// union. This is the allocation that RP-1 removes — it was a 24-byte box plus
// an 8-byte value box, and is now neither.
pub fn mk_scalar_node(v ScalarNode) Node {
	return mk_scalar(v.data_type, v.value)
}

// ── scalars on a Node ───────────────────────────────────────────────────────
//
// The scalar's kind and payload live in the Node header now, so these read the
// header directly rather than unwrapping a box.

// is_int reports whether n is a scalar carrying an integer.
pub fn (n Node) is_int() bool {
	return n.nkind == .scalar_node && unsafe { n.u_kind() } == .int_kind
}

// is_float reports whether n is a scalar carrying a float.
pub fn (n Node) is_float() bool {
	return n.nkind == .scalar_node && unsafe { n.u_kind() } == .float_kind
}

// is_bool reports whether n is a scalar carrying a boolean.
pub fn (n Node) is_bool() bool {
	return n.nkind == .scalar_node && unsafe { n.u_kind() } == .bool_kind
}

// is_null reports whether n is the null scalar.
pub fn (n Node) is_null() bool {
	return n.nkind == .scalar_node && unsafe { n.u_kind() } == .null_kind
}

// is_string reports whether n is a scalar with a string payload — true for
// every string-carried kind (date, decimal, …); scalar_kind() separates them.
pub fn (n Node) is_string() bool {
	return n.nkind == .scalar_node && unsafe { n.u_kind() } == .string_kind
}

// u_kind maps the ascribed ScalarType in the header to the payload shape the
// union actually holds. It is the one place that mapping lives.
fn (n Node) u_kind() ScalarValueKind {
	return scalar_type_payload_kind(n.skind)
}

// scalar_type_payload_kind says which union member a ScalarType is carried in.
// The string-carried kinds (date, datetime, decimal, bigint, bytes, duration,
// period, atom) all ride the `s` member — that is why is_string() is true for a
// date and scalar_kind() is what distinguishes them.
pub fn scalar_type_payload_kind(t ScalarType) ScalarValueKind {
	return match t {
		.invalid_type {
			// The unset ascription (#1211) carries no payload; mk_scalar resolves
			// it from the value BEFORE asking. Reaching here is a caller bug.
			panic('cx: scalar_type_payload_kind(.invalid_type) — an unset ascription has no payload carrier')
		}
		.int_type { ScalarValueKind.int_kind }
		.float_type { ScalarValueKind.float_kind }
		.bool_type { ScalarValueKind.bool_kind }
		.null_type { ScalarValueKind.null_kind }
		else { ScalarValueKind.string_kind }
	}
}

// scalar_kind returns the scalar's ascribed CX type. Panics on a non-scalar.
pub fn (n Node) scalar_kind() ScalarType {
	if n.nkind != .scalar_node {
		panic(node_kind_panic('scalar_kind', n))
	}
	return n.skind
}

// scalar_value returns the scalar's payload. Panics on a non-scalar.
pub fn (n Node) scalar_value() ScalarValue {
	if n.nkind != .scalar_node {
		panic(node_kind_panic('scalar_value', n))
	}
	k := n.u_kind()
	match k {
		.int_kind { return sv_int(unsafe { n.u.i }) }
		.float_kind { return sv_float(unsafe { n.u.f }) }
		.bool_kind { return sv_bool(unsafe { n.u.b }) }
		.null_kind { return sv_null() }
		.string_kind {
			if n.flags & node_flag_big != 0 {
				return sv_big(unsafe { n.u.p_big })
			}
			if n.flags & node_flag_dec != 0 {
				return sv_dec(unsafe { n.u.d })
			}
			if n.flags & node_flag_parts != 0 {
				return sv_parts(unsafe { n.u.p_parts })
			}
			if n.flags & node_flag_oct != 0 {
				return sv_octets(unsafe { n.u.s })
			}
			return sv_string(unsafe { n.u.s })
		}
	}
}

// int_value returns the integer payload. Panics unless n is an integer scalar.
pub fn (n Node) int_value() i64 {
	if !n.is_int() {
		panic(node_kind_panic('int_value', n))
	}
	return unsafe { n.u.i }
}

// float_value returns the float payload. Panics unless n is a float scalar.
pub fn (n Node) float_value() f64 {
	if !n.is_float() {
		panic(node_kind_panic('float_value', n))
	}
	return unsafe { n.u.f }
}

// bool_value returns the boolean payload. Panics unless n is a boolean scalar.
pub fn (n Node) bool_value() bool {
	if !n.is_bool() {
		panic(node_kind_panic('bool_value', n))
	}
	return unsafe { n.u.b }
}

// string_value returns the string payload. Panics unless n is a string-backed
// scalar.
pub fn (n Node) string_value() string {
	if !n.is_string() {
		panic(node_kind_panic('string_value', n))
	}
	if n.flags & node_flag_big != 0 {
		return big_image(unsafe { n.u.p_big })
	}
	if n.flags & node_flag_dec != 0 {
		return dec_fix_image(unsafe { n.u.d })
	}
	if n.flags & node_flag_parts != 0 {
		return octets_image(unsafe { n.u.p_parts }.octets())
	}
	if n.flags & node_flag_oct != 0 {
		return octets_image(unsafe { n.u.s })
	}
	return unsafe { n.u.s }
}

// bytes_octets answers a bytes scalar's octets when the node holds them
// (node_flag_oct) — a string whose bytes are the octets, not text; none for
// any other node, a bytes scalar held as its image among them (its reader
// decodes the image).
@[inline]
pub fn (n Node) bytes_octets() ?string {
	if n.nkind == .scalar_node && n.flags & node_flag_oct != 0 {
		if n.flags & node_flag_parts != 0 {
			return unsafe { n.u.p_parts }.octets()
		}
		return unsafe { n.u.s }
	}
	return none
}

// bytes_parts answers a bytes scalar held as its parts (node_flag_parts) — the
// parts end to end, not joined: a writer writes them where they are, a concat
// takes them as its own parts; none for any other node
// (https://github.com/cx-home/cx-private/issues/2119 M1).
pub fn (n Node) bytes_parts() ?&BytesParts {
	if n.nkind == .scalar_node && n.flags & node_flag_parts != 0 {
		return unsafe { n.u.p_parts }
	}
	return none
}

// ── scalar constructors ─────────────────────────────────────────────────────

// mk_int builds an integer scalar node — zero allocations.
pub fn mk_int(v i64) Node {
	return Node{ nkind: .scalar_node, skind: .int_type, u: NodePayload{ i: v } }
}

// mk_float builds a float scalar node — zero allocations.
pub fn mk_float(v f64) Node {
	return Node{ nkind: .scalar_node, skind: .float_type, u: NodePayload{ f: v } }
}

// mk_bool builds a boolean scalar node — zero allocations.
pub fn mk_bool(v bool) Node {
	return Node{ nkind: .scalar_node, skind: .bool_type, u: NodePayload{ b: v } }
}

// mk_null builds the null scalar node — zero allocations.
pub fn mk_null() Node {
	return Node{ nkind: .scalar_node, skind: .null_type, u: NodePayload{ i: 0 } }
}

// mk_string builds a plain string scalar node — no box, the string header rides
// in the union.
pub fn mk_string(v string) Node {
	return Node{ nkind: .scalar_node, skind: .string_type, u: NodePayload{ s: v } }
}

// atom_name_refusal answers why `name` cannot be an atom — it fails the
// atom-name production (lexicon [L40], `is_atom_name`) or is one of the three
// reserved names — or none when it can. The ONE judgement behind every checked
// atom construction (RULED: 1575-a, #1575).
pub fn atom_name_refusal(name string) ?string {
	if name in ['true', 'false', 'null'] {
		return 'atom name :${name} is reserved — write the bare ${name} for the bool/null scalar (cx-err:CXER0290)'
	}
	// [L40] ends in an optional terminal `.*` glob segment (`:order.*`).
	base := if name.len > 2 && name.ends_with('.*') { name[..name.len - 2] } else { name }
	if !is_atom_name(base) {
		return '"${name}" is not an atom name — an atom is `:` + identifier segments joined by single dots (lexicon [L40]); quote it to carry it as a string (cx-err:CXER0290)'
	}
	return none
}

// mk_atom is the ONE checked atom constructor (RULED: 1575-a, #1575): an atom
// whose name the atom-name production cannot spell has no readable rendering
// — `:1.1` re-reads as something else in every reader — so it is refused here,
// where it would be made, exactly as `$cast` refuses it, and the renderers
// never meet one.
pub fn mk_atom(name string) !Node {
	if why := atom_name_refusal(name) {
		return error(why)
	}
	return mk_scalar(.atom_type, sv_of(name))
}

// scalar_type_for_kind names the ScalarType a payload kind carries when the
// caller has no more specific ascription. It is the left inverse of
// scalar_type_payload_kind on the four non-string kinds; the string carrier has
// many ScalarTypes (date, decimal, atom, …) and `string_type` is its base.
pub fn scalar_type_for_kind(k ScalarValueKind) ScalarType {
	return match k {
		.int_kind { ScalarType.int_type }
		.float_kind { ScalarType.float_type }
		.bool_kind { ScalarType.bool_type }
		.null_kind { ScalarType.null_type }
		.string_kind { ScalarType.string_type }
	}
}

// mk_scalar builds a scalar node with an explicit ascribed type — the form the
// string-carried kinds need.
//
// The ascription is HONORED ONLY WHEN IT AGREES with the payload's carrier, and
// that guard is not defensive tidiness — without it this function silently
// destroys values. The sum type kept `data_type` and the ScalarValue's kind as
// INDEPENDENT facts, and readers keyed off the value, so a mismatched pair was
// merely untidy: `ScalarNode{ value: sv }` with `data_type` left at its zero
// (`int_type` — the enum's first variant) read back as the string it held. The
// compact Node has ONE payload slot and derives the carrier FROM `skind`, so
// the same pair stores a string header and reads it as an i64 — or stores an
// i64 and reads it as a string pointer, which is a segfault waiting for a
// caller. Nothing in the type system objects; the value simply stops existing.
//
// It cost a day to find: `read_result_field` in code/eval.v builds exactly that
// zero-ascription node for every attribute-backed field read in the tree, so
// `[?http-client target=…]` came back with `is_string()` FALSE, the target read
// as empty, and forty-four service fixtures failed as "connection refused" —
// a diagnosis that points at sockets and not at a scalar constructor. XSP-AUTH
// version negotiation failed the same way, through `mk_scalar(.string_type,
// a.value)` over an int-valued attribute.
//
// Honoring the value over the ascription restores exactly the pre-flip
// behaviour for those callers and changes NOTHING for correct ones: an
// agreeing pair (`.date_type` over a string, `.int_type` over an i64) keeps its
// ascription, because agreement is what the guard tests. A disagreeing pair had
// no coherent reading before the flip either — the value was the only fact —
// so the value is what survives.
//
// #1211 made the unset case NAMEABLE: `ScalarType`'s zero is now `invalid_type`,
// so `ScalarNode{ value: sv }` with no `data_type` arrives here as an explicit
// "derive it", and only a REAL ascription is ever compared against the payload.
pub fn mk_scalar(t ScalarType, v ScalarValue) Node {
	kt := if t != .invalid_type && scalar_type_payload_kind(t) == v.kind() { t } else { scalar_type_for_kind(v.kind()) }
	match v.kind() {
		.int_kind { return Node{ nkind: .scalar_node, skind: kt, u: NodePayload{ i: v.int_value() } } }
		.float_kind { return Node{ nkind: .scalar_node, skind: kt, u: NodePayload{ f: v.float_value() } } }
		.bool_kind { return Node{ nkind: .scalar_node, skind: kt, u: NodePayload{ b: v.bool_value() } } }
		.null_kind { return Node{ nkind: .scalar_node, skind: kt, u: NodePayload{ i: 0 } } }
		.string_kind {
			if v.big {
				// cx-core-data#62: a bigint held as its limbs stays so.
				return Node{ nkind: .scalar_node, flags: node_flag_big, skind: kt, u: NodePayload{ p_big: unsafe { v.u.p_big } } }
			}
			if v.dec {
				// cx-core-data#75: a decimal held as its fixed point stays so.
				return Node{ nkind: .scalar_node, flags: node_flag_dec, skind: kt, u: NodePayload{ d: unsafe { v.u.d } } }
			}
			if v.parts && kt == .bytes_type {
				// parts ascribed bytes stay parts (node_flag_oct beside node_flag_parts)
				return Node{ nkind: .scalar_node, flags: node_flag_oct | node_flag_parts, skind: kt, u: NodePayload{ p_parts: unsafe { v.u.p_parts } } }
			}
			if v.oct && kt == .bytes_type {
				// octets ascribed bytes stay octets; under any other
				// ascription they are their image, a plain string payload
				return Node{ nkind: .scalar_node, flags: node_flag_oct, skind: kt, u: NodePayload{ s: unsafe { v.u.s } } }
			}
			return Node{ nkind: .scalar_node, skind: kt, u: NodePayload{ s: v.string_value() } }
		}
	}
}

// mk_text builds a text node from its string.
pub fn mk_text(v string) Node {
	return Node{ nkind: .text_node, u: NodePayload{ s: v } }
}

// ── mutable accessors ───────────────────────────────────────────────────────
//
// Only the COMPOUND kinds have these. An inline kind has no shared payload to
// write through, so a site that mutated one rebuilds the node instead — there
// was exactly one such site in the tree (canonical_datetime's datetime
// canonicalisation) and it became a rebuild, which is correct in both
// representations.

// element_mut returns a WRITABLE reference to the Element payload. Writes are seen by
// every holder of this node.
pub fn (n Node) element_mut() &Element {
	return n.element()
}

// comment_node_mut returns a WRITABLE reference to the CommentNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) comment_node_mut() &CommentNode {
	return n.comment_node()
}

// pi_node_mut returns a WRITABLE reference to the PINode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) pi_node_mut() &PINode {
	return n.pi_node()
}

// xml_decl_node_mut returns a WRITABLE reference to the XMLDeclNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) xml_decl_node_mut() &XMLDeclNode {
	return n.xml_decl_node()
}

// cx_directive_node_mut returns a WRITABLE reference to the CXDirectiveNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) cx_directive_node_mut() &CXDirectiveNode {
	return n.cx_directive_node()
}

// block_content_node_mut returns a WRITABLE reference to the BlockContentNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) block_content_node_mut() &BlockContentNode {
	return n.block_content_node()
}

// entity_decl_node_mut returns a WRITABLE reference to the EntityDeclNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) entity_decl_node_mut() &EntityDeclNode {
	return n.entity_decl_node()
}

// element_decl_node_mut returns a WRITABLE reference to the ElementDeclNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) element_decl_node_mut() &ElementDeclNode {
	return n.element_decl_node()
}

// attlist_decl_node_mut returns a WRITABLE reference to the AttlistDeclNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) attlist_decl_node_mut() &AttlistDeclNode {
	return n.attlist_decl_node()
}

// notation_decl_node_mut returns a WRITABLE reference to the NotationDeclNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) notation_decl_node_mut() &NotationDeclNode {
	return n.notation_decl_node()
}

// doctype_decl_mut returns a WRITABLE reference to the DoctypeDecl payload. Writes are seen by
// every holder of this node.
pub fn (n Node) doctype_decl_mut() &DoctypeDecl {
	return n.doctype_decl()
}

// conditional_sect_node_mut returns a WRITABLE reference to the ConditionalSectNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) conditional_sect_node_mut() &ConditionalSectNode {
	return n.conditional_sect_node()
}

// eval_directive_node_mut returns a WRITABLE reference to the EvalDirectiveNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) eval_directive_node_mut() &EvalDirectiveNode {
	return n.eval_directive_node()
}

// sequence_node_mut returns a WRITABLE reference to the SequenceNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) sequence_node_mut() &SequenceNode {
	return n.sequence_node()
}

// array_node_mut returns a WRITABLE reference to the ArrayNode payload. Writes are seen by
// every holder of this node.
//
// An array held as its items alone has no ArrayNode to write (cx-core-data#99):
// it is refused, loudly, as map_raw refuses a shape-shared map.
pub fn (n Node) array_node_mut() &ArrayNode {
	if n.nkind == .array_node && n.flags & node_flag_inline != 0 {
		panic('array_node_mut: an array held as its items alone has no ArrayNode to write (node_flag_inline)')
	}
	return n.array_node()
}

// map_node_mut returns a WRITABLE reference to the MapNode payload. Writes are seen by
// every holder of this node.
//
// A shape-shared map has no MapNode to write (cx-core-data#91): it is refused
// by map_raw. A writer of a map it owns puts map_unshared() in the node's place
// first, then writes that (the canonical passes write no map: they copy the ones
// they change). Never call it on a map another thread may be reading; the put
// paths do not (map_grow.v).
pub fn (n Node) map_node_mut() &MapNode {
	return n.map_raw()
}

// map_unshared is a shape-shared map as a PLAIN map node of the same entries,
// with its own index (the same denotation, cx-private#1925): what a writer of a
// map it owns puts in the node's place before map_node_mut. Any other node is answered
// as it is.
pub fn (n Node) map_unshared() Node {
	if !n.map_is_shaped() {
		return n
	}
	m := n.shaped_map().materialized()
	return mk_map_node(MapNode{
		es: m.entries()
	})
}

// path_node_mut returns a WRITABLE reference to the PathNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) path_node_mut() &PathNode {
	return n.path_node()
}

// match_node_mut returns a WRITABLE reference to the MatchNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) match_node_mut() &MatchNode {
	return n.match_node()
}

// modify_node_mut returns a WRITABLE reference to the ModifyNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) modify_node_mut() &ModifyNode {
	return n.modify_node()
}

// document_node_mut returns a WRITABLE reference to the DocumentNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) document_node_mut() &DocumentNode {
	return n.document_node()
}

// iterator_node_mut returns a WRITABLE reference to the IteratorNode payload. Writes are seen by
// every holder of this node.
pub fn (n Node) iterator_node_mut() &IteratorNode {
	return n.iterator_node()
}

// lazy_record_mut returns a WRITABLE reference to the LazyRecord payload. Writes are seen by
// every holder of this node.
pub fn (n Node) lazy_record_mut() &LazyRecord {
	return n.lazy_record()
}

// native_held_mut returns a WRITABLE reference to the NativeHeld payload (its memo and flags). Writes
// are seen by every holder of this node.
pub fn (n Node) native_held_mut() &NativeHeld {
	return n.native_held()
}
// ── The scalar-value access API (RP-2, the half that was missed) ─────────────
//
// The Node API above gives `n.is_int()` / `n.int_value()` / `mk_int(v)` for a
// scalar NODE. It does not cover `ScalarValue` itself, and `ScalarValue` is
// named directly at ~1,600 sites: 1,171 `ScalarValue(x)` widenings, 395 `is`
// tests, and match dispatch in 39 files. RP-2's measured surface counted them
// ("~1,800 ScalarValue mentions") but the first API did not give them a seam,
// so they still name the sum type.
//
// That matters because §3.1 replaces `ScalarValue` with `Scalar`, a 24-byte
// inline struct: at the flip it stops being a sum type, and every one of those
// sites is a hard error. They get the same treatment as the Node sites — an API
// now, over the CURRENT sum type, behavior-free, so the flip changes these
// bodies and not the call sites.
//
// Same naming rule as the Node half. The receivers differ, so `is_int()` and
// `int_value()` coexist on `Node` and on `ScalarValue` without ambiguity.

// ScalarValueKind names the five shapes a ScalarValue's PAYLOAD can take. It is
// NOT `ScalarType`: ScalarType is the ascribed CX type (date, decimal, u16, …),
// several of which are carried as a string. This is the representation kind.
pub enum ScalarValueKind as u8 {
	int_kind
	float_kind
	bool_kind
	string_kind
	null_kind
}

// kind returns the scalar value's payload shape.
pub fn (v ScalarValue) kind() ScalarValueKind {
	return v.vkind
}

// name returns the kind's spelling, for diagnostics.
pub fn (k ScalarValueKind) name() string {
	match k {
		.int_kind { return 'int' }
		.float_kind { return 'float' }
		.bool_kind { return 'bool' }
		.string_kind { return 'string' }
		.null_kind { return 'null' }
	}
}

// is_int reports whether the payload is an integer.
pub fn (v ScalarValue) is_int() bool {
	return v.vkind == .int_kind
}

// is_float reports whether the payload is a float.
pub fn (v ScalarValue) is_float() bool {
	return v.vkind == .float_kind
}

// is_bool reports whether the payload is a boolean.
pub fn (v ScalarValue) is_bool() bool {
	return v.vkind == .bool_kind
}

// is_string reports whether the payload is a string — true for every
// string-carried CX type (date, decimal, bigint, …), which `ScalarType`
// distinguishes and this does not.
pub fn (v ScalarValue) is_string() bool {
	return v.vkind == .string_kind
}

// is_null reports whether the payload is the null value.
pub fn (v ScalarValue) is_null() bool {
	return v.vkind == .null_kind
}

// int_value returns the integer payload. Panics on any other kind.
pub fn (v ScalarValue) int_value() i64 {
	if v.vkind != .int_kind {
		panic(scalar_value_panic('int_value', v))
	}
	return unsafe { v.u.i }
}

// float_value returns the float payload. Panics on any other kind.
pub fn (v ScalarValue) float_value() f64 {
	if v.vkind != .float_kind {
		panic(scalar_value_panic('float_value', v))
	}
	return unsafe { v.u.f }
}

// bool_value returns the boolean payload. Panics on any other kind.
pub fn (v ScalarValue) bool_value() bool {
	if v.vkind != .bool_kind {
		panic(scalar_value_panic('bool_value', v))
	}
	return unsafe { v.u.b }
}

// string_value returns the string payload. Panics on any other kind.
pub fn (v ScalarValue) string_value() string {
	if v.vkind != .string_kind {
		panic(scalar_value_panic('string_value', v))
	}
	if v.big {
		return big_image(unsafe { v.u.p_big })
	}
	if v.dec {
		return dec_fix_image(unsafe { v.u.d })
	}
	if v.parts {
		return octets_image(unsafe { v.u.p_parts }.octets())
	}
	if v.oct {
		return octets_image(unsafe { v.u.s })
	}
	return unsafe { v.u.s }
}

// is_octets reports a bytes value held as its octets (sv_octets).
pub fn (v ScalarValue) is_octets() bool {
	return v.vkind == .string_kind && v.oct
}

// octets answers a bytes value's octets when it is held as them (sv_octets),
// none when it is an image.
pub fn (v ScalarValue) octets() ?string {
	if v.vkind == .string_kind && v.oct {
		if v.parts {
			return unsafe { v.u.p_parts }.octets()
		}
		return unsafe { v.u.s }
	}
	return none
}

// value_parts answers a bytes value held as its parts (sv_parts), none for any other.
pub fn (v ScalarValue) value_parts() ?&BytesParts {
	if v.vkind == .string_kind && v.parts {
		return unsafe { v.u.p_parts }
	}
	return none
}

// octets_image renders the `0x…` image of a bytes value's octets: `0x`, then
// two lower-case hex digits an octet — the image a read of the same octets
// wrote before the value could be held as octets.
pub fn octets_image(o string) string {
	n := o.len
	unsafe {
		mut p := malloc_noscan(2 * n + 3)
		p[0] = `0`
		p[1] = `x`
		digits := c'0123456789abcdef'
		src := o.str
		mut q := p + 2
		for i in 0 .. n {
			c := src[i]
			q[0] = digits[c >> 4]
			q[1] = digits[c & 15]
			q += 2
		}
		p[2 * n + 2] = 0
		return tos(p, 2 * n + 2)
	}
}

// is_big reports a bigint value held as its limbs (sv_big).
pub fn (v ScalarValue) is_big() bool {
	return v.vkind == .string_kind && v.big
}

// is_dec reports a decimal value held as its fixed point (sv_dec).
pub fn (v ScalarValue) is_dec() bool {
	return v.vkind == .string_kind && v.dec
}

// dec_fix answers a decimal value's fixed point when it is held as its value
// (sv_dec), none when it is an image.
pub fn (v ScalarValue) dec_fix() ?DecFix {
	if v.vkind == .string_kind && v.dec {
		return unsafe { v.u.d }
	}
	return none
}

// big_limbs answers a bigint value's limbs when it is held as its value
// (sv_big), none when it is an image.
pub fn (v ScalarValue) big_limbs() ?&BigLimbs {
	if v.vkind == .string_kind && v.big {
		return unsafe { v.u.p_big }
	}
	return none
}

fn scalar_value_panic(want string, v ScalarValue) string {
	return 'cx: scalar accessor `${want}()` called on a ${v.kind().name()} value'
}

// ── scalar-value constructors ───────────────────────────────────────────────

// sv_int builds an integer scalar value.
pub fn sv_int(v i64) ScalarValue {
	return ScalarValue{ vkind: .int_kind, u: ScalarPayload{ i: v } }
}

// sv_float builds a float scalar value.
pub fn sv_float(v f64) ScalarValue {
	return ScalarValue{ vkind: .float_kind, u: ScalarPayload{ f: v } }
}

// sv_bool builds a boolean scalar value.
pub fn sv_bool(v bool) ScalarValue {
	return ScalarValue{ vkind: .bool_kind, u: ScalarPayload{ b: v } }
}

// sv_string builds a string scalar value.
pub fn sv_string(v string) ScalarValue {
	return ScalarValue{ vkind: .string_kind, u: ScalarPayload{ s: v } }
}

// sv_big builds a bigint value held as its limbs (cx-core-data#62): a
// string-kind value whose image is rendered on string_value().
pub fn sv_big(b &BigLimbs) ScalarValue {
	return ScalarValue{ vkind: .string_kind, big: true, u: ScalarPayload{ p_big: b } }
}

// sv_dec builds a decimal value held as its fixed point (cx-core-data#75): a
// string-kind value whose image is rendered on string_value(). The fixed point
// must come from numeric_exact_fix.v's constructors (it renders).
pub fn sv_dec(d DecFix) ScalarValue {
	return ScalarValue{ vkind: .string_kind, dec: true, u: ScalarPayload{ d: d } }
}

// sv_octets builds a bytes value held as its octets
// (https://github.com/cx-home/cx-private/issues/2052): a string-kind value
// whose payload is the octets — a string of bytes, not text — and whose `0x…`
// image is rendered on string_value(). mk_scalar keeps the octets under the
// bytes ascription only.
pub fn sv_octets(o string) ScalarValue {
	return ScalarValue{ vkind: .string_kind, oct: true, u: ScalarPayload{ s: o } }
}

// sv_null builds the null scalar value.
pub fn sv_null() ScalarValue {
	return ScalarValue{ vkind: .null_kind, u: ScalarPayload{ i: 0 } }
}

// sv_of widens a payload of any scalar kind, dispatched at COMPILE time.
//
// Unlike the retracted generic `mk` for Nodes — where 445 of 446 candidate
// sites turned out to be identity casts and it ended with no consumers — the
// `ScalarValue(x)` casts were measured before this was written: the arguments
// are concrete payloads (`i`, `s`, `name`, `path`, `true`, `NullValue{}`), so
// ~1,100 of the 1,171 are genuine widenings and convert by substituting
// `ScalarValue(` -> `sv_of(`. A non-payload argument is a $compile_error naming
// the type.
pub fn sv_of[T](v T) ScalarValue {
	$if T is i64 {
		return sv_int(v)
	} $else $if T is f64 {
		return sv_float(v)
	} $else $if T is bool {
		return sv_bool(v)
	} $else $if T is string {
		return sv_string(v)
	} $else $if T is NullValue {
		return sv_null()
	} $else $if T is ScalarValue {
		return v
	} $else {
		$compile_error('sv_of(): not a scalar payload — want i64, f64, bool, string or NullValue')
	}
}

// ── equality ────────────────────────────────────────────────────────────────
//
// These operators are NOT optional and NOT a nicety. V derives `==` for a
// struct field by field, and for a union field that means comparing the raw
// 16 bytes. For an int, float or bool payload that is correct (the union is
// zero-filled at construction). For a STRING payload it compares the string
// header — the data POINTER — so two equal strings at different addresses
// compare unequal.
//
// That is not hypothetical: without this, `[= "abc" "abc"]` answered false and
// every `$cx:hash` identity check went with it. The sum-type representation
// dispatched on the variant and got this right for free; the compact one has to
// say it.
//
// Note for anyone testing this: an assertion built from two string LITERALS
// cannot catch it. V interns literals, so both sides hold the same pointer and
// raw-byte comparison accidentally succeeds. A real test must build one side at
// runtime — see node_api_test.

// == compares two scalar values by KIND and PAYLOAD, never by raw union bytes.
pub fn (a ScalarValue) == (b ScalarValue) bool {
	if a.vkind != b.vkind {
		return false
	}
	return match a.vkind {
		.int_kind { a.int_value() == b.int_value() }
		.float_kind { a.float_value() == b.float_value() }
		.bool_kind { a.bool_value() == b.bool_value() }
		.null_kind { true }
		.string_kind { a.string_value() == b.string_value() }
	}
}

// == compares two nodes SHALLOWLY: same kind, and for a scalar the same ascribed
// type and payload. Compound kinds compare by payload IDENTITY (the pointer),
// which is what the boxed variant did and what IteratorNode's identity-by-address
// contract (OQ4) depends on. Deep structural comparison is `nodes_equal`.
pub fn (a Node) == (b Node) bool {
	if a.nkind != b.nkind {
		return false
	}
	if a.nkind == .scalar_node {
		return a.skind == b.skind && a.scalar_value() == b.scalar_value()
	}
	return unsafe { a.u.p_element == b.u.p_element }
}
