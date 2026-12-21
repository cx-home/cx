module code

import cx

// ── node accessors ───────────────────────────────────────────────────────────
//
// The four helpers every module above `cx` reaches for when it builds or reads
// a node by hand: two constructors that are sugar over `cx.Attribute` and
// `cx.mk_element` (a struct literal per call site is noise at the volume the
// platform modules construct elements), and two readers — an attribute's
// string image off an element, and a key's VALUE node out of either shape a
// map arrives in. They were born in `platform` as the xap module's private
// node helpers and every lower module (did, vc, xsp, the store's xsp profile,
// fabric) came to depend on them; that dependency was the whole of what those
// modules took from xap. They are Ring 1 because they are pure over `cx`
// values and touch nothing else, and they live here so that no module below
// xap imports xap for them (#1591 item 6).

// mk_attr is `cx.Attribute{name, value: sv_of(val)}` — an attribute whose
// value is the string given, spelled as one call.
pub fn mk_attr(name string, val string) cx.Attribute {
	return cx.Attribute{
		name:  name
		value: cx.sv_of(val)
	}
}

// mk_elem is `cx.mk_element(cx.Element{name, attrs, items})` from its three
// parts — the element constructor as a call rather than a struct literal.
pub fn mk_elem(name string, attrs []cx.Attribute, items []cx.Node) cx.Node {
	return cx.mk_element(cx.Element{
		name:  name
		attrs: attrs
		items: items
	})
}

// el_attr_str is the string image of the named attribute of an element, or
// the empty string when the element carries no such attribute — the same
// shape `smtp_el_attr_str` and `imap_el_attr_str` keep for their own modules.
pub fn el_attr_str(el cx.Element, name string) string {
	sv := el.attr_val(name) or { return '' }
	return cx.scalar_value_str_public(sv)
}

// map_get_node returns the value NODE for a key in a `{k: v}` map value (its
// MapEntry list), or in the unevaluated `[map …]` literal — the two shapes an
// options map reaches a builtin in, read by one function so a guard written
// over it cannot be bypassed by the shape the map arrived in.
pub fn map_get_node(m cx.Node, key string) ?cx.Node {
	if v := m.map_get(key) {
		return v
	}
	if m.is_element() {
		if m.element_head().name == 'map' {
			for it in m.element().items {
				if it.is_element() && it.element_head().name == key && it.element().items.len > 0 {
					return it.element().items[0]
				}
			}
		}
	}
	return none
}

// seq_element_leaves flattens a value to its ELEMENT leaves through any
// sequence, array, iterator or anonymous-wrapper nesting (maps are leaves too).
// It was born in xap as `xap_seq_items`, reading an `emits` value; the store's
// reconcile reads its `resolutions` option the same way, and a store may not
// import xap, so it moved down here with its body unchanged (RS-24, owner
// D34a). Its original notes follow.
//
// It flattens an `emits` value to its `[do …]` element patterns,
// recursing through any sequence/array nesting (the value arrives wrapped, e.g.
// an array whose item is the `([do …])` array). Elements are the leaves.
pub fn seq_element_leaves(n cx.Node) []cx.Node {
	if n.is_sequence_node() {
		mut out := []cx.Node{}
		for it in n.sequence_node().items {
			out << seq_element_leaves(it)
		}
		return out
	}
	if n.is_array_node() {
		mut out := []cx.Node{}
		for it in n.array_items() {
			out << seq_element_leaves(it)
		}
		return out
	}
	// #1220 item 1 (RULED: 1259 — a derived Sequence must not be the thing that
	// registers zero verbs). A `[?for]` comprehension is LAZY: it arrives here
	// as an iterator, not as a sequence, so before this arm every option built
	// by a comprehension — `emits: [?for …]`, and now every `[$xap:emits-of …]`
	// result that reaches the surface unforced — flattened to NOTHING and the
	// component registered with no vocabulary at all, silently. Materializing
	// it is what `xap_list_item_nodes` already does for a `[list …]` body
	// (stdlib_xap_serve_notd_wasm32_emcc.v:1377), and this is the same fact one
	// layer down.
	if n.is_iterator_node() {
		mut out := []cx.Node{}
		for it in iterate(n) {
			out << seq_element_leaves(it)
		}
		return out
	}
	if n.is_element() {
		// a `(…)` sequence rides a `__cx_seq__` marker element and an `[…]`
		// array literal a `__cx_arr__` marker — descend both; a real element
		// (e.g. `[do …]`) is a leaf.
		//
		// An EMPTY-NAME element is the anonymous wrapper a forced `[?for]`
		// yields (render prints it as `(…)`) — the other half of #1220 item 1,
		// and a leaf reading of it drops every item the comprehension produced.
		if n.element_head().name == '' || n.element_head().name == '__cx_seq__'
			|| n.element_head().name == '__cx_arr__' {
			mut out := []cx.Node{}
			for it in n.element().items {
				out << seq_element_leaves(it)
			}
			return out
		}
		return [n]
	}
	// RULED: RP-3 (#1206) — a MAP is a LEAF here, exactly as a real element
	// is. It used to reach the element branch above as a `__cx_map__`
	// envelope and fall through to `[n]`; a map value is not an element, so
	// without this arm every `({name: …, produces: …}, …)` item — the
	// `{derivers: …}` list, and every other sequence-of-records opt — was
	// silently DROPPED and run assembly refused CXER4875 for a deriver the
	// caller had in fact supplied.
	if n.is_map_node() {
		return [n]
	}
	return []cx.Node{}
}

// ── the XSP-AUTH message readers ─────────────────────────────────────────────
//
// xsp_auth_child / xsp_auth_attr_node / xsp_auth_child_text read one field of an
// XSP-AUTH message (M1–M4, an [attach], a [session]) attr-OR-child, so a message
// built fresh and the same message decoded off the wire read alike;
// xsp_m3_tenant is the tenant an M3 [attach] names. They were born in the
// xsp-auth natives and in fabric-serve (fs_m3_tenant); the store server,
// fabric, session and the xap host read those messages with them, and a store
// may import none of those modules, so they moved down here unchanged (RS-24,
// owner D34a). Pure over `cx` values.

pub fn xsp_auth_child(e cx.Element, name string) ?cx.Element {
	for it in e.items {
		if it.is_element() {
			if it.element_head().name == name {
				return *it.element()
			}
		}
	}
	return none
}

// Handshake scalar fields are read attr-OR-child: a message built fresh carries
// them as single-scalar child elements (`[nonce X]`); the SAME message decoded
// off the wire carries them as atomized attributes (`nonce=X`) because CX
// data-bin collapses single-scalar children to attributes canonically. Both
// shapes must read identically, or a decoded message would fail validation
// (identity-model §4.3 — the frame round-trip must not change meaning).
pub fn xsp_auth_attr_node(e cx.Element, name string) ?cx.Node {
	for a in e.attrs {
		if a.name == name {
			// The readers (arg_bytes/arg_string/vc_text_of) key off the
			// underlying ScalarValue, not the node's data_type tag — bytes
			// live as a string ScalarValue either way — so a plain node
			// carrying the attribute's value reads correctly for text, bytes,
			// and int fields alike.
			return cx.mk_scalar(.string_type, a.value)
		}
	}
	return none
}

pub fn xsp_auth_child_text(e cx.Element, name string) ?string {
	if n := xsp_auth_attr_node(e, name) {
		return vc_text_of(n)
	}
	c := xsp_auth_child(e, name) or { return none }
	if c.items.len == 0 {
		return none
	}
	return vc_text_of(c.items[0])
}

pub fn xsp_m3_tenant(m3 cx.Element) string {
	attach := xsp_auth_child(m3, 'attach') or { return '' }
	return xsp_auth_child_text(attach, 'tenant') or { '' }
}
