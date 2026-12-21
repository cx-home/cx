module code

import cx

// stdlib_saml_c14n.v — Exclusive XML Canonicalization 1.0 over the reader's
// element tree (spec/03-approved/stdlib/saml.md §5; RULED: S-4 —
// ledger/rulings_2026_08_29_saml_sp_1091.md, #1091).
//
// Exclusive C14N (http://www.w3.org/2001/10/xml-exc-c14n#), the
// non-WithComments variant, with the enveloped-signature transform folded
// in as "skip this one Signature element". Nothing else: inclusive C14N,
// XPath and XSLT transforms are refused upstream (CXER5404), never
// approximated here.
//
// The rules, from the recommendation, in the order they are applied to
// each element:
//   1. the in-scope namespace set is the parent's plus this element's own
//      xmlns declarations (xmlns="" sets the default to none);
//   2. a namespace is RENDERED on this element iff its prefix is visibly
//      utilized (the element's own prefix, or an attribute's prefix) — or
//      named in the InclusiveNamespaces PrefixList — AND the nearest
//      output ancestor did not already render the same binding;
//   3. rendered namespaces first, sorted by prefix (default first), then
//      attributes sorted by (namespace URI, local name), no-namespace
//      attributes first;
//   4. empty elements as a start/end pair; text with & < > CR escaped;
//      attribute values with & < " TAB LF CR escaped; comments omitted;
//      processing instructions retained.
//
// Every vector in conformance/stdlib/saml.cxd §5 is pinned against
// libxml2's canonicalizer, not against this file.

struct SamlC14n {
	prefix_list []string // inclusive-handled prefixes ('' = the default namespace)
	exclude     voidptr  // the ds:Signature element to drop (enveloped-signature), or nil
}

struct SamlNsDecl {
	prefix string
	uri    string
}

struct SamlAttrOut {
	ns    string
	local string
	qname string
	value string
}

// saml_c14n_document canonicalizes the whole document: processing
// instructions before the document element are each followed by a
// newline, those after it each preceded by one; comments are omitted.
fn saml_c14n_document(doc &SamlXmlDoc, prefix_list []string) string {
	c := SamlC14n{
		prefix_list: prefix_list
	}
	mut out := []u8{}
	for n in doc.before {
		if n.is_pi_node() {
			saml_c14n_pi(mut out, n)
			out << `\n`
		}
	}
	if doc.root.is_element() {
		c.element(mut out, doc.root.element(), map[string]string{}, map[string]string{})
	}
	for n in doc.after {
		if n.is_pi_node() {
			out << `\n`
			saml_c14n_pi(mut out, n)
		}
	}
	return out.bytestr()
}

// saml_c14n_subtree canonicalizes one element in its document context: the
// namespaces in scope at `target` are exactly those an XML processor would
// report there (inherited from every ancestor), and nothing is treated as
// already rendered — the subtree is the whole output.
fn saml_c14n_subtree(doc &SamlXmlDoc, target &cx.Element, prefix_list []string, exclude voidptr) ?string {
	parent_scope := saml_scope_above(doc.root, voidptr(target), map[string]string{}) or { return none }
	c := SamlC14n{
		prefix_list: prefix_list
		exclude:     exclude
	}
	mut out := []u8{}
	c.element(mut out, target, parent_scope, map[string]string{})
	return out.bytestr()
}

// saml_scope_above walks from `n` looking for the element at `target` and
// returns the namespace scope in force just ABOVE it (its parent's).
fn saml_scope_above(n cx.Node, target voidptr, inherited map[string]string) ?map[string]string {
	if !n.is_element() {
		return none
	}
	el := n.element()
	if voidptr(el) == target {
		return inherited
	}
	scope := saml_scope_with(el, inherited)
	for it in el.items {
		if it.is_element() {
			if found := saml_scope_above(it, target, scope) {
				return found
			}
		}
	}
	return none
}

// saml_scope_with — the parent's scope plus this element's declarations.
fn saml_scope_with(el &cx.Element, parent map[string]string) map[string]string {
	mut scope := parent.clone()
	for a in el.attrs {
		if a.name == 'xmlns' {
			scope[''] = cx.scalar_value_str_public(a.value)
		} else if a.name.starts_with('xmlns:') {
			scope[a.name[6..]] = cx.scalar_value_str_public(a.value)
		}
	}
	return scope
}

fn (c &SamlC14n) element(mut out []u8, el &cx.Element, parent_scope map[string]string, rendered map[string]string) {
	scope := saml_scope_with(el, parent_scope)
	epfx, _ := saml_split_qname(el.name)
	// ── visibly utilized prefixes ──
	mut utilized := map[string]bool{}
	if epfx != 'xml' {
		utilized[epfx] = true
	}
	mut attrs_out := []SamlAttrOut{}
	for a in el.attrs {
		if a.name == 'xmlns' || a.name.starts_with('xmlns:') {
			continue
		}
		apfx, alocal := saml_split_qname(a.name)
		mut ans := ''
		if apfx == 'xml' {
			ans = saml_xml_ns_uri
		} else if apfx != '' {
			ans = scope[apfx] or { '' }
			utilized[apfx] = true
		}
		attrs_out << SamlAttrOut{
			ns:    ans
			local: alocal
			qname: a.name
			value: cx.scalar_value_str_public(a.value)
		}
	}
	// ── namespaces to render ──
	mut decls := []SamlNsDecl{}
	mut rendered_here := rendered.clone()
	mut candidates := utilized.keys()
	for p in c.prefix_list {
		if p in scope && !(p in utilized) {
			candidates << p
		}
	}
	for p in candidates {
		uri := scope[p] or { '' }
		already := rendered[p] or { '' }
		if uri == already {
			continue
		}
		decls << SamlNsDecl{
			prefix: p
			uri:    uri
		}
		rendered_here[p] = uri
	}
	decls.sort(a.prefix < b.prefix)
	attrs_out.sort_with_compare(fn (a &SamlAttrOut, b &SamlAttrOut) int {
		if a.ns != b.ns {
			return if a.ns < b.ns { -1 } else { 1 }
		}
		if a.local != b.local {
			return if a.local < b.local { -1 } else { 1 }
		}
		return 0
	})
	// ── start tag ──
	out << `<`
	out << el.name.bytes()
	for d in decls {
		out << ` `
		if d.prefix == '' {
			out << 'xmlns="'.bytes()
		} else {
			out << 'xmlns:'.bytes()
			out << d.prefix.bytes()
			out << '="'.bytes()
		}
		saml_c14n_attr_value(mut out, d.uri)
		out << `"`
	}
	for a in attrs_out {
		out << ` `
		out << a.qname.bytes()
		out << '="'.bytes()
		saml_c14n_attr_value(mut out, a.value)
		out << `"`
	}
	out << `>`
	// ── content ──
	for it in el.items {
		if it.is_text_node() {
			saml_c14n_text(mut out, it.text_node().value)
		} else if it.is_element() {
			if !isnil(c.exclude) && voidptr(it.element()) == c.exclude {
				continue // the enveloped-signature transform
			}
			c.element(mut out, it.element(), scope, rendered_here)
		} else if it.is_pi_node() {
			saml_c14n_pi(mut out, it)
		}
		// comments: omitted
	}
	out << '</'.bytes()
	out << el.name.bytes()
	out << `>`
}

fn saml_c14n_pi(mut out []u8, n cx.Node) {
	pi := n.pi_node()
	out << '<?'.bytes()
	out << pi.target.bytes()
	if d := pi.data {
		out << ` `
		out << d.bytes()
	}
	out << '?>'.bytes()
}

fn saml_c14n_text(mut out []u8, s string) {
	for b in s.bytes() {
		match b {
			`&` { out << '&amp;'.bytes() }
			`<` { out << '&lt;'.bytes() }
			`>` { out << '&gt;'.bytes() }
			`\r` { out << '&#xD;'.bytes() }
			else { out << b }
		}
	}
}

fn saml_c14n_attr_value(mut out []u8, s string) {
	for b in s.bytes() {
		match b {
			`&` { out << '&amp;'.bytes() }
			`<` { out << '&lt;'.bytes() }
			`"` { out << '&quot;'.bytes() }
			`\t` { out << '&#x9;'.bytes() }
			`\n` { out << '&#xA;'.bytes() }
			`\r` { out << '&#xD;'.bytes() }
			else { out << b }
		}
	}
}

// saml_self_contained rebuilds `target` with the namespace declarations
// exclusive C14N would render in it materialized as `xmlns` attributes — at
// the apex and on every descendant that needs one — so the value `verify`
// hands back stands on its own: the same bindings the digested octets
// carry, and a CXPath step like `//saml:Attribute` resolves against it
// without the Response it was cut from. Declarations already authored on an
// element are kept; only the missing ones are added, first, in C14N order.
fn saml_self_contained(doc &SamlXmlDoc, target cx.Node) cx.Node {
	parent_scope := saml_scope_above(doc.root, voidptr(target.element()), map[string]string{}) or {
		return target
	}
	return saml_materialize(target.element(), parent_scope, map[string]string{})
}

fn saml_materialize(el &cx.Element, parent_scope map[string]string, rendered map[string]string) cx.Node {
	scope := saml_scope_with(el, parent_scope)
	epfx, _ := saml_split_qname(el.name)
	mut utilized := map[string]bool{}
	if epfx != 'xml' {
		utilized[epfx] = true
	}
	mut declared_here := map[string]bool{}
	for a in el.attrs {
		if a.name == 'xmlns' {
			declared_here[''] = true
			continue
		}
		if a.name.starts_with('xmlns:') {
			declared_here[a.name[6..]] = true
			continue
		}
		apfx, _ := saml_split_qname(a.name)
		if apfx != '' && apfx != 'xml' {
			utilized[apfx] = true
		}
	}
	mut rendered_here := rendered.clone()
	mut added := []SamlNsDecl{}
	for p in utilized.keys() {
		uri := scope[p] or { '' }
		already := rendered[p] or { '' }
		if uri == already {
			continue
		}
		rendered_here[p] = uri
		if !(p in declared_here) {
			added << SamlNsDecl{
				prefix: p
				uri:    uri
			}
		}
	}
	// declarations the element authored itself count as rendered too
	for p, _ in declared_here {
		rendered_here[p] = scope[p] or { '' }
	}
	added.sort(a.prefix < b.prefix)
	mut attrs := []cx.Attribute{cap: el.attrs.len + added.len}
	for d in added {
		name := if d.prefix == '' { 'xmlns' } else { 'xmlns:' + d.prefix }
		attrs << cx.new_attribute(name, cx.sv_of(d.uri), cx.AttributeMeta{})
	}
	attrs << el.attrs
	mut items := []cx.Node{cap: el.items.len}
	for it in el.items {
		if it.is_element() {
			items << saml_materialize(it.element(), scope, rendered_here)
		} else {
			items << it
		}
	}
	mut out := cx.Element{
		name:  el.name
		attrs: attrs
		items: items
	}
	if epfx != '' {
		out.set_local(saml_el_local(el))
	}
	if u := el.ns_uri() {
		out.set_ns_uri(u)
	}
	return cx.mk_element(out)
}

// saml_prefix_list parses an InclusiveNamespaces PrefixList: whitespace-
// separated prefixes, `#default` naming the default namespace.
fn saml_prefix_list(s string) []string {
	mut out := []string{}
	for tok in s.split_any(' \t\n\r') {
		if tok == '' {
			continue
		}
		out << if tok == '#default' { '' } else { tok }
	}
	return out
}
