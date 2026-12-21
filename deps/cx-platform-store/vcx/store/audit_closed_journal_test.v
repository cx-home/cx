module store

import code { caps_set_all, render_canonical }
import cx

// cx-platform-store#89: a close releases the journal handle from the registry
// (cx-platform-store#87), and the audit binding still names that handle until
// `unbind` — audit.md §5.1: `unbind` "does NOT close the journal", and a
// close does not unbind. So a read over the bound, closed journal reaches the
// journal and answers its own CXER4612 verbatim (§5.4 "a closed handle", §8
// "Reused, never re-coded"), never CXER6202 E_AUDIT_UNBOUND; and the handle
// stays out of the registry (the #87 leak stays fixed). The corpus cases are
// conformance/platform/audit.cxd audit-113 and audit-117.

fn acj_open(name string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('mem://${name}'),
		cx.mk_string('acme')]) or { panic('open') }
}

fn acj_bind(j cx.Node) cx.Node {
	return audit_bind_install([j, cx.mk_string('acme'), cx.mk_string('')])
}

fn acj_journal_child(b cx.Node) cx.Node {
	assert b.is_element() && b.element().name == 'audit-binding', 'a binding: ${render_canonical(b)}'
	for it in b.element().items {
		if it.is_element() && it.element().name == 'journal' {
			return it
		}
	}
	panic('the binding carries no [journal] child: ${render_canonical(b)}')
}

fn test_a_bound_journal_closed_still_answers_closed_through_the_binding() {
	caps_set_all()
	audit_bind_release()
	base := journal_registry_len()
	j := acj_open('acj1-acme')
	b0 := acj_bind(j)
	assert b0.is_element() && b0.element().name == 'audit-binding', 'bind: ${render_canonical(b0)}'
	jrn_close([j]) or {}
	// the #87 bound: the closed handle is let go
	assert journal_registry_len() == base, 'the registry kept the closed bound handle: ${base} before, ${journal_registry_len()} after'
	// the binding stands, and its journal answers closed
	b := audit_binding_value()
	jc := acj_journal_child(b)
	bound_id := jrn_handle_of(jc) or { -1 }
	closed_id := jrn_handle_of(j) or { -2 }
	assert bound_id == closed_id, 'the binding names handle ${bound_id}, the closed journal is ${closed_id}'
	_, e, ok := jrn_get_open(jc)
	assert !ok
	assert render_canonical(e).contains('CXER4612'), 'a read through the binding answers closed: ${render_canonical(e)}'
	r := jrn_slice([jc, cx.mk_int(1), cx.mk_int(1)]) or { panic('slice') }
	assert render_canonical(r).contains('CXER4612'), 'a read on the bound closed journal answers closed: ${render_canonical(r)}'
	// unbind ends it: no binding is the absence channel, never the closed handle
	audit_bind_release()
	u := audit_binding_value()
	assert u.is_element() && u.element().name != 'audit-binding', 'unbind leaves no binding: ${render_canonical(u)}'
}

fn test_a_journal_that_is_not_the_bound_one_leaves_the_binding_alone() {
	caps_set_all()
	audit_bind_release()
	j := acj_open('acj2-acme')
	other := acj_open('acj2-other')
	acj_bind(j)
	jrn_close([other]) or {}
	b := audit_binding_value()
	jc := acj_journal_child(b)
	_, _, ok := jrn_get_open(jc)
	assert ok, 'closing another journal closed the bound one: ${render_canonical(b)}'
	// re-binding to a fresh handle after the bound one closed reads the new one
	jrn_close([j]) or {}
	j2 := acj_open('acj2-acme-b')
	b2 := acj_bind(j2)
	assert b2.is_element() && b2.element().name == 'audit-binding', 'bind: ${render_canonical(b2)}'
	_, _, ok2 := jrn_get_open(acj_journal_child(audit_binding_value()))
	assert ok2
	jrn_close([j2]) or {}
	audit_bind_release()
}
