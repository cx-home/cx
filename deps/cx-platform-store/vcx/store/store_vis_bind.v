module store

import code { is_err_value, mk_err }
import cx

// store_vis_bind.v — labeled visibility through the service tier (store.md
// §6.7 slice 2, cx-private#1939; RULED: STREAM-1, VIS801 = (a)).
//
// A store-wire session binds its principal to ONE class of the mount's
// lattice at attach: the class its [xsp [grants [grant vis=…]]] row names, or
// the bottom class when no grant names one (fail-closed). Every read the
// session makes is served at that class (or a lower one it names); a class
// above the binding refuses CXER1149, and so does a read that has no class
// form — the journal (top-class only, VIS801 (a)) and the verbs whose class
// form is a later step of #1939. A top-class session takes today's path:
// the projection is the identity there.

const vis_err_binding = 'cx-err:CXER1149' // E_STORE_VIS_ABOVE_BINDING

// the journal's alias namespace (stdlib_journal.v jrn_entry_alias / jrn_head_alias)
const vis_journal_alias_prefix = 'cx-journal/'

// the read verbs a session bound below the top class is served at its class
// (list/iter/aliases name class-corpus addresses; refs, objects-have,
// objects-get and log are the class replication surface, #1939 S2-3b —
// store_vis_repl.v; `feed` has no class form yet)
const vis_class_verbs = ['get', 'query', 'list', 'iter', 'aliases', 'refs', 'objects-have',
	'objects-get', 'log']

// the verbs that never read document content, served unchanged at any class:
// writes go to the true corpus (§6.7), blobs carry no labels (an opaque
// document is its base label, which every class sees), and the
// session/admin verbs answer no document.
const vis_free_verbs = ['capabilities', 'session', 'mounts', 'status', 'gc', 'config-reload',
	'put', 'put-blob', 'get-blob', 'delete', 'erase', 'modify', 'refs-set', 'aliases-set',
	'objects-put', 'docs-put']

// vis_bind_class answers the class a session of `principal` on the mount
// `mount` binds to: '' when the mount declares no lattice (then no grant may
// name a class), else a class of the mount's lattice.
fn vis_bind_class(grants []XspGrant, principal string, mount cx.Node) !string {
	mut bound := ''
	for g in grants {
		matches := (g.did == '' && principal.starts_with('floor:'))
			|| (g.did != '' && g.did == principal)
		if !matches || g.vis == '' {
			continue
		}
		if bound != '' && bound != g.vis {
			return error('E_STORE_VIS_CLASS_UNKNOWN: principal "${principal}" is granted two classes (`${bound}`, `${g.vis}`) — a session binds to ONE class (store.md §6.7)')
		}
		bound = g.vis
	}
	ms := store_for_guard(mount) or { return '' }
	if !ms.vis_on {
		if bound != '' {
			return error('E_STORE_VIS_CLASS_UNKNOWN: principal "${principal}" is bound to class `${bound}`, but this mount declares no visibility lattice (store.md §6.7)')
		}
		return ''
	}
	if bound == '' {
		return ms.vis.classes[0].name
	}
	cls := vis_class_of(&ms.vis, bound) or {
		return error('E_STORE_VIS_CLASS_UNKNOWN: principal "${principal}" is bound to class `${bound}`, which the lattice `${ms.vis.decl}` does not declare (store.md §6.7)')
	}
	return cls.name
}

// vis_at_or_below answers whether class `a` sees no label class `b` does not
// (a ≤ b in the lattice's order: label-set inclusion).
fn vis_at_or_below(lat &VisLattice, a string, b string) bool {
	ca := vis_class_of(lat, a) or { return false }
	cb := vis_class_of(lat, b) or { return false }
	for l, _ in ca.sees {
		if l !in cb.sees {
			return false
		}
	}
	return true
}

// sx_vis_gate decides a request of a session bound to `bound` on `ms`: it
// answers the class the request is served at ('' = the true corpus: no
// lattice, or the top class) or the refusal to send.
fn sx_vis_gate(bound string, ms &MemStore, req cx.Element) !string {
	if bound == '' || !ms.vis_on {
		return ''
	}
	mut cls := bound
	asked := req.attr('class')
	if asked != '' {
		vis_class_of(&ms.vis, asked) or {
			return error('${vis_err_class}|E_STORE_VIS_CLASS_UNKNOWN: class `${asked}` is not declared by the lattice `${ms.vis.decl}` (store.md §6.7)')
		}
		if !vis_at_or_below(&ms.vis, asked, bound) {
			return error('${vis_err_binding}|E_STORE_VIS_ABOVE_BINDING: class `${asked}` is above this session\'s binding `${bound}` (store.md §6.7)')
		}
		cls = asked
	}
	if cls == ms.vis.top {
		return ''
	}
	if req.name in vis_free_verbs {
		return cls
	}
	if req.name.starts_with('journal-') {
		return error('${vis_err_binding}|E_STORE_VIS_ABOVE_BINDING: the journal is top-class only (VIS801 (a)); this session reads class `${cls}` — the per-epoch document history answers by reference at its class (store.md §6.7)')
	}
	if req.name !in vis_class_verbs || (req.name == 'query' && req.attr('comp') != '') {
		return error('${vis_err_binding}|E_STORE_VIS_ABOVE_BINDING: `${req.name}` has no class-`${cls}` form yet (cx-private#1939) — a session bound below the top class is served get, query path=, list, iter, aliases, refs, objects-have, objects-get, log and the write verbs (store.md §6.7)')
	}
	return cls
}

// sx_vis_refusal turns sx_vis_gate's error into the err value it names.
fn sx_vis_refusal(msg string) cx.Node {
	ecode := msg.all_before('|')
	return mk_err(ecode, msg.all_after('|'))
}

// sx_vis_get answers `get hash=K` at class `cls` below the top: K is served
// only as an address of the class-`cls` corpus — a class-corpus address this
// mount served at `cls`, or a true hash whose projection is itself (nothing
// concealed). Anything else answers present=false, exactly as an absent
// hash does (no existence oracle below the class); an erased tombstone too,
// as its content is gone and its class address with it.
fn sx_vis_get(ms &MemStore, local cx.Node, cls string, key string) string {
	r := vis_class_node(ms, local, cls, key) or { return '[doc hash="${key}" present=false]' }
	bin := cx.emit_ast_bin(cx.Document{
		elements: [r]
	})
	return '[doc hash="${key}" present=true [body::bytes 0x${bin.hex()}]]'
}

// sx_vis_with_class answers `req` with its class= set to `cls`.
fn sx_vis_with_class(req cx.Element, cls string) cx.Element {
	mut r := req
	mut attrs := []cx.Attribute{}
	for a in req.attrs {
		if a.name != 'class' {
			attrs << a
		}
	}
	attrs << cx.Attribute{
		name:  'class'
		value: cx.sv_of(cls)
	}
	r.attrs = attrs
	return r
}

// vis_class_view answers the class-`cls` view of the stored document `h`:
// its class-corpus address and its projection (store.md §6.7). An opaque
// document (a blob: no labels, its base label) is its own view, answered
// with an empty node; an erased or unreadable one answers none — a class
// listing never names a true hash it cannot serve.
fn vis_class_view(ms &MemStore, local cx.Node, cls string, h string) ?(string, cx.Node) {
	if h in ms.erased {
		return none
	}
	if store_root_is_blob(ms, h) {
		return h, vis_empty_node()
	}
	r := store_stdlib_builtin_inner('store-get-doc', [local, store_str(h + '@' + cls)]) or {
		return none
	}
	if is_err_value(r) || !r.is_element() {
		return none
	}
	ph := cx.cx_node_hash(r) or { return none }
	return ph, r
}

// sx_vis_class_arg answers the class a request names (`class=`, set by the
// session's binding or asked by the client), '' when none; an undeclared
// class (or any class on a lattice-less mount) is the CXER1148 refusal.
fn sx_vis_class_arg(local cx.Node, req cx.Element) !string {
	cls := req.attr('class')
	if cls == '' {
		return ''
	}
	ms := store_for_guard(local) or {
		return error('E_STORE_VIS_CLASS_UNKNOWN: class `${cls}` asked of a mount with no visibility lattice (store.md §6.7)')
	}
	vis_class_arg(ms, cls)!
	return cls
}

// sx_vis_aliases_locked answers `aliases` at the request's class: each
// alias names its target's class-corpus address; an alias whose target has
// no class view answers present=false.
fn sx_vis_aliases_locked(mut srv StoreXspServer, mut c SxConn, stream i64, req cx.Element, local cx.Node) {
	cls := req.attr('class')
	ms := store_for_guard(local) or {
		sx_error_locked(mut srv, c.id, stream, mk_err(vis_err_class, 'E_STORE_VIS_CLASS_UNKNOWN: no visibility lattice on this mount'))
		return
	}
	// VIS801 (a): the journal is top-class only, and its structure is the
	// cx-journal/ alias namespace (heads, the seq→entry index) — a class
	// session naming one is a journal read and refuses with the journal
	// diagnostic; a listing below the top omits them (never answered from
	// the true corpus, no existence oracle for a journal)
	for it in req.items {
		if it.is_element() && it.element().name == 'k'
			&& sw_attr(it.element(), 'name').starts_with(vis_journal_alias_prefix) {
			sx_error_locked(mut srv, c.id, stream, mk_err(vis_err_binding, 'E_STORE_VIS_ABOVE_BINDING: the journal is top-class only (VIS801 (a)); this session reads class `${cls}` — the per-epoch document history answers by reference at its class (`log`, store.md §6.7)'))
			return
		}
	}
	mut names := []string{}
	if req.attr('all') == 'true' {
		lst := store_stdlib_builtin_inner('store-list-aliases', [local]) or { vis_empty_node() }
		if lst.is_element() {
			for it in lst.element().items {
				if it.is_element() && it.element().name == 'alias'
					&& !sw_attr(it.element(), 'name').starts_with(vis_journal_alias_prefix) {
					names << sw_attr(it.element(), 'name')
				}
			}
		}
	}
	for it in req.items {
		if it.is_element() && it.element().name == 'k' {
			name := sw_attr(it.element(), 'name')
			if name != '' {
				names << name
			}
		}
	}
	mut sb := '[aliases-result'
	for name in names {
		r := store_stdlib_builtin_inner('store-get-alias', [local, store_str(name)]) or {
			vis_empty_node()
		}
		if r.is_scalar_node() {
			if ch, _ := vis_class_view(ms, local, cls, sw_scalar(r)) {
				sb += ' [a name="${sw_msg_esc(name)}" present=true hash="${ch}"]'
				continue
			}
		}
		sb += ' [a name="${sw_msg_esc(name)}" present=false]'
	}
	sx_reply_locked(mut srv, c.id, stream, sb + ']')
}

// vis_empty_node answers an empty element (a placeholder node).
fn vis_empty_node() cx.Node {
	e := cx.mk_element(cx.Element{})
	return e
}
