module store

import code { mk_err }
import cx
import strings

// ── labeled visibility (cx-private#801, slice 1; store.md §6.7) ─────────────
//
// Field-level READ security as a PURE PROJECTION over a small declared class
// lattice — never per-query element filtering (which would make results
// principal-dependent and break plan-identity caching).
//
//   * A label rides the document as the attribute `cx:vis=<label>` on the
//     governed element; descendants inherit the nearest labeled ancestor; an
//     unlabeled root carries the store's BASE label (§6.7 (1a)).
//   * The lattice is store config — the open option `visibility` names the
//     classes, each with the labels it sees:
//         visibility="public=public staff=public+staff top=public+staff+secret"
//     The FIRST class is the bottom class (what an unbound principal gets),
//     exactly one class sees every declared label (the top class, the only
//     one that reads the journal in v1, VIS801 (a)), every class sees the base
//     label (`visibility-base`, default the bottom class's first label), and
//     the class count is HARD-CAPPED at vis_class_cap: beyond it the open
//     refuses rather than degrades (per-principal entitlements are per-tenant
//     stores + command authorization, not a bigger lattice).
//   * Fail-closed both ways: a write carrying an undeclared label refuses
//     (CXER1146); an unknown class refuses (CXER1148), never "sees nothing".
//   * project(doc, class) is pure: a concealed element becomes the bare marker
//     `[cx:redacted vis=<label>]` — it carries NOTHING derived from the
//     concealed content (§6.7 (2a)); unlabeled and visible subtrees project to
//     themselves, so a doc with nothing concealed keeps its own hash.

const vis_class_cap = 16
const vis_attr = 'cx:vis'
const vis_marker = 'cx:redacted'
const vis_err_undeclared = 'cx-err:CXER1146'
const vis_err_lattice = 'cx-err:CXER1147'
const vis_err_class = 'cx-err:CXER1148'

struct VisClass {
	name string
	sees map[string]bool
}

struct VisLattice {
mut:
	base    string
	classes []VisClass
	labels  map[string]bool // every declared label (the top class's set)
	top     string
	decl    string // the option text, as given (status / errors)
}

fn vis_name_ok(s string) bool {
	if s.len == 0 || s.len > 64 {
		return false
	}
	if !(s[0] >= `a` && s[0] <= `z`) {
		return false
	}
	for c in s {
		if !((c >= `a` && c <= `z`) || (c >= `0` && c <= `9`) || c == `-`) {
			return false
		}
	}
	return true
}

// vis_parse reads the `visibility` option (and `visibility-base`) into a
// validated lattice, or the reason it is refused.
fn vis_parse(decl string, base_opt string) !VisLattice {
	mut lat := VisLattice{
		decl: decl
	}
	mut seen := map[string]bool{}
	for tok in decl.fields() {
		eq := tok.index('=') or {
			return error('class `${tok}` is not `<class>=<label>+<label>…`')
		}
		name := tok[..eq]
		if !vis_name_ok(name) {
			return error('class name `${name}` is not [a-z][a-z0-9-]*')
		}
		if name in seen {
			return error('class `${name}` is declared twice')
		}
		seen[name] = true
		mut sees := map[string]bool{}
		for l in tok[eq + 1..].split('+') {
			if !vis_name_ok(l) {
				return error('class `${name}`: label `${l}` is not [a-z][a-z0-9-]*')
			}
			sees[l] = true
			lat.labels[l] = true
		}
		lat.classes << VisClass{
			name: name
			sees: sees
		}
	}
	if lat.classes.len == 0 {
		return error('no classes declared')
	}
	if lat.classes.len > vis_class_cap {
		return error('${lat.classes.len} classes declared; the lattice is capped at ${vis_class_cap} — beyond it, per-principal entitlements are per-tenant stores + command authorization (store.md §6.7)')
	}
	lat.base = if base_opt != '' {
		base_opt
	} else {
		lat.classes[0].sees.keys().sorted()[0]
	}
	if !vis_name_ok(lat.base) {
		return error('base label `${lat.base}` is not [a-z][a-z0-9-]*')
	}
	for c in lat.classes {
		if lat.base !in c.sees {
			return error('class `${c.name}` does not see the base label `${lat.base}` — an unlabeled document would be concealed whole from it')
		}
	}
	for c in lat.classes {
		if c.sees.len == lat.labels.len {
			if lat.top != '' {
				return error('classes `${lat.top}` and `${c.name}` both see every label — exactly one top class')
			}
			lat.top = c.name
		}
	}
	if lat.top == '' {
		return error('no class sees every declared label — the lattice needs one top class (it alone reads the journal, VIS801 (a))')
	}
	return lat
}

fn vis_class_of(lat &VisLattice, name string) ?VisClass {
	for c in lat.classes {
		if c.name == name {
			return c
		}
	}
	return none
}

fn vis_label_of(e cx.Element) ?string {
	for a in e.attrs {
		if a.name == vis_attr {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return none
}

// vis_undeclared answers the first label under `n` the lattice does not
// declare (the fail-closed write check), or none.
fn vis_undeclared(lat &VisLattice, n cx.Node) ?string {
	if !n.is_element() {
		return none
	}
	e := n.element()
	if l := vis_label_of(e) {
		if l !in lat.labels {
			return l
		}
	}
	for it in e.items {
		if bad := vis_undeclared(lat, it) {
			return bad
		}
	}
	return none
}

fn vis_marker_node(label string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  vis_marker
		attrs: [
			cx.Attribute{
				name:  'vis'
				value: cx.sv_of(label)
			},
		]
	})
}

// vis_project is project(doc, class): the class's view of `n` whose inherited
// label is `inherited`, and the count of concealed elements (markers).
fn vis_project(cls &VisClass, n cx.Node, inherited string) (cx.Node, int) {
	if !n.is_element() {
		return n, 0
	}
	e := n.element()
	label := vis_label_of(e) or { inherited }
	if label !in cls.sees {
		return vis_marker_node(label), 1
	}
	mut changed := false
	mut hidden := 0
	mut items := []cx.Node{cap: e.items.len}
	for it in e.items {
		p, h := vis_project(cls, it, label)
		if h > 0 {
			changed = true
			hidden += h
		}
		items << p
	}
	if !changed {
		return n, 0
	}
	return cx.mk_element(cx.Element{
		...e
		items: items
	}), hidden
}

// vis_project_doc projects a whole document root for `cls`.
fn vis_project_doc(lat &VisLattice, cls &VisClass, root cx.Node) (cx.Node, int) {
	return vis_project(cls, root, lat.base)
}

// vis_class_arg resolves a class name against the handle's lattice, or the
// typed refusal (no lattice declared / unknown class).
fn vis_class_arg(ms &MemStore, name string) !VisClass {
	if !ms.vis_on {
		return error('E_STORE_VIS_CLASS_UNKNOWN: class `${name}` asked of ${ms.url}, which declares no visibility lattice (open it with the `visibility` option, store.md §6.7)')
	}
	return vis_class_of(&ms.vis, name) or {
		mut names := strings.new_builder(64)
		for i, c in ms.vis.classes {
			if i > 0 {
				names.write_string(' ')
			}
			names.write_string(c.name)
		}
		return error('E_STORE_VIS_CLASS_UNKNOWN: class `${name}` is not declared — the lattice of ${ms.url} names: ${names.str()}')
	}
}

// vis_opt_class reads `class` from an opts map/element argument ('' = none).
fn vis_opt_class(opts cx.Node) string {
	if v := opts.map_get('class') {
		if v.is_scalar_node() {
			return cx.scalar_value_str_public(v.scalar_node().value)
		}
		if v.is_text_node() {
			return v.text_node().value
		}
	}
	if opts.is_element() {
		// the element form `[map class="staff"]` (the open-opts spelling)
		for a in opts.element().attrs {
			if a.name == 'class' {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return ''
}

// vis_split_key splits `<key>@<class>` (the class-corpus spelling of a doc
// key or a ref name, §6.7) into (key, class); class '' when there is none.
fn vis_split_key(key string) (string, string) {
	at := key.last_index('@') or { return key, '' }
	cls := key[at + 1..]
	if !vis_name_ok(cls) {
		return key, ''
	}
	return key[..at], cls
}

// vis_apply declares the lattice on an open handle (the open-opts seam).
fn vis_apply(handle cx.Node, decl string, base string) ?cx.Node {
	mut ms := store_for_guard(handle) or { return none }
	lat := vis_parse(decl, base) or {
		return mk_err(vis_err_lattice, 'E_STORE_VIS_LATTICE_INVALID: visibility: ${err.msg()}')
	}
	ms.vis = lat
	ms.vis_on = true
	return none
}

// vis_put_check is the fail-closed write check every document write runs.
fn vis_put_check(ms &MemStore, doc cx.Node) ?cx.Node {
	// The marker is the store's image, never authored (VIS801-2 = (a)): a
	// class view written back — into any store — refuses with the reservation's
	// own code, as the program reader refuses `[cx:redacted]` in code.
	if vis_has_marker(doc) {
		return mk_err('cx-err:E210', 'E_STORE_VIS_MARKER_AUTHORED: a document carrying `[${vis_marker}]` is a class view (store.md §6.7) — the marker is the serializer\'s image and is never written back; write the true document instead')
	}
	if !ms.vis_on {
		return none
	}
	if bad := vis_undeclared(&ms.vis, doc) {
		return mk_err(vis_err_undeclared, 'E_STORE_VIS_UNDECLARED: label `${bad}` is not declared by the lattice of ${ms.url} (declared: ${ms.vis.labels.keys().sorted().join(' ')}) — the write is refused, never stored unlabeled')
	}
	return none
}


// vis_leak answers a label the class cannot see that survives in its view of
// `n` outside a bare marker (verify's closure check), or none.
fn vis_leak(cls &VisClass, n cx.Node, inherited string) ?string {
	if !n.is_element() {
		return none
	}
	e := n.element()
	if e.name == vis_marker {
		if e.items.len > 0 {
			return vis_label_of(e) or { inherited }
		}
		return none
	}
	label := vis_label_of(e) or { inherited }
	if label !in cls.sees {
		return label
	}
	for it in e.items {
		if bad := vis_leak(cls, it, label) {
			return bad
		}
	}
	return none
}

fn vis_has_marker(n cx.Node) bool {
	if !n.is_element() {
		return false
	}
	e := n.element()
	if e.name == vis_marker {
		return true
	}
	for it in e.items {
		if vis_has_marker(it) {
			return true
		}
	}
	return false
}
