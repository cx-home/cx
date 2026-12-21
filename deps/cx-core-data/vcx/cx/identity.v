module cx

// identity.v — ID/IDREF resolution.
//
// Walks a parsed Document and:
//   1. Collects all elements declaring `#id` into the document-scope
//      ID table. Duplicate declarations are an error reporting both
//      source IDs (the second occurrence triggers the error since
//      the first was registered when seen).
//   2. Validates every attribute marked `is_ref=true` against the
//      table, surfacing a parse error for unresolved references.
//
// v0 limitations (documented; tracked in ROADMAP):
//   - Document scope only. The `[?cx include=other.cx]` directive
// does NOT yet merge ID spaces across files (second
//     paragraph). Cross-include references are out of scope until
//     the include-resolution work lands.
//   - No XML round-trip mapping yet. `xs:ID` / `xs:IDREF` import +
// export deferred to a follow-up phase (first bullet).
// No canonical-form ID renaming yet.
// `[ref @id]` body-position node form (second bullet)
//     is not yet recognized; only attribute-value `@id` references.
//   - C ABI surface (cx_resolve_ref / cx_node_id / cx_id_lookup) and
//     9-binding rollout are deferred. Public V API (resolve_id /
//     elements_by_id) is the v0 surface.

// resolve_ids walks the document, builds the ID table, and validates
// every reference attribute against it. Idempotent for documents
// without ID conflicts; calling twice is safe. Errors:
//   - duplicate-ID: a `#name` appearing on two different elements.
//   - unresolved-reference: an `@name` whose target ID was not
//     declared anywhere in the document.
pub fn resolve_ids(doc Document) ! {
	// cx-platform-store#59: a document that declares no ID and makes no reference has nothing to
	// resolve — the table and the two walks are skipped (a parse of the write-1 document spent 1,512
	// bytes here, parse_alloc_test.v)
	if !nodes_name_ids(doc.elements) && !nodes_name_ids(doc.prolog) {
		return
	}
	mut id_table := map[string]bool{}
	collect_ids(doc.elements, mut id_table)!
	collect_ids(doc.prolog, mut id_table)!
	validate_refs(doc.elements, id_table)!
	validate_refs(doc.prolog, id_table)!
}

// nodes_name_ids reports whether an element among `nodes` or below declares an ID (`#name`), carries
// a reference attribute (`@name`) or is a `[ref @name]` — what collect_ids and validate_refs read.
// IDs and body references live in an element's metadata, so an element with none is passed over.
fn nodes_name_ids(nodes []Node) bool {
	for n in nodes {
		if !n.is_element() {
			continue
		}
		e := n.element()
		if !isnil(e.meta) && (e.meta.id != none || e.meta.body_ref != none) {
			return true
		}
		for a in e.attrs {
			if a.is_ref {
				return true
			}
		}
		if nodes_name_ids(e.items) {
			return true
		}
	}
	return false
}

fn collect_ids(nodes []Node, mut id_table map[string]bool) ! {
	for n in nodes {
		if n.is_element() {
			e := n.element()
			if id := e.id() {
				if id in id_table {
					return error("duplicate ID '#${id}' — declared on more than one element in the document (cx-err:CXER0208)")
				}
				id_table[id] = true
			}
			collect_ids(e.items, mut id_table)!
		}
	}
}

fn validate_refs(nodes []Node, id_table map[string]bool) ! {
	for n in nodes {
		if n.is_element() {
			e := n.element()
			for a in e.attrs {
				if a.is_ref {
					ref_id := scalar_value_str(a.value)
					if ref_id !in id_table {
						return error("unresolved reference '@${ref_id}' on attribute '${a.name}' — no '#${ref_id}' declared in the document")
					}
				}
			}
			if br := e.body_ref() {
				if br !in id_table {
					return error("unresolved reference '[ref @${br}]' — no '#${br}' declared in the document")
				}
			}
			validate_refs(e.items, id_table)!
		}
	}
}

// resolve_id returns the Element declaring `#id`, or none if no such
// declaration exists in the document. Walks the tree on each call;
// callers that need repeated lookups should cache via a local map
// built from elements_by_id().
pub fn (d Document) resolve_id(id string) ?Element {
	return find_element_by_id(d.elements, id) or {
		find_element_by_id(d.prolog, id) or { return none }
	}
}

// resolve_body_ref returns the Element targeted by `e.body_ref` in
// this document, or none when body_ref is unset or the target ID is
// undeclared.
pub fn (d Document) resolve_body_ref(e Element) ?Element {
	if br := e.body_ref() {
		return d.resolve_id(br)
	}
	return none
}

fn find_element_by_id(nodes []Node, id string) ?Element {
	for n in nodes {
		if n.is_element() {
			e := n.element()
			if eid := e.id() {
				if eid == id {
					return *e
				}
			}
			if found := find_element_by_id(e.items, id) {
				return found
			}
		}
	}
	return none
}

// elements_by_id returns a map from id-string to the Element
// declaring it. Built once for the whole document; useful for
// repeated reference resolution.
pub fn (d Document) elements_by_id() map[string]Element {
	mut out := map[string]Element{}
	collect_elements_by_id(d.elements, mut out)
	collect_elements_by_id(d.prolog, mut out)
	return out
}

fn collect_elements_by_id(nodes []Node, mut out map[string]Element) {
	for n in nodes {
		if n.is_element() {
			e := n.element()
			if eid := e.id() {
				out[eid] = *e
			}
			collect_elements_by_id(e.items, mut out)
		}
	}
}

// canonicalize_ids rewrites every `#id` declaration to a deterministic
// `id-N` name in document order, and rewrites every `is_ref` attribute
// value to track the renamed declaration. Per: two
// documents that differ only in ID *spelling* produce byte-identical
// strict-canonical output (and therefore hash to the same value).
//
// Numbering: declarations are visited depth-first in source order;
// the Nth declaration becomes `id-N` (1-indexed). Reference values
// pointing at undeclared IDs are left unchanged (the parse-time
// resolve_ids pass would already have errored on them; surfacing
// here is defensive).
//
// Idempotent: running on input whose ids already match the
// `id-1`, `id-2`, ... document-order pattern produces the same
// output. Run from cx_text_canonical (strict canonical) only;
// lossless cx fmt preserves source spellings per
// spec/03-approved/core/canonical.md §2.7b.
pub fn canonicalize_ids(mut doc Document) {
	mut rename := map[string]string{}
	collect_id_renames(doc.prolog, mut rename)
	collect_id_renames(doc.elements, mut rename)
	if rename.len == 0 {
		return
	}
	apply_id_renames(mut doc.prolog, rename)
	apply_id_renames(mut doc.elements, rename)
}

fn collect_id_renames(nodes []Node, mut rename map[string]string) {
	for n in nodes {
		if n.is_element() {
			e := n.element()
			if eid := e.id() {
				if eid !in rename {
					rename[eid] = 'id-${rename.len + 1}'
				}
			}
			collect_id_renames(e.items, mut rename)
		}
	}
}

fn apply_id_renames(mut nodes []Node, rename map[string]string) {
	for i := 0; i < nodes.len; i++ {
		n := nodes[i]
		if n.is_element() {
			// The accessor ALIASES where `mut n is Element` smart-cast a
			// copy, so take the copy explicitly before mutating it.
			mut e := n.element_mut()
			rename_element_ids(mut e, rename)
			nodes[i] = n
		}
	}
}

fn rename_element_ids(mut e Element, rename map[string]string) {
	if eid := e.id() {
		if new_name := rename[eid] {
			e.set_id(new_name)
		}
	}
	if br := e.body_ref() {
		if new_name := rename[br] {
			e.set_body_ref(new_name)
		}
	}
	for j := 0; j < e.attrs.len; j++ {
		if e.attrs[j].is_ref {
			ref_id := scalar_value_str(e.attrs[j].value)
			if new_name := rename[ref_id] {
				e.attrs[j].value = sv_of(new_name)
			}
		}
	}
	for j := 0; j < e.items.len; j++ {
		item := e.items[j]
		if item.is_element() {
			mut ie := item.element_mut()
			rename_element_ids(mut ie, rename)
			e.items[j] = item
		}
	}
}
