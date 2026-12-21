module cx

// canonical_annotation.v — strict-canonical redundant type-ascription strip
// (I1 identity epoch; campaign stream 12, row 2: one value, one spelling).
//
// An element-level `::T` ascription is REDUNDANT when bare re-typing of the
// canonical body image reproduces the same typed value — `[n::int 1]` and
// `[n 1]` denote the same int, so they must share one canonical spelling
// (hence one Tier-1 address). The attr lane has stripped these since D3
// (cx_attr_scalar); this pass closes the element lane by clearing
// `e.data_type` when redundant, so every emit branch renders the bare form
// and the body emitter's quoting rules take over — a date-shaped `::string`
// body emits QUOTED (`[n '2026-08-05']`), exactly as the attr lane quotes
// `v='2026-08-05'`.
//
// Load-bearing ascriptions stay: sized numerics / decimal / bigint / bytes /
// f16 / duration / period (no self-evident lexical form — the same set the
// attr lane keeps glued), array types (`::T[]` / `::[]`), the internal table
// marker, an empty or whitespace-only body (nothing left to re-type), and
// any body that is not exactly one scalar.

// canonicalize_annotations strips every redundant element-level `::T`
// ascription in the document. Runs after canonicalize_datetimes so the
// re-type oracle judges the final (UTC-Z-normalized) body image.
pub fn canonicalize_annotations(mut doc Document) {
	canonical_ann_nodes(mut doc.prolog)
	canonical_ann_nodes(mut doc.elements)
}

// canonical_ann_nodes strips the redundant annotations in `nodes`, canonicalize_doc's
// own list (the document's, or an element's items): an element there is
// canonicalize_node's rebuild, with metadata of its own, written in place. A value is
// the caller's (cx-core-data#91): canonical_ann_value never writes it.
fn canonical_ann_nodes(mut nodes []Node) {
	for i := 0; i < nodes.len; i++ {
		n := nodes[i]
		// `match mut n` smart-cast a COPY here; the accessor aliases, so the
		// element arm takes the copy explicitly before mutating it.
		if n.is_element() {
			mut e := n.element_mut()
			canonical_ann_nodes(mut e.items)
			if element_annotation_is_redundant(e) {
				e.set_data_type(none)
			}
			nodes[i] = n
		} else {
			v, changed := canonical_ann_value(n)
			if changed {
				nodes[i] = v
			}
		}
	}
}

// canonical_ann_value is n with the redundant annotations of the elements in it
// stripped, and whether that is a new value. Copy on write (cx-core-data#91): what
// changes is copied, with every sequence, array, map and element on the way down to
// it; a value with nothing to strip is left as it is.
fn canonical_ann_value(n Node) (Node, bool) {
	match n.kind() {
		.sequence_node {
			if items := canonical_ann_values(n.sequence_node().items) {
				return mk_sequence_node(SequenceNode{
					items: items
				}), true
			}
		}
		.array_node {
			if items := canonical_ann_values(n.array_node().items) {
				return mk_array_node(ArrayNode{
					items: items
				}), true
			}
		}
		.map_node {
			r := canon_map_read(n)
			mut es := []MapEntry{}
			mut copied := false
			for j in 0 .. r.len() {
				v, changed := canonical_ann_value(r.value(j))
				if changed {
					if !copied {
						es = r.entries()
						copied = true
					}
					es[j].value = v
				}
			}
			if copied {
				return mk_map_node(MapNode{
					es: es
				}), true
			}
		}
		.element {
			// an element inside a collection value: its items and metadata are the caller's
			e := n.element()
			items := canonical_ann_values(e.items)
			mut c := Element{
				name:  e.name
				attrs: e.attrs
				items: items or { e.items }
				meta:  e.meta
				table: e.table
			}
			// judged on the element as the passes before left it, as in place
			redundant := element_annotation_is_redundant(c)
			if items != none || redundant {
				if redundant {
					mut m := &ElementMeta{}
					unsafe {
						*m = *e.meta
					}
					c.meta = m
					c.set_data_type(none)
				}
				return mk_element(c), true
			}
		}
		else {}
	}
	return n, false
}

// canonical_ann_values is items with canonical_ann_value applied to each, as a new
// list, or none when no item changed.
fn canonical_ann_values(items []Node) ?[]Node {
	mut out := []Node{}
	mut copied := false
	for i, it in items {
		v, changed := canonical_ann_value(it)
		if changed {
			if !copied {
				out = items.clone()
				copied = true
			}
			out[i] = v
		}
	}
	if copied {
		return out
	}
	return none
}

// element_annotation_is_redundant reports whether e's `::T` ascription is
// reproduced by bare re-typing of the canonical body image — the decision
// table mirrors cx_attr_scalar's attr-lane rules exactly.
fn element_annotation_is_redundant(e Element) bool {
	dt := e.data_type() or { return false }
	if dt.ends_with('[]') || dt == '[]' || dt == 'table' {
		return false
	}
	// Exactly one scalar item — mixed bodies, retained comments, and empty
	// bodies keep their ascription (nothing to re-type in body position).
	if e.items.len != 1 {
		return false
	}
	sn := e.items[0]
	if dt == 'string' {
		// A string body may sit as a coerced ScalarNode (bare token) or a
		// TextNode (quoted source) — the value is the text either way, and
		// a bare or quoted re-read reproduces it: the emitter quotes any
		// image that would autotype away, the empty string survives as `''`
		// (W-6), and whitespace-only strings survive quoted (the W-6
		// companion ruling). Every string body carries its own type — the
		// ascription is always the second spelling.
		match sn.kind() {
			.text_node {
				return true
			}
			.scalar_node {
				s := sn.scalar_node()
				if s.data_type != .string_type {
					return false
				}
				return s.value.is_string()
			}
			else {
				return false
			}
		}
	}
	if !sn.is_scalar_node() {
		return false
	}
	body := sn.scalar_node()
	if dt == 'atom' {
		// The body emits the `:name` sigil, and the sigil alone re-types
		// atom ([L40]) — the head ascription is always the double spelling.
		// (Reserved :true/:false/:null can never be atom names — CXERLEX-ATOM.)
		return body.data_type == .atom_type
	}
	if dt == 'bigint' || dt == 'decimal' {
		// I1 stream 11 (L45 + ruling 2b): the ascription strips exactly when
		// the bare image re-types the SAME kind on its own — over-i64
		// bigints auto-promote ([L20]); fixed-point fractions ARE decimals
		// (2b), so `[a::decimal 1.50]` sheds its annotation while an
		// integral-image decimal (`[a::decimal 2]` → image `2` re-types
		// int) keeps it.
		if sn.is_scalar_node() {
			bg := sn.scalar_node()
			want := if dt == 'bigint' { ScalarType.bigint_type } else { ScalarType.decimal_type }
			if bg.data_type == want {
				re := try_autotype(cx_scalar(bg)) or { return false }
				return re.data_type == want
			}
		}
		return false
	}
	if !type_name_is_auto_recoverable(dt) {
		return false
	}
	// The ascription must agree with the parsed body's kind — a divergent
	// pair is not this pass's business.
	expected := scalar_type_from_name(dt) or { return false }
	if body.data_type != expected {
		return false
	}
	// The bare-typing oracle: the canonical body image must re-type to the
	// same kind (value equality follows — the image IS the value's render).
	re := try_autotype(cx_scalar(body)) or { return false }
	return re.data_type == body.data_type
}
