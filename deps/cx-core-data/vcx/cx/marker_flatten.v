module cx

// marker_flatten.v — the collection-marker → cx-native rewrite, Ring-0.
//
// `flatten_node` is a pure Node → Node rewrite: it lowers the program-side
// envelope markers (`__cx_seq__` / `__cx_arr__` / `__cx_map__`, the anonymous
// `''` carrier, and `__cx_slot:LABEL` children) onto the cx-native
// SequenceNode / ArrayNode / MapNode shapes the canonical emitters consume.
// It touches nothing but `cx` types and has no evaluator dependency.
//
// RULED: CR-1 (ledger/rulings_2026_08_30_codec_ring_layering.md): it lives
// here because the json codec's registry parse half is Ring-0 and calls it.
// The Ring-1 renderer (vcx/code/render.v) keeps one-line aliases so its own
// ~15 call sites are unchanged — one implementation, two spellings, never two
// implementations.

// The envelope marker names. The program layer spells the same three
// literals; these are the single definition the two layers share.
//
// RULED: RP-3 (#1206) — `marker_map_name` no longer names a CARRIER. Maps
// are `MapNode` everywhere at rest; this name belongs to the transient
// Element view the evaluator's CXPath engine materialises to walk a map's
// entries, and the arm below exists because that view can ESCAPE a `//`
// walk as a result value and must lower again before it reaches an emitter.
pub const marker_seq_name = '__cx_seq__'
pub const marker_arr_name = '__cx_arr__'
pub const marker_map_name = '__cx_map__'

// Slot child names carry this prefix so renderers can distinguish elements
// that came from labeled-slot syntax (`[name :label value]`) from elements
// that came from positional body items. The prefix is reserved: user element
// names cannot start with `__cx_slot:` (identifier chars exclude `:`).
pub const marker_slot_prefix = '__cx_slot:'

// map_entry_key_kind reads the KEY kind a `__cx_map__` envelope entry
// CARRIES (#777). Absent on every entry whose kind follows from its image and
// on every directly-constructed stdlib entry — the renderer then falls back to
// the historical image heuristic.
pub fn map_entry_key_kind(e Element) ?string {
	if e.meta == unsafe { nil } {
		return none
	}
	dt := e.meta.key_kind or { return none }
	if dt == '' {
		return none
	}
	return dt
}

// flatten_node recursively rewrites collection markers and labelled slots
// inside a node tree so the canonical-form emitters see cx-native types.
//
// RP-3: maps arrive already cx-native (the readers build `MapNode`), so this
// pass must WALK a map's values — a `__cx_seq__` / `__cx_arr__` envelope can
// still sit inside one — without REBUILDING a map that needs no rewrite. The
// walk therefore reports whether it changed anything, and an already-native
// subtree is returned by identity, allocating nothing. Before RP-3 the whole
// JSON tree was rebuilt here on every parse.
pub fn flatten_node(n Node) Node {
	nn, _ := flatten_walk(n)
	return nn
}

// flatten_walk returns the rewritten node and whether it differs from `n`.
fn flatten_walk(n Node) (Node, bool) {
	match n.nkind {
		.map_node {
			// a shaped map is read in place (cx-private#1925): its keys are
			// plain (no declared entry), only its values can change
			sh := n.map_shape_or_nil()
			if !isnil(sh) {
				vals, changed := flatten_walk_items(n.map_shaped_vals())
				if !changed {
					return n, false
				}
				return mk_shaped_map(sh, vals), true
			}
			m := n.map_node()
			mut changed := false
			mut entries := []MapEntry{}
			for i, e in m.entries() {
				nv, sub := flatten_walk(e.value)
				if sub && !changed {
					entries = m.entries()[..i].clone()
					changed = true
				}
				if changed {
					entries << MapEntry{
						key_type:  e.key_type
						key_value: e.key_value
						// a declared entry keeps its placeholder
						value:     if e.is_decl() { e.value } else { nv }
					}
				}
			}
			if !changed {
				return n, false
			}
			return mk_map(entries), true
		}
		.array_node {
			items, changed := flatten_walk_items(n.array_node().items)
			if !changed {
				return n, false
			}
			return mk_array_node(ArrayNode{ items: items }), true
		}
		.sequence_node {
			items, changed := flatten_walk_items(n.sequence_node().items)
			if !changed {
				return n, false
			}
			return mk_sequence_node(SequenceNode{ items: items }), true
		}
		.element {
			// The element arm always rebuilds: slot renaming, anonymous-carrier
			// splicing and marker lowering all reshape the item list, and the
			// pre-RP-3 behaviour is preserved verbatim.
			return flatten_element(n), true
		}
		else {
			return n, false
		}
	}
}

fn flatten_walk_items(items []Node) ([]Node, bool) {
	mut changed := false
	mut out := []Node{}
	for i, it in items {
		ni, sub := flatten_walk(it)
		if sub && !changed {
			out = items[..i].clone()
			changed = true
		}
		if changed {
			out << ni
		}
	}
	if !changed {
		return items, false
	}
	return out, true
}

fn flatten_element(n Node) Node {
	if n.is_element() {
		e := n.element()
		// #1114: the evaluator's anonymous carrier (name == '') IS a sequence
		// — eval.v treats '' ≡ marker_seq_name throughout, and a [?for]
		// comprehension result arrives here as exactly that carrier. Without
		// this arm it fell through as an element named '', leaking marker
		// children into the emitters (`{"":{"__cx_map__":…}}`, `<>…</>`).
		if e.name == marker_seq_name || e.name == '' {
			return mk_sequence_node(SequenceNode{
				items: e.items.map(flatten_node(it))
			})
		}
		if e.name == marker_arr_name {
			return mk_array_node(ArrayNode{
				items: e.items.map(flatten_node(it))
			})
		}
		if e.name == marker_map_name {
			return map_marker_to_node(e)
		}
		return mk_element(flatten_slots(e))
	}
	return n
}

// flatten_slots returns an Element-equivalent whose labelled-slot child
// elements (name prefixed with `__cx_slot:LABEL`) are renamed to the label so
// downstream emitters don't leak the synthetic prefix into the wire form.
// Other children pass through unchanged (recursively flattened).
pub fn flatten_slots(e Element) Element {
	mut new_items := []Node{cap: e.items.len}
	for it in e.items {
		if it.is_element() && it.element_head().name.starts_with(marker_slot_prefix) {
			ie := it.element()
			label := ie.name[marker_slot_prefix.len..]
			// Route the renamed slot back through flatten_node so marker
			// children inside the slot body normalize too.
			new_items << flatten_node(mk_element(Element{
				name:  label
				attrs: ie.attrs
				items: ie.items
			}))
		} else if it.is_element() && it.element_head().name == '' {
			// #1114: the anonymous carrier IN ELEMENT CONTENT splices — a
			// `[?for]` body's items emit into their container directly
			// (`[ul [?for … [yield [li …]]]]` yields `<li>` children, not a
			// wrapper). This is distinct from a sequence VALUE (`__cx_seq__`
			// or a literal `(…)`), which stays a nested SequenceNode. The
			// xml emitter used to receive the carrier verbatim and print
			// empty-name `<>…</>` tags around it.
			for sub in it.element().items {
				new_items << flatten_node(sub)
			}
		} else {
			// Recurse (#392): a collection marker nested under a plain
			// element — `[tags ["web", "api"]]` puts a `__cx_arr__` child
			// under `tags` — must normalize to its cx-native node here,
			// or the marker leaks verbatim into the document the XML/YAML
			// emitters consume (`<__cx_arr__>webapi</__cx_arr__>`).
			new_items << flatten_node(it)
		}
	}
	return Element{
		name:  e.name
		attrs: e.attrs
		items: new_items
		meta:  e.meta
		table: e.table
	}
}

// map_marker_to_node converts a `__cx_map__` element (entries are child
// elements whose name is the key and whose body is the value) into a
// cx-native MapNode. Keys are string-typed unless the entry CARRIES a stamped
// kind (#777).
pub fn map_marker_to_node(e Element) Node {
	mut entries := []MapEntry{cap: e.items.len}
	for it in e.items {
		if it.is_element() {
			ie := it.element()
			// RULED: MSS-4 (#917): a declaration-only envelope entry carries
			// its kind on meta.decl_kind — value ABSENT, never the guard item.
			if ie.meta != unsafe { nil } {
				if dk := ie.meta.decl_kind {
					entries << MapEntry{
						key_type:  .string_type
						key_value: sv_of(ie.name)
						value:     mk_decl_value(dk)
					}
					continue
				}
			}
			val := if ie.items.len == 1 {
				flatten_node(ie.items[0])
			} else if ie.items.len == 0 {
				mk_null()
			} else {
				// Multi-item map values render as a sequence so the
				// emitters render a well-formed nested value.
				mk_sequence_node(SequenceNode{
					items: ie.items.map(flatten_node(it))
				})
			}
			// #918: a STAMPED key kind (#777 — meta carries it when the kind
			// does not follow from the image, and always on an ascribed key)
			// survives the lowering; the old hard-coded .string_type
			// string-degraded {1.10::decimal: x} in every lane fed by this
			// normalizer. STAMPED ONLY, deliberately: this normalizer also
			// lowers JSON-imported envelopes whose keys are strings BY
			// DEFINITION and whose cx:key-type sidecar is consumed AFTER
			// this pass — an image-autotype fallback here re-typed 'true'/
			// '1' string keys and broke the #475 sidecar consumption.
			mut kt := ScalarType.string_type
			mut kv := sv_of(ie.name)
			if kind := map_entry_key_kind(ie) {
				if kind != 'string' {
					sn := coerce_scalar_public(kind, ie.name)
					kt = sn.data_type
					kv = sn.value
				}
			}
			entries << MapEntry{
				key_type:  kt
				key_value: kv
				value:     val
			}
		}
	}
	return mk_map_node(MapNode{ es: entries })
}
