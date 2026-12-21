module cx

// binary.v — compact binary wire format for AST and stream events.
// Used by cx_to_ast_bin and cx_to_events_bin.
//
// All integers are little-endian.
// Strings:    u32(byte_len) + raw bytes  (no null terminator)
// OptStrings: u8(0|1) + str if 1
//
// Returned buffer layout (from to_heap()):
//   [u32 LE: payload_size] [payload bytes]
// Caller reads the 4-byte size, then reads that many bytes.
// Free with cx_free().

// ── byte buffer ───────────────────────────────────────────────────────────────

struct BinBuf {
mut:
	buf []u8
	// cx-core-data#97: a measuring pass. While `measure` is set nothing is written and `n` counts the
	// bytes the same calls would write, so emit_ast_bin sizes its image once, exactly, before writing it
	// (a buffer grown by doubling allocated about twice the image, and the framed copy once more).
	measure bool
	n       int
}

fn (mut b BinBuf) u8_(v u8) {
	if b.measure {
		b.n++
		return
	}
	b.buf << v
}

fn (mut b BinBuf) u16_(v u16) {
	if b.measure {
		b.n += 2
		return
	}
	b.buf << u8(v & 0xFF)
	b.buf << u8(v >> 8)
}

// cnt16_ writes a 16-bit count at a site that has no wide form (ast-bin.md §4.1): a count past 65,535
// is refused by name at encode, never written wrapped (cx-core-data#84; §7.3 "there is no silent-loss
// path"). The four containers that can hold that many children — Element, SequenceNode, ArrayNode,
// MapNode — and the document's two counts have wide forms instead (wide_count).
fn (mut b BinBuf) cnt16_(n int, site string) {
	if n > 0xFFFF {
		panic('ast_bin: ${site} of ${n} exceeds the 65,535 a 16-bit count holds (ast-bin.md §4.1; cx-core-data#84)')
	}
	b.u16_(u16(n))
}

// wide_count is the count past which a container takes its wide tag (0x19–0x1C, a u32 count) and a
// document its version-11 envelope (cx-core-data#84). At or under it, the 16-bit form is written byte
// for byte as before.
const wide_count = 0xFFFF

fn (mut b BinBuf) u32_(v u32) {
	if b.measure {
		b.n += 4
		return
	}
	b.buf << u8(v & 0xFF)
	b.buf << u8((v >> 8) & 0xFF)
	b.buf << u8((v >> 16) & 0xFF)
	b.buf << u8(v >> 24)
}

fn (mut b BinBuf) str_(s string) {
	n := s.len
	b.u32_(u32(n))
	if n == 0 || b.measure {
		b.n += n
		return
	}
	old_len := b.buf.len
	unsafe {
		b.buf.grow_len(n)
		vmemcpy(&b.buf[old_len], s.str, n)
	}
}

fn (mut b BinBuf) bytes_(bs []u8) {
	n := bs.len
	b.u32_(u32(n))
	if n == 0 || b.measure {
		b.n += n
		return
	}
	old_len := b.buf.len
	unsafe {
		b.buf.grow_len(n)
		vmemcpy(&b.buf[old_len], bs.data, n)
	}
}

fn (mut b BinBuf) optstr_(s ?string) {
	if v := s {
		b.u8_(1)
		b.str_(v)
	} else {
		b.u8_(0)
	}
}

fn inferred_type(v ScalarValue) string {
	return match v.kind() {
		.int_kind { 'int' }
		.float_kind { 'float' }
		.bool_kind { 'bool' }
		.null_kind { 'null' }
		.string_kind { 'string' }
	}
}

// scalar_str_ writes scalar_value_str(v) as str_ would: an integer's decimal digits are written in
// place (int.str() made a string of them for every integer attribute and scalar); other kinds as before.
fn (mut b BinBuf) scalar_str_(v ScalarValue) {
	if v.kind() != .int_kind {
		b.str_(scalar_value_str(v))
		return
	}
	i := v.int_value()
	neg := i < 0
	// the magnitude as u64: -(min i64) does not fit an i64
	mag := if neg { u64(-(i + 1)) + 1 } else { u64(i) }
	mut digits := 1
	for t := mag; t >= 10; t /= 10 {
		digits++
	}
	n := if neg { digits + 1 } else { digits }
	b.u32_(u32(n))
	if b.measure {
		b.n += n
		return
	}
	old_len := b.buf.len
	unsafe { b.buf.grow_len(n) }
	mut m := mag
	for k := old_len + n - 1; k >= old_len + n - digits; k-- {
		b.buf[k] = u8(`0` + m % 10)
		m /= 10
	}
	if neg {
		b.buf[old_len] = `-`
	}
}

fn (mut b BinBuf) attr_(a Attribute) {
	b.str_(a.name)
	b.scalar_str_(a.value)
	// Always encode inferred type so decoders can reconstruct typed values.
	// Unlike JSON (which uses native types), binary stores strings + type tag.
	// Honour the explicit data_type when present — needed for kinds whose
	// ScalarValue payload aliases another kind (e.g. atom stores its name
	// as a `string` ScalarValue but is a distinct atom_type).
	type_tag := if dt := a.data_type() {
		dt
	} else {
		inferred_type(a.value)
	}
	b.str_(type_tag)
	// v3.4: is_ref flag — distinguishes a bare-`@id` reference
	// (round-trips as `name=@id`) from a literal string starting with `@`
	// (round-trips quoted). Format version 2 added.
	b.u8_(if a.is_ref { u8(1) } else { u8(0) })
	// Attribute body tail slot (format version 5). The node-valued
	// Attribute.body channel was REMOVED (#396 owner ruling 1b,
	// 2026-07-13: attributes are strictly scalar), so the flag is always
	// 0 — the v5 layout stays byte-stable without a version bump.
	b.u8_(0)
}

// to_heap returns a heap-allocated, length-prefixed buffer.
// [u32 LE: payload_size][payload bytes]
fn (b BinBuf) to_heap() &char {
	size := b.buf.len
	raw := unsafe { &u8(malloc(size + 4)) }
	unsafe {
		raw[0] = u8(size & 0xFF)
		raw[1] = u8((size >> 8) & 0xFF)
		raw[2] = u8((size >> 16) & 0xFF)
		raw[3] = u8(size >> 24)
		if size > 0 {
			vmemcpy(voidptr(usize(voidptr(raw)) + 4), voidptr(b.buf.data), size)
		}
	}
	return unsafe { &char(raw) }
}

// ── Event encoder ─────────────────────────────────────────────────────────────
//
// Type IDs (u8):
//   0x01 StartDoc     — no payload
//   0x02 EndDoc       — no payload
//   0x03 StartElement — str:name  optstr:anchor  optstr:data_type  optstr:merge  u16:attr_count  attrs[]
//   0x04 EndElement   — str:name
//   0x05 Text         — str:value
//   0x06 Scalar       — str:data_type  str:value
//   0x07 Comment      — str:value
//   0x08 PI           — str:target  optstr:data
//   0x09 EntityRef    — str:name
//   0x0A RawText      — str:value
//   0x0B Alias        — str:name
//   0x0C StartTable   — str:name  u32:col_spec_len  raw bytes (events-layer col-spec, §1.1)
//   0x0D RowGroup     — u32:row_count  u32:payload_len  raw bytes (§3.11.2 plain-body)
//   0x0E EndTable     — str:name
//   0x0F XMLDecl      — str:version  optstr:encoding  optstr:standalone (streaming.md §XMLDecl)
//
// Attr: str:name  str:value  str:inferred_type  u8:is_ref (v2+)

fn encode_event(mut b BinBuf, e StreamEvent) {
	match e {
		StreamStartDoc {
			b.u8_(0x01)
		}
		StreamEndDoc {
			b.u8_(0x02)
		}
		StreamStartElement {
			b.u8_(0x03)
			b.str_(e.name)
			b.optstr_(e.anchor)
			b.optstr_(e.data_type)
			b.optstr_(e.merge)
			b.cnt16_(e.attrs.len, "a stream StartElement's attribute count")
			for a in e.attrs {
				b.attr_(a)
			}
		}
		StreamEndElement {
			b.u8_(0x04)
			b.str_(e.name)
		}
		StreamText {
			b.u8_(0x05)
			b.str_(e.value)
		}
		StreamScalar {
			b.u8_(0x06)
			b.str_(e.data_type)
			b.str_(scalar_value_str(e.value))
		}
		StreamComment {
			b.u8_(0x07)
			b.str_(e.value)
		}
		StreamPI {
			b.u8_(0x08)
			b.str_(e.target)
			b.optstr_(e.data)
		}
		StreamEntityRef {
			b.u8_(0x09)
			b.str_(e.name)
		}
		StreamRawText {
			b.u8_(0x0A)
			b.str_(e.value)
		}
		StreamAlias {
			b.u8_(0x0B)
			b.str_(e.name)
		}
		StreamStartTable {
			b.u8_(0x0C)
			b.str_(e.name)
			b.bytes_(e.col_spec)
		}
		StreamRowGroup {
			b.u8_(0x0D)
			b.u32_(e.row_count)
			b.bytes_(e.payload)
		}
		StreamEndTable {
			b.u8_(0x0E)
			b.str_(e.name)
		}
		StreamXMLDecl {
			b.u8_(0x0F)
			b.str_(e.version)
			b.optstr_(e.encoding)
			b.optstr_(e.standalone)
		}
	}
}

pub fn events_to_bin(events []StreamEvent) BinBuf {
	mut b := BinBuf{}
	b.u32_(u32(events.len))
	for e in events {
		encode_event(mut b, e)
	}
	return b
}

// ── AST encoder ───────────────────────────────────────────────────────────────
//
// Document:
//   u8(version=2)  u16(prolog_count)  nodes[]  u16(element_count)  nodes[]
//
// Format version history:
//   1 — original layout (pre-2026-05).
// 2 — v3.4: Element gains optstr:id after merge; Attr gains
//       u8:is_ref after inferred_type.
// 3 — v3.4: Element gains optstr:body_ref after id, carrying
//       the bare-ref body form `[ref @<name>]`.
//   4 — schema fragments (spec/03-approved/core/schema.md §8): CXDirective gains
//       optstr:anchor + u16:item_count + items[] after attrs[]. Added for
//       the standalone-fragment form `[?cx frag &name [body :TYPE :flags]]`
//       (retired at I5 stream 1 — legacy texts still parse; schema load
//       rejects them) and any future directive that nests a body. v1-3
//       decoders see the attrs-only shape and treat anchor/items as
//       none/empty.
// 5 — three CX program surface additions land
//       in ast_bin. New node tags 0x0D (Interpolation) and 0x0E (EvalDirective)
//       carry the [?=EXPR] and [?Name ...] forms. Attribute encoding gains
//       a body tail (u8:body_flag + u16:body_count + nodes[] when flag=1)
//       carrying the BracketBody attribute-value form `name=[BodyItem*]`.
//       v1-4 decoders treated the new nodes as 0xFF skip and never saw the
//       body tail because the producer didn't emit it.
// 6 — three new container Item kinds
//       land in ast_bin. New node tags 0x0F (SequenceNode), 0x10
//       (ArrayNode), 0x11 (MapNode). MapNode entries encode a flattened
//       atomic key (key_data_type:String + key_value:String) followed by
//       a recursively-encoded value node. Capability bit 29 signals
//       support; v1-5 decoders MUST reject buffers whose version byte
//       is >= 6.
// 9 — #464: the pooled Element.table payload joins the wire. A
//       table-bearing Element counts one extra child and encodes a
//       table record (tag 0x17, ast-bin.md §4.8) as the FIRST entry of
//       nodes[]. Emitted only when a table is present anywhere in the
//       Document (common case stays at v6/v8 — byte-identical to the
//       pre-#464 layout, so every buffer an old reader could decode is
//       unchanged). Decoders reject 0x17 in a < v9 envelope. Capability
//       bit 40 signals support. (v7 reserved; v8 = MatchNode/ModifyNode.)
// 10 — RULED: MSS-4 (#917): the declaration-only map entry `{k: ::T}`
//       joins the wire. A declared entry's key_data_type string carries a
//       `+decl:<kind>` suffix (`string+decl:int`); its value node is the
//       inert null placeholder (never the entry's value — value reads are
//       ABSENT). Emitted only when a declaration is present anywhere in
//       the Document (common case stays at v6/v8/v9 — byte-identical).
//       v1-9 decoders MUST reject v10 buffers.
//
// Node type IDs (u8):
//   0x01 Element      — str:name  optstr:anchor  optstr:data_type  optstr:merge
//                       optstr:id (v2+)  optstr:body_ref (v3+)
//                       u16:attr_count  attrs[]  u16:child_count  nodes[]
//   0x02 Text         — str:value
//   0x03 Scalar       — str:data_type  str:value
//   0x04 Comment      — str:value
//   0x05 RawText      — str:value
//   0x06 EntityRef    — str:name
//   0x07 Alias        — str:name
//   0x08 PI           — str:target  optstr:data
//   0x09 XMLDecl      — str:version  optstr:encoding  optstr:standalone
//   0x0A CXDirective  — u16:attr_count  attrs[]
//                       optstr:anchor (v4+)  u16:child_count (v4+)  nodes[] (v4+)
//   0x0C BlockContent — u16:child_count  nodes[]
//   0x0D Interpolation (v5+) — str:expr
//   0x0E EvalDirective (v5+) — str:name  u16:attr_count  attrs[]
//                              u16:item_count  nodes[]
//   0x0F SequenceNode (v6+) — u16:item_count  nodes[]
//   0x10 ArrayNode    (v6+) — u16:item_count  nodes[]
//   0x11 MapNode      (v6+) — u16:entry_count  entries[]
//                             entry: str:key_data_type  str:key_value  node:value
//                             (v10+: a declared entry suffixes key_data_type
//                             with `+decl:<kind>` and carries a null
//                             placeholder value node)
//   0x17 TableRecord  (v9+) — u16:col_count  cols[]  u32:row_count  rows[]
//                             col: str:name  str:type_name ('' = string-default)
//                             row: u16:cell_count (MUST == col_count)  cells[]
//                             cell: one node — 0x03 Scalar (int/float/bool/
//                             null/string) or 0x0F/0x10/0x11 collection.
//                             NOT a standalone Node kind: valid ONLY as the
//                             first entry of an Element's nodes[] (counted in
//                             child_count); it re-attaches as Element.table.
//   0xFF skip         — unknown/DTD node (decoder skips, no payload follows)
//
// Attribute payload (per attr inside any node that holds attrs[]):
//   str:name  str:value  str:inferred_type
//   u8:is_ref (v2+)
//   u8:body_flag (v5+)   — 0 = absent (no further bytes)
//                          1 = present, followed by u16:body_count + nodes[]

fn encode_node(mut b BinBuf, n Node) {
	match n.kind() {
		.element {
			e := n.element()
			// cx-core-data#97: the metadata and table are read from the fields. Element is @[heap], and
			// V copies a by-value @[heap] receiver to the heap on every call (cx-home/v#73): the six
			// accessors here (anchor, data_type, merge, id, body_ref, table_opt) cost 96 bytes each on
			// V 6323f0d -gc e, ~576 bytes an element, the larger part of an image's cost.
			has_table := !isnil(e.table)
			mut child_n := e.items.len
			if has_table {
				child_n++
			}
			// cx-core-data#84: an element of more than 65,535 attributes or
			// children takes the wide tag 0x19 — the same layout with u32
			// counts; every other element keeps 0x01 byte for byte
			wide := e.attrs.len > wide_count || child_n > wide_count
			b.u8_(if wide { u8(0x19) } else { u8(0x01) })
			b.str_(e.name)
			if isnil(e.meta) {
				// anchor, data_type, merge, id, body_ref: all absent
				b.u8_(0)
				b.u8_(0)
				b.u8_(0)
				b.u8_(0)
				b.u8_(0)
			} else {
				m := e.meta
				b.optstr_(m.anchor)
				b.optstr_(m.data_type)
				b.optstr_(m.merge)
				// v3.4: syntactic ID declaration (`#name`).
				b.optstr_(m.id)
				// v3.4: body-position reference `[ref @<name>]`.
				b.optstr_(m.body_ref)
			}
			if wide {
				b.u32_(u32(e.attrs.len))
			} else {
				b.u16_(u16(e.attrs.len))
			}
			for a in e.attrs {
				b.attr_(a)
			}
			// #464 / format v9: the pooled `[table[…]]` payload rides as
			// a table record (tag 0x17) in the FIRST child slot, counted
			// in child_count. Emitting it in tag-read position keeps old
			// readers fail-loud (unknown tag) on the unversioned
			// single-node frame, and byte-stability for every table-free
			// element (no unconditional flag byte).
			if wide {
				b.u32_(u32(child_n))
			} else {
				b.u16_(u16(child_n))
			}
			if has_table {
				encode_table_record(mut b, e.table)
			}
			for child in e.items {
				encode_node(mut b, child)
			}
		}
		.text_node {
			t := n.text_node()
			b.u8_(0x02)
			b.str_(t.value)
		}
		.scalar_node {
			s := n.scalar_node()
			b.u8_(0x03)
			b.str_(scalar_type_name(s.data_type))
			b.scalar_str_(s.value)
		}
		.comment_node {
			c := n.comment_node()
			b.u8_(0x04)
			b.str_(c.value)
		}
		.raw_text_node {
			rt := n.raw_text_node()
			b.u8_(0x05)
			b.str_(rt.value)
		}
		.entity_ref_node {
			er := n.entity_ref_node()
			b.u8_(0x06)
			b.str_(er.name)
		}
		.alias_node {
			al := n.alias_node()
			b.u8_(0x07)
			b.str_(al.name)
		}
		// I1 row 9 (L78): the authorable variable hole — additive tag 0x18
		// (the next free node ID; 0x17 is the v9 table record).
		.hole_node {
			hl := n.hole_node()
			b.u8_(0x18)
			b.str_(hl.name)
		}
		.pi_node {
			pi := n.pi_node()
			b.u8_(0x08)
			b.str_(pi.target)
			b.optstr_(pi.data)
		}
		.xml_decl_node {
			xd := n.xml_decl_node()
			b.u8_(0x09)
			b.str_(xd.version)
			b.optstr_(xd.encoding)
			b.optstr_(xd.standalone)
		}
		.cx_directive_node {
			cd := n.cx_directive_node()
			b.u8_(0x0A)
			b.cnt16_(cd.attrs.len, "a CXDirective's attribute count")
			for a in cd.attrs {
				b.attr_(a)
			}
			// format version 4 — directive `&anchor` + nested
			// children (spec/03-approved/core/schema.md §8 standalone fragment form).
			b.optstr_(cd.anchor)
			b.cnt16_(cd.items.len, "a CXDirective's child count")
			for child in cd.items {
				encode_node(mut b, child)
			}
		}
		.block_content_node {
			bc := n.block_content_node()
			b.u8_(0x0C)
			b.cnt16_(bc.items.len, "a BlockContent's child count")
			for item in bc.items {
				encode_node(mut b, item)
			}
		}
		.interpolation_node {
			ip := n.interpolation_node()
			// v3.5 [58] — `[?=EXPR]`. EXPR carried verbatim.
			b.u8_(0x0D)
			b.str_(ip.expr)
		}
		.eval_directive_node {
			ed := n.eval_directive_node()
			// v3.5 [59] — `[?Name ...]`. Attrs may carry
			// BracketBody values via the v5 attr tail.
			b.u8_(0x0E)
			b.str_(ed.name)
			b.cnt16_(ed.attrs.len, "an EvalDirective's attribute count")
			for a in ed.attrs {
				b.attr_(a)
			}
			b.cnt16_(ed.items.len, "an EvalDirective's item count")
			for child in ed.items {
				encode_node(mut b, child)
			}
		}
		.sequence_node {
			sq := n.sequence_node()
			// v6 [56a] — `(a, b, c)` flat sequence. Items
			// already flattened by the parser per CXDM §1.2.
			// cx-core-data#84: more than 65,535 items take the wide tag 0x1A (a u32 count)
			if sq.items.len > wide_count {
				b.u8_(0x1A)
				b.u32_(u32(sq.items.len))
			} else {
				b.u8_(0x0F)
				b.u16_(u16(sq.items.len))
			}
			for child in sq.items {
				encode_node(mut b, child)
			}
		}
		.array_node {
			ar := n.array_node()
			// v6 [56b] — `[a, b, c]` nested-preserving array.
			// cx-core-data#84: more than 65,535 items take the wide tag 0x1B (a u32 count)
			if ar.items.len > wide_count {
				b.u8_(0x1B)
				b.u32_(u32(ar.items.len))
			} else {
				b.u8_(0x10)
				b.u16_(u16(ar.items.len))
			}
			for child in ar.items {
				encode_node(mut b, child)
			}
		}
		.map_node {
			mp := n.map_node()
			// v6 [56c] — `{k: v, k: v}`. Keys flattened as
			// scalar-type-tag + canonical-string per ast_bin §4.3.
			// cx-core-data#84: more than 65,535 entries take the wide tag 0x1C (a u32 count)
			if mp.len() > wide_count {
				b.u8_(0x1C)
				b.u32_(u32(mp.len()))
			} else {
				b.u8_(0x11)
				b.u16_(u16(mp.len()))
			}
			for entry in mp.entries() {
				// v10 (RULED: MSS-4 #917): a declared entry suffixes its
				// key type with `+decl:<kind>`; the value node is the inert
				// null placeholder.
				if entry.decl_kind() != '' {
					b.str_('${entry.key_kind()}+decl:${entry.decl_kind()}')
				} else {
					b.str_(entry.key_kind())
				}
				b.scalar_str_(entry.key_value)
				encode_node(mut b, entry.value)
			}
		}
		.path_node {
			pn := n.path_node()
			// v8 — first-class CXPath (grafted I5-s17 W6, fulfilling
			// capability bit 36's three-kinds-jointly promise). Wire
			// layout per spec/03-approved/core/ast-bin.md §4.4 implemented in
			// path_node_codec.v; the standalone codec emits the §4.4
			// payload bytes, we prepend the kind tag 0x13 here.
			b.u8_(0x13)
			payload := encode_path_node(pn)
			for by in payload {
				b.u8_(by)
			}
		}
		.match_node {
			mt := n.match_node()
			// v8 — multi-arm `[?match]`. Wire layout per
			// spec/03-approved/core/ast-bin.md §4.5 implemented in match_node_codec.v.
			// The standalone codec emits the §4.5 payload bytes; we
			// prepend the kind tag 0x14 here at the dispatch level.
			b.u8_(0x14)
			encode_match_node_into(mut b, mt)
		}
		.iterator_node {
			it := n.iterator_node()
			// Iterator wire format (cap bit 37, tag 0x16).
			// Replaces the W3a defence-in-depth encode-as-Sequence
			// workaround. The new opcode carries `source_kind` +
			// `single_use` flag + recursively-encoded `source_args`;
			// runtime-derived `memo` / `exhausted` are NOT serialised
			// (decoders restore a fresh iterator that re-evaluates from
			// source on first pull). See spec/03-approved/core/ast-bin.md §4.3.
			// cx-core-data#9: an opaque materialized wrapper (a collection
			// lifted into the iterator algebra — no source program, its items
			// in memo, exhausted from birth) has no program to carry; its
			// items ARE its value, so it rides as the SequenceNode §4.7 admits
			// in a source position. Dropping memo left `take 2 over
			// (1, 2, 3)` with a range of zero arguments on decode.
			if it.source_args.len == 0 && it.exhausted && it.source_kind != .iter_none {
				encode_node(mut b, mk_sequence_node(SequenceNode{ items: it.memo }))
				return
			}
			b.u8_(0x16)
			// cx-core-data#8: the wire byte is §4.7's table, not the
			// in-memory ordinal; a kind with no wire code (a live socket or
			// server walk, an unbounded generator) writes the reserved
			// 0xFF, which every decoder refuses by name.
			b.u8_(iterator_kind_wire_code(it.source_kind))
			b.u8_(if it.single_use { u8(1) } else { u8(0) })
			b.cnt16_(it.source_args.len, "an IteratorNode's source argument count")
			for arg in it.source_args {
				encode_node(mut b, arg)
			}
		}
		.modify_node {
			md := n.modify_node()
			// v8 — pure-functional `[?modify]`. Wire layout
			// per spec/03-approved/core/ast-bin.md §4.6 implemented in modify_node_codec.v.
			// The standalone codec emits the §4.6 payload bytes; we
			// prepend the kind tag 0x15 here at the dispatch level.
			b.u8_(0x15)
			encode_modify_node_into(mut b, md)
		}
		else {
			// DTD nodes are not used by language bindings; emit 0xFF skip.
			b.u8_(0xFF)
		}
	}
}

// encode_table_record writes the v9 table record (tag 0x17,
// ast-bin.md §4.8) carrying the pooled Element.table payload. Columns
// are (name, type_name) string pairs — empty type_name = undeclared /
// string-default, mirroring the canonical CX header and the AST-JSON
// "table" object (#443). Each row leads with its own cell count
// (MUST equal col_count — the decoder's malformed-payload tripwire)
// followed by one recursively-encoded node per cell: scalar cells as
// 0x03 Scalar, collection cells via the existing 0x0F/0x10/0x11
// encodings. The runtime provenance flag `from_chunked` is NOT on the
// wire (decoded tables restore false).
fn encode_table_record(mut b BinBuf, td &TableData) {
	b.u8_(0x17)
	b.cnt16_(td.cols.len, "a table record's column count")
	for c in td.cols {
		b.str_(c.name)
		b.str_(c.type_name)
	}
	b.u32_(u32(td.rows.len))
	for row in td.rows {
		b.cnt16_(row.len, "a table record row's cell count")
		for cell in row {
			encode_node(mut b, table_cell_wire_node(cell))
		}
	}
}

// table_cell_wire_node lifts one TableCellValue into the Node it
// encodes as: scalar variants become a 0x03 Scalar (typed per the
// in-memory variant — declared column types like `date` keep their
// string payload, the column header carries the type); collection
// variants ride their own tags.
fn table_cell_wire_node(c TableCellValue) Node {
	return match c {
		bool { mk_bool(c) }
		i64 { mk_int(c) }
		f64 { mk_float(c) }
		string { mk_string(c) }
		NullValue { mk_null() }
		ArrayNode { mk_array_node(c) }
		MapNode { mk_map_node(c) }
		SequenceNode { mk_sequence_node(c) }
	}
}

// has_table_node returns true iff any Element in the slice (or any
// nested node reachable through items / entries / iterator source
// args) carries a table payload. Used by doc_to_bin to bump the
// version byte to 9 only when the 0x17 record is actually emitted,
// keeping table-free Documents byte-identical to the pre-#464 layout.
fn has_table_node(nodes []Node) bool {
	for n in nodes {
		if node_has_table(n) {
			return true
		}
	}
	return false
}

fn node_has_table(n Node) bool {
	return match n.kind() {
		.element {
			e := n.element()
			// The bind must not be followed by a line opening with `!` —
			// V reads that as result propagation on the accessor call.
			pooled := !isnil(e.table)
			pooled || has_table_node(e.items)
		}
		.block_content_node {
			has_table_node(n.block_content_node().items)
		}
		.cx_directive_node {
			has_table_node(n.cx_directive_node().items)
		}
		.eval_directive_node {
			has_table_node(n.eval_directive_node().items)
		}
		.sequence_node {
			has_table_node(n.sequence_node().items)
		}
		.array_node {
			has_table_node(n.array_node().items)
		}
		.iterator_node {
			has_table_node(n.iterator_node().source_args)
		}
		.map_node {
			for entry in n.map_node().entries() {
				if node_has_table(entry.value) { return true }
			}
			false
		}
		else {
			false
		}
	}
}

// has_map_decl_node reports whether any MapNode in the slice (or nested
// anywhere below it) carries a declaration-only entry (RULED: MSS-4
// #917) — the v10 bump condition, same additive discipline as v8/v9.
fn has_map_decl_node(nodes []Node) bool {
	for n in nodes {
		if node_has_map_decl(n) {
			return true
		}
	}
	return false
}

fn node_has_map_decl(n Node) bool {
	return match n.kind() {
		.element {
			has_map_decl_node(n.element().items)
		}
		.cx_directive_node {
			has_map_decl_node(n.cx_directive_node().items)
		}
		.eval_directive_node {
			has_map_decl_node(n.eval_directive_node().items)
		}
		.sequence_node {
			has_map_decl_node(n.sequence_node().items)
		}
		.array_node {
			has_map_decl_node(n.array_node().items)
		}
		.iterator_node {
			has_map_decl_node(n.iterator_node().source_args)
		}
		.map_node {
			for entry in n.map_node().entries() {
				if entry.decl_kind() != '' {
					return true
				}
				if node_has_map_decl(entry.value) { return true }
			}
			false
		}
		else {
			false
		}
	}
}

// has_v8_node returns true iff any node in the slice (or any nested
// node reachable through items / entries) is a v8 kind (PathNode +
// MatchNode + ModifyNode — the bit-36 trio, complete since I5-s17 W6).
// Used by doc_to_bin to bump the version byte from 6 → 8 only when a
// v8 variant is actually present, keeping the common-case Document
// envelope at v6 for binding compatibility.
fn has_v8_node(nodes []Node) bool {
	for n in nodes {
		if node_is_v8(n) {
			return true
		}
	}
	return false
}

fn node_is_v8(n Node) bool {
	return match n.kind() {
		.path_node, .match_node, .modify_node {
			true
		}
		.element {
			has_v8_node(n.element().items)
		}
		.block_content_node {
			has_v8_node(n.block_content_node().items)
		}
		.cx_directive_node {
			has_v8_node(n.cx_directive_node().items)
		}
		.eval_directive_node {
			has_v8_node(n.eval_directive_node().items)
		}
		.sequence_node {
			has_v8_node(n.sequence_node().items)
		}
		.array_node {
			has_v8_node(n.array_node().items)
		}
		.map_node {
			for entry in n.map_node().entries() {
				if node_is_v8(entry.value) { return true }
			}
			false
		}
		else {
			false
		}
	}
}

// has_wide_node reports whether any node in the slice (or nested below it) is a container of more than
// 65,535 children — one that encode_node writes under a wide tag (0x19–0x1C). A document holding one,
// or holding more than 65,535 prolog or top-level nodes, takes the version-11 envelope (cx-core-data#84):
// a v10 reader refuses it by version instead of misreading a tag it does not know.
fn has_wide_node(nodes []Node) bool {
	for n in nodes {
		if node_is_wide(n) {
			return true
		}
	}
	return false
}

fn node_is_wide(n Node) bool {
	return match n.kind() {
		.element {
			e := n.element()
			// the field, not table_opt(): its by-value @[heap] receiver was copied once an element
			// (cx-core-data#97, cx-home/v#73)
			mut child_n := e.items.len
			if !isnil(e.table) {
				child_n++
			}
			e.attrs.len > wide_count || child_n > wide_count || has_wide_node(e.items)
		}
		.sequence_node {
			items := n.sequence_node().items
			items.len > wide_count || has_wide_node(items)
		}
		.array_node {
			items := n.array_node().items
			items.len > wide_count || has_wide_node(items)
		}
		.map_node {
			mp := n.map_node()
			if mp.len() > wide_count {
				return true
			}
			for entry in mp.entries() {
				if node_is_wide(entry.value) { return true }
			}
			false
		}
		.block_content_node {
			has_wide_node(n.block_content_node().items)
		}
		.cx_directive_node {
			has_wide_node(n.cx_directive_node().items)
		}
		.eval_directive_node {
			has_wide_node(n.eval_directive_node().items)
		}
		.iterator_node {
			has_wide_node(n.iterator_node().source_args)
		}
		else {
			false
		}
	}
}

pub fn doc_to_bin(doc Document) BinBuf {
	mut b := BinBuf{}
	doc_into_bin(mut b, doc.prolog, doc.elements, doc_bin_version(doc.prolog, doc.elements))
	return b
}

// doc_bin_version is the envelope version doc_to_bin writes for a document of these prolog and
// element nodes: 6, or the version of the newest extension the document holds (8, 9, 10, 11). Read
// once an emit: emit_ast_bin's measuring pass and its writing pass share it. It takes the two
// node lists, not the Document: with the Document by value, each of an emit's three calls allocated
// about 272 bytes on V 6323f0d -gc e (cx-core-data#97, the write-1 document).
fn doc_bin_version(prolog []Node, elements []Node) u8 {
	// v6 is the common-case envelope (collection-literal). We
	// bump to v8 ONLY when a v8-only Node variant (MatchNode tag 0x14
	// or ModifyNode tag 0x15 / 0030) is present anywhere
	// in the Document tree. Keeping the common case at v6 preserves
	// language-binding compatibility — bindings without cap-bit 36
	// continue to decode every Document they could decode before.
	// Cap bit 36 (`0x1000000000` per spec/03-approved/core/abi.md §1.5) signals reader
	// support; v6/v7 readers MUST reject v8 buffers.
	v8_needed := has_v8_node(prolog) || has_v8_node(elements)
	// #464: the Element table record (tag 0x17) is a v9 extension —
	// bump ONLY when a table payload is actually present so the common
	// case keeps its previous envelope (same additive discipline as the
	// v6→v8 bump below). Capability bit 40 signals reader support;
	// v6/v8 readers MUST reject v9 buffers.
	v9_needed := has_table_node(prolog) || has_table_node(elements)
	// RULED: MSS-4 (#917): declaration-only map entries are a v10
	// extension — bump ONLY when one is present (additive discipline).
	v10_needed := has_map_decl_node(prolog) || has_map_decl_node(elements)
	// cx-core-data#84: a wide container (tags 0x19–0x1C) or more than 65,535 prolog / top-level nodes is
	// a v11 extension — bump ONLY then (additive discipline); v11's two document counts are u32.
	v11_needed := prolog.len > wide_count || elements.len > wide_count || has_wide_node(prolog)
		|| has_wide_node(elements)
	return if v11_needed {
		u8(11) // v11 — wide containers (0x19–0x1C) and u32 document counts.
	} else if v10_needed {
		u8(10) // v10 — declaration-only map entries (`+decl:` key suffix).
	} else if v9_needed {
		u8(9) // v9 — Element table record (0x17).
	} else if v8_needed {
		u8(8) // v8 — PathNode (0x13) + MatchNode (0x14) + ModifyNode
		// (0x15) in the node-kind table (the three kinds
		// capability bit 36 gates jointly; PathNode joined at
		// I5-s17 W6).
	} else {
		u8(6) // v6 — collection literals.
	}
}

// doc_into_bin writes the ast_bin payload of a document of these prolog and element nodes, its envelope
// at `version`, into b (or, measuring, counts it)
fn doc_into_bin(mut b BinBuf, prolog []Node, elements []Node, version u8) {
	b.u8_(version)
	v11 := version == 11
	if v11 {
		b.u32_(u32(prolog.len))
	} else {
		b.u16_(u16(prolog.len))
	}
	for n in prolog {
		encode_node(mut b, n)
	}
	if v11 {
		b.u32_(u32(elements.len))
	} else {
		b.u16_(u16(elements.len))
	}
	for n in elements {
		encode_node(mut b, n)
	}
}

// emit_ast_bin returns a framed [u32 LE size][payload] binary AST as
// []u8. Public counterpart to bin_to_doc; test-friendly. The C ABI
// uses doc_to_bin + to_heap to return the same shape as &char.
//
// cx-core-data#97: the image is measured first (the same encoder, writing nothing) and then written
// once into a buffer of exactly its size, the size header in place: it allocates the image once,
// where it was grown by doubling and copied again behind the header (about 9x the image with the
// per-element accessor copies the encoder no longer makes).
pub fn emit_ast_bin(doc Document) []u8 {
	version := doc_bin_version(doc.prolog, doc.elements)
	mut m := BinBuf{
		measure: true
	}
	doc_into_bin(mut m, doc.prolog, doc.elements, version)
	mut b := BinBuf{
		buf: []u8{cap: m.n + 4}
	}
	b.u32_(u32(m.n))
	doc_into_bin(mut b, doc.prolog, doc.elements, version)
	return framed_bin(mut b)
}

// framed_bin is b's buffer with its first four bytes, the size header, set to the payload written
// after them: the measured size, unless a measuring pass ever disagreed with its writing pass, in
// which case the bytes written are the truth (and the buffer grew to hold them).
fn framed_bin(mut b BinBuf) []u8 {
	sz := u32(b.buf.len - 4)
	b.buf[0] = u8(sz & 0xFF)
	b.buf[1] = u8((sz >> 8) & 0xFF)
	b.buf[2] = u8((sz >> 16) & 0xFF)
	b.buf[3] = u8(sz >> 24)
	return b.buf
}

// emit_node_bin returns the framed [u32 LE size][payload] ast_bin of a single
// Node — the per-object encoding used by the cxstore content-addressed engine
// (docs-src/canonical/cxstore/object_model.md Appendix A.1). Mirrors
// emit_ast_bin but encodes one node rather than a whole Document, so a subtree
// can be hashed and stored independently. Deterministic: same node → same
// bytes (encode_node uses fixed tags + field order).
pub fn emit_node_bin(n Node) []u8 {
	// measured, then written once at its size (cx-core-data#97, as emit_ast_bin)
	mut m := BinBuf{
		measure: true
	}
	encode_node(mut m, n)
	mut b := BinBuf{
		buf: []u8{cap: m.n + 4}
	}
	b.u32_(u32(m.n))
	encode_node(mut b, n)
	return framed_bin(mut b)
}

// node_bin_len is the length of emit_node_bin(n) — the framed ast_bin of `n` — measured with
// nothing allocated, so a caller can size one buffer for its own header and the node's bytes
// (https://github.com/cx-home/cx-platform-store/issues/174)
pub fn node_bin_len(n Node) int {
	mut m := BinBuf{
		measure: true
	}
	encode_node(mut m, n)
	return m.n + 4
}

// emit_node_bin_to appends emit_node_bin(n) — the same bytes — to `out`, in place when `out` has
// the room (node_bin_len), else grown once to exactly what it needs: a store object's payload
// is a header and the node's bytes, written into one buffer rather than the node's own buffer
// copied in behind the header (cx-platform-store#174: 266 B a child of a 12,000-child put)
pub fn emit_node_bin_to(mut out []u8, n Node) {
	mut m := BinBuf{
		measure: true
	}
	encode_node(mut m, n)
	need := m.n + 4
	if out.cap - out.len < need {
		mut g := []u8{cap: out.len + need}
		g << out
		out = unsafe { g }
	}
	mut b := BinBuf{
		buf: unsafe { out }
	}
	b.u32_(u32(m.n))
	encode_node(mut b, n)
	out = unsafe { b.buf }
}

// ── Binary AST decoder (Phase 2c) ────────────────────────────────────────────
//
// Symmetric inverse of doc_to_bin / encode_node. Used by cabi.v's
// cx_ast_bin_to_<format> functions to close audit finding CB-1.
// Bindings can decode binary AST bytes back to a Document and emit
// any target format without going through CX text round-trips.
//
// Input: framed [u32 LE size][payload] matching to_heap()'s output.

struct AstReader {
mut:
	buf     []u8
	pos     int
	version u8 = 6 // ast_bin format version (defaulted to current; bin_to_doc
	// sets it explicitly from the buffer header).
}

pub fn bin_to_doc(framed []u8) !Document {
	if framed.len < 4 {
		return error('ast_bin: input too short for size header')
	}
	size := u32(framed[0]) | (u32(framed[1]) << 8) | (u32(framed[2]) << 16) | (u32(framed[3]) << 24)
	// u64 comparison: a size >= 2^31 would make int(size) negative and slip
	// past a signed 4+int(size) guard, then panic in the slice below on
	// hostile/corrupt framing (cx R3.2, audit F-23 — the daemon must refuse
	// loudly, never crash).
	if u64(4) + u64(size) > u64(framed.len) {
		return error('ast_bin: declared payload (${size}) exceeds remaining input')
	}
	mut r := AstReader{
		buf: unsafe { framed[4..4 + int(size)] }
		pos: 0
	}
	version := r.read_u8()!
	// graft (/ 0030): v7 is reserved (no node-kind
	// changes shipped at v7); v8 introduces MatchNode (0x14) +
	// ModifyNode (0x15) — PathNode (0x13) wire payload exists but
	// remains parallel-only at this graft (decoded at the standalone
	// codec entry, not from encode_node dispatch). v9 introduces the
	// Element table record (0x17, #464). Reader accepts 1..9; the v9
	// decoder reuses the v6 decode_node dispatch table extended with
	// the 0x14 / 0x15 arms below and the decode_element table-record
	// hook.
	if version < 1 || version > 11 {
		return error('ast_bin: unsupported version ${version}')
	}
	r.version = version
	// v11 (cx-core-data#84): the two document counts are u32
	prolog_count := if version >= 11 { int(r.read_u32()!) } else { int(r.read_u16()!) }
	r.count_fits(prolog_count, 'the prolog count')!
	mut prolog := []Node{cap: prolog_count}
	for _ in 0 .. prolog_count {
		prolog << r.decode_node()!
	}
	elem_count := if version >= 11 { int(r.read_u32()!) } else { int(r.read_u16()!) }
	r.count_fits(elem_count, 'the element count')!
	mut elements := []Node{cap: elem_count}
	for _ in 0 .. elem_count {
		elements << r.decode_node()!
	}
	r.all_read('the document')!
	mut doc := Document{
		prolog:   prolog
		elements: elements
	}
	resolve_namespaces(mut doc)
	validate_reserved_ns_bindings(doc)!
	resolve_ids(doc)!
	return doc
}

// node_from_bin decodes a single Node from framed [u32 LE size][payload] bytes
// produced by emit_node_bin — the inverse used by the cxstore content-addressed
// engine to reconstruct a subtree object (object_model.md Appendix A). The
// payload is a bare encode_node stream (no version/prolog framing), so the
// reader is primed at the max node version to accept every node kind.
pub fn node_from_bin(framed []u8) !Node {
	if framed.len < 4 {
		return error('ast_bin: input too short for size header')
	}
	size := u32(framed[0]) | (u32(framed[1]) << 8) | (u32(framed[2]) << 16) | (u32(framed[3]) << 24)
	// u64 comparison — see bin_to_doc: a size >= 2^31 must not overflow the
	// guard into a slice panic (cx R3.2, audit F-23).
	if u64(4) + u64(size) > u64(framed.len) {
		return error('ast_bin: declared payload (${size}) exceeds remaining input')
	}
	mut r := AstReader{
		buf:     unsafe { framed[4..4 + int(size)] }
		pos:     0
		version: 11
	}
	n := r.decode_node()!
	r.all_read('the node frame')!
	return n
}

// all_read refuses a frame with bytes past its last node (cx-core-data#84): a count that says fewer
// children than the bytes carry — a 16-bit count written wrapped — is refused, never read short.
fn (r &AstReader) all_read(what string) ! {
	if r.pos != r.buf.len {
		return error('ast_bin: ${r.buf.len - r.pos} byte(s) after the last node of ${what} — a count disagrees with the bytes that follow (ast-bin.md §2)')
	}
}

// count_fits refuses a count larger than the bytes left could hold (every node is at least one byte),
// before a slice of that capacity is allocated for it.
fn (r &AstReader) count_fits(n int, what string) ! {
	if n < 0 || n > r.buf.len - r.pos {
		return error('ast_bin: ${what} ${n} exceeds the ${r.buf.len - r.pos} byte(s) left')
	}
}

fn (mut r AstReader) read_u8() !u8 {
	if r.pos >= r.buf.len { return error('ast_bin: unexpected end of input') }
	v := r.buf[r.pos]
	r.pos++
	return v
}

fn (mut r AstReader) read_u16() !u16 {
	if r.pos + 2 > r.buf.len { return error('ast_bin: truncated u16') }
	v := u16(r.buf[r.pos]) | (u16(r.buf[r.pos + 1]) << 8)
	r.pos += 2
	return v
}

fn (mut r AstReader) read_u32() !u32 {
	if r.pos + 4 > r.buf.len { return error('ast_bin: truncated u32') }
	v := u32(r.buf[r.pos]) | (u32(r.buf[r.pos + 1]) << 8) | (u32(r.buf[r.pos + 2]) << 16) | (u32(r.buf[
		r.pos + 3]) << 24)
	r.pos += 4
	return v
}

fn (mut r AstReader) read_str() !string {
	n := r.read_u32()!
	if int(n) > r.buf.len - r.pos {
		return error('ast_bin: string length ${n} exceeds remaining input')
	}
	bs := r.buf[r.pos..r.pos + int(n)]
	r.pos += int(n)
	return bs.bytestr()
}

// OptStr is `!?string` spelled in V (cx-private#1442): V rejects a Result
// whose success arm is an Option, so read_optstr answers a Result of this
// one-field struct. `r.read_optstr()!.val` is the field's ?string — a failed
// read propagates through `!`, an absent field is none, and no call site can
// confuse the two (the former `!(bool, string)` tuple made every site rewrap
// a flag by hand). Measured: 13 ns per optional field either way (3M fields,
// -prod, macOS arm64), so the shape is free.
struct OptStr {
	val ?string
}

fn (mut r AstReader) read_optstr() !OptStr {
	flag := r.read_u8()!
	if flag == 0 { return OptStr{} }
	if flag != 1 { return error('ast_bin: invalid optstr flag ${flag}') }
	return OptStr{
		val: r.read_str()!
	}
}

fn (mut r AstReader) read_attr() !Attribute {
	name := r.read_str()!
	val_str := r.read_str()!
	type_str := r.read_str()!
	mut attr := decode_attribute(name, val_str, type_str)
	if r.version >= 2 {
		// v3.4: is_ref flag.
		flag := r.read_u8()!
		attr.is_ref = flag == 1
	}
	if r.version >= 5 {
		// v5 attr body tail slot. The node-valued Attribute.body channel
		// was REMOVED (#396 ruling 1b) — the flag must be 0; a blob
		// carrying flag=1 encodes a value the data model no longer
		// represents and fails loud.
		body_flag := r.read_u8()!
		if body_flag != 0 {
			return error('ast_bin: attr body_flag ${body_flag} — node-valued attribute bodies were removed (scalar-only attributes, D2/#396)')
		}
	}
	return attr
}

fn decode_attribute(name string, val_str string, type_str string) Attribute {
	// D3: the carrier is the canonical type NAME. `string` and the
	// default/empty tag carry no annotation (none); every other valid tag
	// — including the sized numerics the closed enum could not name —
	// round-trips verbatim.
	dt := if type_str == '' || type_str == 'string' || !is_valid_type_tag(type_str) {
		?string(none)
	} else {
		?string(type_str)
	}
	val := scalar_value_from_str(val_str, type_str)
	return new_attribute(name, val, AttributeMeta{ data_type: dt })
}

fn scalar_value_from_str(s string, type_str string) ScalarValue {
	// Collapse sized numerics (u16/i32/f32/…) to their base kind for the
	// runtime value model (D3) — the precise type name is preserved on the
	// carrier, not in the value payload. Unknown / string / date / decimal /
	// bigint / bytes / atom keep the raw string payload.
	base := scalar_type_from_name(type_str) or { return sv_of(s) }
	return match base {
		.int_type { sv_of(s.i64()) }
		.float_type { sv_of(cx_str_f64(s)) }
		.bool_type { sv_of(s == 'true') }
		.null_type { sv_of(NullValue{}) }
		else { sv_of(s) }
	}
}

fn (mut r AstReader) decode_node() !Node {
	tag := r.read_u8()!
	return match tag {
		0x01 {
			r.decode_element_wide(false)!
		}
		0x02 {
			mk_text(r.read_str()!)
		}
		0x03 {
			r.decode_scalar()!
		}
		0x04 {
			mk_comment_node(CommentNode{ value: r.read_str()! })
		}
		0x05 {
			mk_raw_text_node(RawTextNode{ value: r.read_str()! })
		}
		0x06 {
			mk_entity_ref_node(EntityRefNode{ name: r.read_str()! })
		}
		0x07 {
			mk_alias_node(AliasNode{ name: r.read_str()! })
		}
		0x08 {
			r.decode_pi()!
		}
		0x09 {
			r.decode_xmldecl()!
		}
		0x0A {
			r.decode_directive()!
		}
		0x0C {
			r.decode_blockcontent()!
		}
		0x0D {
			r.decode_interpolation()!
		}
		0x0E {
			r.decode_eval_directive()!
		}
		0x0F {
			r.decode_sequence_node(false)!
		}
		0x10 {
			r.decode_array_node(false)!
		}
		0x11 {
			r.decode_map_node(false)!
		}
		// v11 (cx-core-data#84): the wide containers — the same layouts with u32 counts
		0x19 {
			r.wide_ok()!
			r.decode_element_wide(true)!
		}
		0x1A {
			r.wide_ok()!
			r.decode_sequence_node(true)!
		}
		0x1B {
			r.wide_ok()!
			r.decode_array_node(true)!
		}
		0x1C {
			r.wide_ok()!
			r.decode_map_node(true)!
		}
		0x13 {
			r.decode_path_node_dispatch()!
		} // v8
		0x14 {
			r.decode_match_node_dispatch()!
		} // v8
		0x15 {
			r.decode_modify_node_dispatch()!
		} // v8
		0x16 {
			r.decode_iterator_node()!
		} // IteratorNode
		0x17 {
			// v9 table record — NOT a standalone Node kind. Only
			// decode_element's first-child hook may consume it; reaching
			// it through the generic dispatch means the record sits in a
			// position the format forbids (top level, prolog, non-first
			// child, nested container, cell). Fail loud, never misparse.
			error('ast_bin: table record (0x17) outside the first child slot of an Element at offset ${r.pos - 1}')
		}
		0x18 {
			mk_hole_node(HoleNode{ name: r.read_str()! })
		} // I1 row 9: variable hole
		0xFF {
			mk_text('')
		} // skip — unknown / DTD nodes
		else {
			error('ast_bin: unknown node tag 0x${tag:02x} at offset ${r.pos - 1}')
		}
	}
}

// decode_path_node_dispatch — the dispatch-side counterpart to
// encode_node's 0x13 arm (grafted I5-s17 W6); re-enters
// path_node_codec.v's standalone reader at the same AstReader.
fn (mut r AstReader) decode_path_node_dispatch() !Node {
	node := r.decode_path_node()!
	return mk_path_node(node)
}

// decode_match_node_dispatch is the dispatch-side counterpart to
// match_node_codec.v's standalone `decode_match_node`. The standalone
// entry signature is `(buf []u8, mut offset &int) !MatchNode`; the
// dispatch path here is already inside an `AstReader` walk, so we
// re-enter the standalone reader's method directly (same receiver,
// same buf, same pos). Wrapping is one line; the codec file owns the
// §4.5 wire layout.
fn (mut r AstReader) decode_match_node_dispatch() !Node {
	node := r.decode_match_node()!
	return mk_match_node(node)
}

// decode_modify_node_dispatch — symmetric to decode_match_node_dispatch;
// re-enters modify_node_codec.v's standalone reader at the same AstReader.
fn (mut r AstReader) decode_modify_node_dispatch() !Node {
	node := r.decode_modify_node()!
	return mk_modify_node(node)
}

// wide_ok refuses a wide tag (0x19–0x1C) in an envelope older than version 11.
fn (r &AstReader) wide_ok() ! {
	if r.version < 11 {
		return error('ast_bin: a wide container tag in a v${r.version} envelope — wide containers are a v11 extension')
	}
}

// read_count reads a container's count: u32 under a wide tag, u16 otherwise, and refuses one the bytes
// left cannot hold.
fn (mut r AstReader) read_count(wide bool, what string) !int {
	n := if wide { int(r.read_u32()!) } else { int(r.read_u16()!) }
	r.count_fits(n, what)!
	return n
}

fn (mut r AstReader) decode_element() !Node {
	return r.decode_element_wide(false)
}

fn (mut r AstReader) decode_element_wide(wide bool) !Node {
	name := r.read_str()!
	anchor := r.read_optstr()!.val
	data_type := r.read_optstr()!.val
	merge := r.read_optstr()!.val
	mut id := ?string(none)
	if r.version >= 2 {
		// v3.4: syntactic ID declaration.
		id = r.read_optstr()!.val
	}
	mut body_ref := ?string(none)
	if r.version >= 3 {
		// v3.4: body-position reference.
		body_ref = r.read_optstr()!.val
	}
	attr_count := r.read_count(wide, "an element's attribute count")!
	mut attrs := []Attribute{cap: attr_count}
	for _ in 0 .. attr_count {
		attrs << r.read_attr()!
	}
	child_count := r.read_count(wide, "an element's child count")!
	// v9 table record hook (#464): a table-bearing Element carries its
	// pooled payload as the FIRST entry of nodes[] under tag 0x17,
	// counted in child_count. Peek — only the first child slot may hold
	// it (any other position falls through decode_node's 0x17 reject).
	mut table := ?&TableData(none)
	mut remaining := int(child_count)
	if remaining > 0 && r.pos < r.buf.len && r.buf[r.pos] == 0x17 {
		if r.version < 9 {
			return error('ast_bin: table record (0x17) in a v${r.version} envelope — the Element table payload is a v9 extension')
		}
		r.pos++
		table = r.decode_table_record()!
		remaining--
	}
	mut items := []Node{cap: remaining}
	for _ in 0 .. remaining {
		items << r.decode_node()!
	}
	// An element without metadata (every element of a stored document) is built without an
	// ElementMeta: it is a heap struct, so the literal new_element takes by value — and
	// element_meta_is_empty's parameter after it — were two heap copies, ~1.15 KB an element
	// to learn there was nothing to keep (https://github.com/cx-home/cx-platform-store/issues/61;
	// parse's own element path skips it the same way, parse_alloc_test.v).
	el := if anchor == none && merge == none && data_type == none && id == none && body_ref == none {
		Element{
			name:  name
			attrs: attrs
			items: items
		}
	} else {
		new_element(name, ElementMeta{
			anchor:    anchor
			merge:     merge
			data_type: data_type
			id:        id
			body_ref:  body_ref
		}, attrs, items)
	}
	if td := table {
		return mk_element(el.with_table(td))
	}
	return mk_element(el)
}

// decode_table_record reads the v9 table record body (after the 0x17
// tag): u16:col_count, (name, type_name) string pairs, u32:row_count,
// then per row u16:cell_count (MUST equal col_count) + one node per
// cell. Cells decode through the ordinary node dispatch and are then
// narrowed to the legal cell kinds — 0x03 Scalar carrying one of the
// five base scalar types, or a 0x0F/0x10/0x11 collection. Anything
// else is a malformed payload and fails loud.
fn (mut r AstReader) decode_table_record() !&TableData {
	col_count := r.read_u16()!
	mut cols := []TableColumn{cap: int(col_count)}
	for _ in 0 .. col_count {
		name := r.read_str()!
		type_name := r.read_str()!
		cols << TableColumn{
			name:      name
			type_name: type_name
		}
	}
	row_count := r.read_u32()!
	mut rows := [][]TableCellValue{cap: int(row_count)}
	for row_idx in 0 .. row_count {
		cell_count := r.read_u16()!
		if int(cell_count) != int(col_count) {
			return error('ast_bin: table row ${row_idx} carries ${cell_count} cells; header declares ${col_count} columns')
		}
		mut row := []TableCellValue{cap: int(cell_count)}
		for cell_idx in 0 .. cell_count {
			n := r.decode_node()!
			row << wire_node_to_table_cell(n) or {
				return error('ast_bin: table row ${row_idx} cell ${cell_idx}: ${err.msg()}')
			}
		}
		rows << row
	}
	return &TableData{
		cols: cols
		rows: rows
		// Runtime provenance — not on the wire; restores false.
		from_chunked: false
	}
}

// wire_node_to_table_cell narrows a decoded cell node back to its
// TableCellValue variant. Inverse of table_cell_wire_node.
fn wire_node_to_table_cell(n Node) !TableCellValue {
	match n.kind() {
		.scalar_node {
			s := n.scalar_node()
			return match s.data_type {
				.int_type {
					TableCellValue(s.value.int_value())
				}
				.float_type {
					TableCellValue(s.value.float_value())
				}
				.bool_type {
					TableCellValue(s.value.bool_value())
				}
				.null_type {
					TableCellValue(NullValue{})
				}
				.string_type {
					TableCellValue(s.value.string_value())
				}
				// cx-core-data#7 (ast-bin.md §4.8): a cell's Scalar
				// data_type is one of the five base kinds. An exact-family
				// image (decimal, bigint — I1 row 16) rides the STRING cell
				// slot with the column header carrying the kind, which is
				// what every producer writes; a Scalar{"decimal"} cell is
				// refused, never re-read as its image.
				else {
					error('cell scalar type "${scalar_type_name(s.data_type)}" is not a table-cell kind — a cell Scalar is int, float, bool, null or string; a decimal or bigint image rides the string slot (ast-bin.md §4.8)')
				}
			}
		}
		.array_node {
			return TableCellValue(*n.array_node())
		}
		.map_node {
			return TableCellValue(*n.map_node())
		}
		.sequence_node {
			return TableCellValue(*n.sequence_node())
		}
		else {
			return error('cell node is not a Scalar or Array/Map/Sequence collection')
		}
	}
}

fn (mut r AstReader) decode_scalar() !Node {
	type_str := r.read_str()!
	val_str := r.read_str()!
	dt := match type_str {
		'int' { ScalarType.int_type }
		'float' { ScalarType.float_type }
		'bool' { ScalarType.bool_type }
		'null' { ScalarType.null_type }
		'string' { ScalarType.string_type }
		'date' { ScalarType.date_type }
		'datetime' { ScalarType.datetime_type }
		'bytes' { ScalarType.bytes_type }
		'decimal' { ScalarType.decimal_type }
		'bigint' { ScalarType.bigint_type }
		'duration' { ScalarType.duration_type }
		'period' { ScalarType.period_type }
		'atom' { ScalarType.atom_type }
		'time' { ScalarType.time_type }
		else { ScalarType.string_type }
	}

	// RULED: 1575-a: the decoder is a constructor too — a name [L40] cannot
	// spell has no readable rendering, so the wire payload is refused.
	if dt == .atom_type {
		if why := atom_name_refusal(val_str) {
			return error('ast-bin: ${why}')
		}
	}
	return mk_scalar_node(ScalarNode{
		data_type: dt
		value:     scalar_value_from_str(val_str, type_str)
	})
}

fn (mut r AstReader) decode_pi() !Node {
	target := r.read_str()!
	data := r.read_optstr()!.val
	return mk_pi_node(PINode{ target: target, data: data })
}

fn (mut r AstReader) decode_xmldecl() !Node {
	version := r.read_str()!
	encoding := r.read_optstr()!.val
	standalone := r.read_optstr()!.val
	return mk_xml_decl_node(XMLDeclNode{
		version:    version
		encoding:   encoding
		standalone: standalone
	})
}

fn (mut r AstReader) decode_directive() !Node {
	attr_count := r.read_u16()!
	mut attrs := []Attribute{cap: int(attr_count)}
	for _ in 0 .. attr_count {
		attrs << r.read_attr()!
	}
	mut anchor := ?string(none)
	mut items := []Node{}
	if r.version >= 4 {
		// `&anchor` + nested children (spec/03-approved/core/schema.md §8).
		anchor = r.read_optstr()!.val
		child_count := r.read_u16()!
		items = []Node{cap: int(child_count)}
		for _ in 0 .. child_count {
			items << r.decode_node()!
		}
	}
	return mk_cx_directive_node(CXDirectiveNode{ attrs: attrs, anchor: anchor, items: items })
}

fn (mut r AstReader) decode_blockcontent() !Node {
	child_count := r.read_u16()!
	mut items := []Node{cap: int(child_count)}
	for _ in 0 .. child_count {
		items << r.decode_node()!
	}
	return mk_block_content_node(BlockContentNode{ items: items })
}

fn (mut r AstReader) decode_interpolation() !Node {
	// v3.5 [58] — `[?=EXPR]`.
	expr := r.read_str()!
	return mk_interpolation_node(InterpolationNode{ expr: expr })
}

fn (mut r AstReader) decode_eval_directive() !Node {
	// v3.5 [59] — `[?Name ...]`.
	name := r.read_str()!
	attr_count := r.read_u16()!
	mut attrs := []Attribute{cap: int(attr_count)}
	for _ in 0 .. attr_count {
		attrs << r.read_attr()!
	}
	item_count := r.read_u16()!
	mut items := []Node{cap: int(item_count)}
	for _ in 0 .. item_count {
		items << r.decode_node()!
	}
	return mk_eval_directive_node(EvalDirectiveNode{ name: name, attrs: attrs, items: items })
}

fn (mut r AstReader) decode_sequence_node(wide bool) !Node {
	// v6 [56a] — `(a, b, c)`.
	item_count := r.read_count(wide, "a sequence's item count")!
	mut items := []Node{cap: item_count}
	for _ in 0 .. item_count {
		items << r.decode_node()!
	}
	return mk_sequence_node(SequenceNode{ items: items })
}

// decode_iterator_node decodes tag 0x16. The wire layout is
//   u8:source_kind u8:single_use u16:source_args_count nodes[]
// Runtime-derived `memo` / `exhausted` are NOT on the wire — the
// decoded iterator starts with an empty memo and re-evaluates from
// source on first pull. See spec/03-approved/core/ast-bin.md §4.3.
fn (mut r AstReader) decode_iterator_node() !Node {
	kind_byte := r.read_u8()!
	// cx-core-data#8 (ast-bin.md §4.7): the byte is the spec's 0x00..0x0D
	// table, mapped to the in-memory kind; 0x0E..0xFF are reserved and
	// refused.
	kind := iterator_kind_of_wire_code(kind_byte) or {
		return error('ast_bin: reserved IteratorNode source_kind 0x${kind_byte:02x} (§4.7 defines 0x00..0x0D)')
	}
	single_byte := r.read_u8()!
	if single_byte > 1 {
		return error('ast_bin: reserved IteratorNode single_use byte 0x${single_byte:02x}')
	}
	args_count := r.read_u16()!
	// cx-core-data#8: the per-kind argument shape is fixed (§4.7); a
	// count outside it is refused here — a valid kind with zero
	// arguments used to decode and panic when rendered.
	lo, hi := iterator_kind_arg_bounds(kind)
	if int(args_count) < lo || (hi >= 0 && int(args_count) > hi) {
		return error('ast_bin: IteratorNode ${kind} takes ${iterator_arg_shape_text(lo, hi)} source argument(s), got ${args_count} (§4.7)')
	}
	mut args := []Node{cap: int(args_count)}
	for _ in 0 .. args_count {
		args << r.decode_node()!
	}
	return mk_iterator_node(IteratorNode{
		source_kind: kind
		source_args: args
		memo:        []Node{}
		exhausted:   false
		single_use:  single_byte != 0
	})
}

fn (mut r AstReader) decode_array_node(wide bool) !Node {
	// v6 [56b] — `[a, b, c]`.
	item_count := r.read_count(wide, "an array's item count")!
	mut items := []Node{cap: item_count}
	for _ in 0 .. item_count {
		items << r.decode_node()!
	}
	return mk_array_node(ArrayNode{ items: items })
}

fn (mut r AstReader) decode_map_node(wide bool) !Node {
	// v6 [56c] — `{k: v, k: v}`. Per ast_bin §4.3, each
	// entry is (str:key_data_type, str:key_value, node:value).
	entry_count := r.read_count(wide, "a map's entry count")!
	mut entries := []MapEntry{cap: entry_count}
	for _ in 0 .. entry_count {
		mut key_type_str := r.read_str()!
		// v10 (RULED: MSS-4 #917): a `+decl:<kind>` suffix marks a
		// declaration-only entry; the decoded value node is the inert
		// null placeholder.
		mut decl_kind := ''
		if idx := key_type_str.index('+decl:') {
			decl_kind = key_type_str[idx + 6..]
			key_type_str = key_type_str[..idx]
		}
		key_val_str := r.read_str()!
		// CKEY-1: a compound key's (kind, image) is (array|sequence, its
		// canonical image) — no new tag.
		if is_compound_key_kind(key_type_str) {
			val_c := r.decode_node()!
			ce := mk_entry_compound_checked(key_type_str, key_val_str, val_c)!
			entries << ce.with_decl(decl_kind)
			continue
		}
		key_value := scalar_value_from_str(key_val_str, key_type_str)
		key_type := map_key_type_from_str(key_type_str)
		val_node := r.decode_node()!
		entries << MapEntry{
			key_type:  key_type
			key_value: key_value
			value:     if decl_kind != '' { mk_decl_value(decl_kind) } else { val_node }
		}
	}
	return mk_map_node(MapNode{ es: entries })
}

fn map_key_type_from_str(s string) ScalarType {
	return match s {
		'int' { ScalarType.int_type }
		'float' { ScalarType.float_type }
		'bool' { ScalarType.bool_type }
		'date' { ScalarType.date_type }
		'datetime' { ScalarType.datetime_type }
		'time' { ScalarType.time_type }
		'bytes' { ScalarType.bytes_type }
		'decimal' { ScalarType.decimal_type }
		'bigint' { ScalarType.bigint_type }
		else { ScalarType.string_type }
	}
}

// ── IteratorNode wire table (ast-bin.md §4.7; cx-core-data#8) ─────────────

// iterator_kind_wire_code maps an in-memory kind to §4.7's byte; iter_chain
// is concat's alias slot. A kind with no wire code answers the reserved 0xFF.
fn iterator_kind_wire_code(k IteratorSourceKind) u8 {
	return match k {
		.iter_range { u8(0x00) }
		.iter_map { u8(0x01) }
		.iter_filter { u8(0x02) }
		.iter_take { u8(0x03) }
		.iter_drop { u8(0x04) }
		.iter_concat, .iter_chain { u8(0x05) }
		.iter_zip { u8(0x06) }
		.iter_enumerate { u8(0x07) }
		.iter_chunks { u8(0x08) }
		.iter_cycle { u8(0x09) }
		.iter_scan { u8(0x0A) }
		.iter_flatten { u8(0x0B) }
		.iter_partition { u8(0x0C) }
		.iter_group_by { u8(0x0D) }
		else { u8(0xFF) }
	}
}

fn iterator_kind_of_wire_code(b u8) ?IteratorSourceKind {
	return match b {
		0x00 { IteratorSourceKind.iter_range }
		0x01 { IteratorSourceKind.iter_map }
		0x02 { IteratorSourceKind.iter_filter }
		0x03 { IteratorSourceKind.iter_take }
		0x04 { IteratorSourceKind.iter_drop }
		0x05 { IteratorSourceKind.iter_concat }
		0x06 { IteratorSourceKind.iter_zip }
		0x07 { IteratorSourceKind.iter_enumerate }
		0x08 { IteratorSourceKind.iter_chunks }
		0x09 { IteratorSourceKind.iter_cycle }
		0x0A { IteratorSourceKind.iter_scan }
		0x0B { IteratorSourceKind.iter_flatten }
		0x0C { IteratorSourceKind.iter_partition }
		0x0D { IteratorSourceKind.iter_group_by }
		else { none }
	}
}

// iterator_kind_arg_bounds is §4.7's per-kind source_args shape as
// (min, max); max -1 = variable (≥ min).
fn iterator_kind_arg_bounds(k IteratorSourceKind) (int, int) {
	return match k {
		.iter_range, .iter_scan {
			3, 3
		}
		.iter_map, .iter_filter, .iter_take, .iter_drop, .iter_chunks, .iter_partition,
		.iter_group_by {
			2, 2
		}
		.iter_concat, .iter_chain, .iter_zip {
			1, -1
		}
		.iter_enumerate, .iter_cycle, .iter_flatten {
			1, 1
		}
		else {
			0, -1
		}
	}
}

fn iterator_arg_shape_text(lo int, hi int) string {
	if hi < 0 {
		return 'at least ${lo}'
	}
	if lo == hi {
		return 'exactly ${lo}'
	}
	return '${lo}..${hi}'
}
