module store

import code { render_canonical, ring2_registry_seal }
import cx

// store_desc_name_test.v — store.md §12 (cx-platform-store#93): a scan's `//NAME` (one
// descendant step, a bare name test, no predicate, no attribute tail) answers each
// document's elements of NAME by walking the document, not through the evaluator: the
// same rows in the same order as the evaluator's (the root included, nested NAMEs in
// document order, a prefixed name not a match), and a document holding the labeled slot
// `:NAME` is answered by the evaluator (the walk declines it).

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn dn_rows(doc cx.Node, q StorePathQuery) string {
	mut env := code.new_sandbox_env()
	rows, e := store_path_rows(doc, &q, mut env)
	if ee := e {
		return 'ERR ' + render_canonical(ee)
	}
	return rows.map(render_canonical(it)).join(' | ')
}

fn dn_doc(t string) cx.Node {
	return store_decode_doc(t)
}

fn test_desc_name_is_marked_only_for_the_plain_step() {
	assert (store_path_compile('//orders') or { panic(err) }).desc_name == 'orders'
	assert (store_path_compile('  //orders ') or { panic(err) }).desc_name == 'orders'
	for p in ['//orders[= $_@paid true]', '//orders/@total', '//orders/item', '/orders', 'orders',
		'//*', '//x:orders', '//text()', '//orders[1]', '//@id'] {
		q := store_path_compile(p) or { continue }
		assert q.desc_name == '', '${p} is not the plain //NAME step'
	}
}

fn test_desc_name_walk_answers_the_evaluators_rows() {
	docs := [
		"[orders id=1 customer_id=2 sku='SKU-1' qty=1 total=100 paid=true]",
		"[customers id=1 name='c1']",
		"[batch [orders id=2] [x [orders id=3 [orders id=4]]] [orders id=5 'text']]",
		"[orders id=6 [orders id=7] [note 'n']]",
		"[batch [x:orders id=8] [ordersx id=9] 'orders']",
		"[batch id=10 [:orders [orders id=11]]]",
		"[batch [orders id=12 [:orders 'slot']]]",
		"[orders]",
	]
	q := store_path_compile('//orders') or { panic(err) }
	naive := StorePathQuery{
		...q
		desc_name: ''
	}
	assert q.desc_name == 'orders'
	for t in docs {
		d := dn_doc(t)
		want := dn_rows(d, naive)
		assert dn_rows(d, q) == want, '${t}: walk ≠ evaluator (${want})'
	}
	// the walk's own answer (not the evaluator through a declined walk)
	assert (store_desc_name_rows(dn_doc(docs[2]), 'orders') or { panic('declined') }).len == 4
	assert (store_desc_name_rows(dn_doc(docs[4]), 'orders') or { panic('declined') }).len == 0
	// a slot of the name: the walk declines, the evaluator answers
	if _ := store_desc_name_rows(dn_doc(docs[5]), 'orders') {
		assert false, 'a document holding :orders is the evaluator\'s'
	}
	if _ := store_desc_name_rows(dn_doc(docs[6]), 'orders') {
		assert false, 'a document holding :orders is the evaluator\'s'
	}
}
