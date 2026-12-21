module cx

// doc_own makes a cx.parse_view tree own its strings: every string of `d` that is a view of the
// source the Document holds is replaced, where it sits, by its own terminated copy, and the
// Document lets go of the source (https://github.com/cx-home/cx-core-code/issues/422 S2b, JUDGE-422 (1)
// https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7693185938). The tree's structs are
// not rebuilt: an element's attribute value is re-written in its attribute, an inline node (a text,
// a scalar) in its slot. After it every value may be kept past the call or handed to C as cx.parse's
// may; the tree reads the same (emit_cx, cx_node_hash). Its cost is the copies of the views: 0.81x the
// canonical bytes of the 12,000-child index of cx-platform-store#174 (bar 1.0x). A tree that holds
// no source — cx.parse's, or one doc_own already owned — is left alone, with nothing allocated.
//
// For a caller that is handed a view tree (cx_text_hash_doc) and keeps or passes on what it reads:
// cx-platform-store's get-alias-doc owns the tree before it answers it.
pub fn doc_own(mut d Document) {
	if d.view_src.len == 0 {
		return
	}
	o := DocOwner{
		lo: u64(voidptr(d.view_src.str))
		hi: u64(voidptr(d.view_src.str)) + u64(d.view_src.len)
	}
	o.items(mut d.prolog)
	if dt := d.doctype {
		mut t := dt
		o.doctype(mut t)
		d.doctype = t
	}
	o.items(mut d.elements)
	d.view_src = ''
}

// DocOwner is the source's address range [lo, hi) a view points into
struct DocOwner {
	lo u64
	hi u64
}

@[inline]
fn (o DocOwner) inside(s string) bool {
	if s.len == 0 {
		return false
	}
	a := u64(voidptr(s.str))
	return a >= o.lo && a < o.hi
}

@[inline]
fn (o DocOwner) own(s string) string {
	return if o.inside(s) { s.clone() } else { s }
}

fn (o DocOwner) opt(s ?string) ?string {
	if v := s {
		if o.inside(v) {
			return v.clone()
		}
	}
	return s
}

// sv: a string-payload scalar (not a bigint's limbs, a decimal's fixed point or bytes held as parts)
fn (o DocOwner) sv_inside(v ScalarValue) bool {
	return v.vkind == .string_kind && !v.big && !v.dec && !v.parts && o.inside(unsafe { v.u.s })
}

fn (o DocOwner) sv(v ScalarValue) ScalarValue {
	if o.sv_inside(v) {
		return ScalarValue{
			...v
			u: ScalarPayload{
				s: unsafe { v.u.s }.clone()
			}
		}
	}
	return v
}

fn (o DocOwner) attrs(mut a []Attribute) {
	for i in 0 .. a.len {
		a[i].name = o.own(a[i].name)
		a[i].value = o.sv(a[i].value)
	}
}

fn (o DocOwner) items(mut a []Node) {
	for i in 0 .. a.len {
		a[i] = o.node(a[i])
	}
}

fn (o DocOwner) meta(mut m ElementMeta) {
	m.anchor = o.opt(m.anchor)
	m.merge = o.opt(m.merge)
	m.data_type = o.opt(m.data_type)
	m.key_kind = o.opt(m.key_kind)
	m.decl_kind = o.opt(m.decl_kind)
	m.id = o.opt(m.id)
	m.body_ref = o.opt(m.body_ref)
	m.lang_resolved = o.opt(m.lang_resolved)
	m.local = o.own(m.local)
	m.ns_uri = o.opt(m.ns_uri)
}

fn (o DocOwner) doctype(mut t DoctypeDecl) {
	t.name = o.own(t.name)
	if x := t.external_id {
		t.external_id = ExternalID{
			public: o.opt(x.public)
			system: o.opt(x.system)
		}
	}
	o.items(mut t.int_subset)
}

// node answers `n` with each view in it copied: an inline node rebuilt in place of itself (its
// 24 bytes), a compound node written through
fn (o DocOwner) node(n Node) Node {
	match n.nkind {
		.text_node, .raw_text_node, .alias_node, .hole_node, .entity_ref_node, .pe_reference_node,
		.interpolation_node {
			s := unsafe { n.u.s }
			if o.inside(s) {
				return Node{
					...n
					u: NodePayload{
						s: s.clone()
					}
				}
			}
		}
		.scalar_node {
			if n.u_kind() == .string_kind
				&& n.flags & (node_flag_big | node_flag_dec | node_flag_parts) == 0 {
				s := unsafe { n.u.s }
				if o.inside(s) {
					return Node{
						...n
						u: NodePayload{
							s: s.clone()
						}
					}
				}
			}
		}
		.element {
			mut e := n.element_mut()
			e.name = o.own(e.name)
			o.attrs(mut e.attrs)
			o.items(mut e.items)
			if e.meta != unsafe { nil } {
				o.meta(mut e.meta)
			}
		}
		.comment_node {
			mut c := n.comment_node_mut()
			c.value = o.own(c.value)
		}
		.pi_node {
			mut p := n.pi_node_mut()
			p.target = o.own(p.target)
			p.data = o.opt(p.data)
		}
		.xml_decl_node {
			mut x := n.xml_decl_node_mut()
			x.version = o.own(x.version)
			x.encoding = o.opt(x.encoding)
			x.standalone = o.opt(x.standalone)
		}
		.cx_directive_node {
			mut c := n.cx_directive_node_mut()
			o.attrs(mut c.attrs)
			c.anchor = o.opt(c.anchor)
			o.items(mut c.items)
		}
		.eval_directive_node {
			mut ev := n.eval_directive_node_mut()
			ev.name = o.own(ev.name)
			o.attrs(mut ev.attrs)
			o.items(mut ev.items)
		}
		.block_content_node {
			mut b := n.block_content_node_mut()
			o.items(mut b.items)
		}
		.sequence_node {
			mut s := n.sequence_node_mut()
			o.items(mut s.items)
		}
		.array_node {
			mut a := n.array_node_mut()
			o.items(mut a.items)
		}
		.map_node {
			// a parsed map holds its entries in `es` (a shape-shared or grown map is a codec's)
			if n.flags & node_flag_shaped == 0 {
				mut m := n.map_node_mut()
				if m.es.len > 0 && m.es.data != unsafe { nil } {
					mut moved := false
					for i in 0 .. m.es.len {
						moved = moved || o.sv_inside(m.es[i].key_value)
						m.es[i].key_value = o.sv(m.es[i].key_value)
						m.es[i].value = o.node(m.es[i].value)
					}
					// a wide map's index is keyed by its keys' images: made again of the copies
					if moved && m.idx != unsafe { nil } {
						m.idx = map_build_indexes(m.es)
					}
				}
			}
		}
		.doctype_decl {
			mut t := n.doctype_decl_mut()
			o.doctype(mut t)
		}
		.entity_decl_node {
			mut e := n.entity_decl_node_mut()
			e.name = o.own(e.name)
			def := e.def
			if def is string {
				if o.inside(def) {
					e.def = EntityDef(def.clone())
				}
			}
		}
		else {}
	}
	return n
}
