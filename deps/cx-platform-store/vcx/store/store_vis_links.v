module store

import cx

// store_vis_links.v — in-class hash links (store.md §6.7 slice 2,
// cx-private#1939; #801: "each class is a closed, internally consistent hash
// world — true hashes below their class would leak existence").
//
// A class view rewrites every content address of a stored document that the
// projection carries (an attribute value or a scalar/text item) to THAT
// document's class address: its own class view's hash, links rewritten in
// turn. Content addressing makes the link graph acyclic (a document's hash
// covers the addresses it names, so it was written after them). The true →
// class mapping is derived state (vis_links), keyed by class and true hash:
// rebuildable at any time from the documents and never authority. An
// address of something that is not a stored structured document (a blob,
// an absent hash) is left as it is: it has no class view to differ from.

const vis_link_depth_cap = 512

// vis_project_store is project(doc, class) over a store: the class view of
// `root` with its hash links rewritten in-class. It answers the view, the
// count of concealed elements (markers) and whether the view differs from
// the document (concealment or a rewritten link).
fn vis_project_store(ms &MemStore, cls &VisClass, root cx.Node) (cx.Node, int, bool) {
	p, hidden := vis_project_doc(&ms.vis, cls, root)
	q, rewrote := vis_link_rewrite(ms, cls, p, 0)
	return q, hidden, hidden > 0 || rewrote > 0
}

// vis_is_address answers whether `s` has the shape of a content address.
fn vis_is_address(s string) bool {
	if !s.starts_with('sha2-256:') || s.len != 9 + 64 {
		return false
	}
	for i in 9 .. s.len {
		if !s[i].is_hex_digit() {
			return false
		}
	}
	return true
}

// vis_link_rewrite rewrites the stored-document addresses inside `n`.
fn vis_link_rewrite(ms &MemStore, cls &VisClass, n cx.Node, depth int) (cx.Node, int) {
	if n.is_scalar_node() {
		s := cx.scalar_value_str_public(n.scalar_node().value)
		if vis_is_address(s) {
			a := vis_class_address(ms, cls, s, depth)
			if a != s {
				return store_str(a), 1
			}
		}
		return n, 0
	}
	if n.is_text_node() {
		s := n.text_node().value.trim_space()
		if vis_is_address(s) {
			a := vis_class_address(ms, cls, s, depth)
			if a != s {
				return store_str(a), 1
			}
		}
		return n, 0
	}
	if !n.is_element() {
		return n, 0
	}
	e := n.element()
	mut n_rew := 0
	mut attrs := []cx.Attribute{}
	for a in e.attrs {
		s := cx.scalar_value_str_public(a.value)
		if vis_is_address(s) {
			ca := vis_class_address(ms, cls, s, depth)
			if ca != s {
				attrs << cx.Attribute{
					...a
					value: cx.sv_of(ca)
				}
				n_rew++
				continue
			}
		}
		attrs << a
	}
	mut items := []cx.Node{cap: e.items.len}
	for it in e.items {
		q, r := vis_link_rewrite(ms, cls, it, depth)
		n_rew += r
		items << q
	}
	if n_rew == 0 {
		return n, 0
	}
	return cx.mk_element(cx.Element{
		...e
		attrs: attrs
		items: items
	}), n_rew
}

// vis_class_address answers the class address of the stored document `h`
// (memoized in vis_links). Past the depth cap — a chain no real corpus
// builds — it answers the address of nothing rather than the true hash.
fn vis_class_address(ms &MemStore, cls &VisClass, h string, depth int) string {
	key := cls.name + '|' + h
	if a := ms.vis_links[key] {
		return a
	}
	if depth >= vis_link_depth_cap {
		return 'sha2-256:' + '0'.repeat(64)
	}
	if !store_doc_present(ms, h) || store_root_is_blob(ms, h) || h in ms.erased {
		return h
	}
	text := store_doc_text(ms, h) or { return h }
	doc := store_decode_doc(text)
	p, hidden := vis_project_doc(&ms.vis, cls, doc)
	q, rewrote := vis_link_rewrite(ms, cls, p, depth + 1)
	mut a := h
	if hidden > 0 || rewrote > 0 {
		a = cx.cx_node_hash(q) or { 'sha2-256:' + '0'.repeat(64) }
	}
	mut mm := unsafe { ms }
	mm.vis_links[key] = a
	if a != h {
		mm.vis_derived[a] = h + '@' + cls.name
	}
	return a
}
