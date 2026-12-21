module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx

// store_name_index_test.v — store.md §6.5a (cx-platform-store#43): the
// element-name index. Indexed ≡ naive: every query over a store with the
// index answers what the same documents answer on a store without it (rows,
// documents, order, and the evaluator's error); a path whose leading name
// steps the index answers visits only the documents holding every one of
// those names (the witness NameIndex records); explain-query names it.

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

fn nix_open(url string, on bool, range string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if on {
		if e := store_name_index_apply(h, 'true') {
			panic('name-index: ${render_canonical(e)}')
		}
	}
	if range != '' {
		if e := store_range_apply(h, range) {
			panic('range-index: ${render_canonical(e)}')
		}
	}
	return h
}

fn nix_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

// the rows (document, payload) or the error value, as text
fn nix_query(h cx.Node, path string) string {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	mut rows := []string{}
	if !is_err_value(r) && r.is_element() {
		for it in r.element().items {
			if it.is_element() && it.element().name == 'result' {
				rows << '${sw_attr(it.element(), 'doc')} ${render_canonical(it.element().items[0])}'
			}
		}
	} else {
		rows << render_canonical(r)
	}
	return rows.join(' | ')
}

fn nix_reset(h cx.Node) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.name_ix != unsafe { nil } {
		mut ix := unsafe { ms.name_ix }
		ix.last_pruned = false
		ix.last_names = []string{}
		ix.last_candidates = -1
	}
}

fn nix_witness(h cx.Node) (bool, []string, int) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.name_ix == unsafe { nil } {
		return false, []string{}, -1
	}
	return ms.name_ix.last_pruned, ms.name_ix.last_names.clone(), ms.name_ix.last_candidates
}

const nix_docs = ['[doc id=1 [status held] [t s=d1 p=cites o=d2]]', '[order id=2 [line qty=1 price=3]]',
	'[doc id=3 [status open] [title "harbor"]]', '[note x=1 [line qty=2]]',
	'[doc id=4 [status held] [line qty=4 price=abc]]', '[order id=5 [line qty=5 price=9]]',
	'[doc id=6 [t s=d6 p=cites o=d1]]']

// (path, pruned?, names, candidates)
const nix_cases = [
	// the first predicate `[OP $_/a/b LITERAL]` needs `a` and `b` too: in a
	// document without them the bound path is absence and the comparison is
	// false, never an error (code.md, the absence rule)
	// … and the value prune drops doc 3, whose status is the one text `open` (#62)
	['//doc[= \$_/status "held"]', 'yes', 'doc status', '2'],
	['//doc[!= \$_/status "held"]', 'yes', 'doc status', '3'],
	['//doc[= "held" \$_/status]', 'yes', 'doc status', '2'],
	['//doc[= \$_/title "harbor"]', 'yes', 'doc title', '1'],
	['//doc[> \$_/status/x 1]', 'yes', 'doc status x', '0'],
	['//order[> \$_/line/@qty 2]', 'yes', 'order line', '2'],
	// not a comparison of the bound path with a literal, not the first
	// predicate, a descendant step, a conjunction: the step's names only
	['//doc[= \$_/status \$_/title]', 'yes', 'doc', '4'],
	['//doc[\$count \$_/status]', 'yes', 'doc', '4'],
	['//doc[1][= \$_/status "held"]', 'yes', 'doc', '4'],
	['//doc[= \$_//status "held"]', 'yes', 'doc', '4'],
	['//doc[and [= \$_@id 3] [= \$_/status "open"]]', 'yes', 'doc', '4'],
	['//status', 'yes', 'status', '3'],
	['/doc', 'yes', 'doc', '4'],
	['//order/line', 'yes', 'order line', '2'],
	['//order/line[> \$_@price 1]/@qty', 'yes', 'order line', '2'],
	['//doc/status', 'yes', 'doc status', '3'],
	['//doc[= \$_/status "held"]/t', 'yes', 'doc status', '2'],
	['//nope', 'yes', 'nope', '0'],
	['//doc/nope', 'yes', 'doc nope', '0'],
	['//t/@s', 'yes', 't', '2'],
	['//title/text()', 'yes', 'title', '1'],
	// the evaluator's raise on "abc" > 1 is visited, indexed and naive alike:
	// only the names up to the first predicated step are used
	['//line[> \$_@price 1]/qty', 'yes', 'line', '4'],
	// no name the index can answer: the scan
	['//*', 'no', '', '7'],
	['//@price', 'no', '', '7'],
	['//text()', 'no', '', '7'],
	['//*[= \$_@x 1]/line', 'no', '', '7'],
]

fn test_name_index_answers_the_scans_rows_and_visits_the_named_documents() {
	plain := nix_open('mem://nix-plain', false, '')
	ix := nix_open('mem://nix-ix', true, '')
	for d in nix_docs {
		assert nix_put(plain, d) == nix_put(ix, d)
	}
	for c in nix_cases {
		want := nix_query(plain, c[0])
		nix_reset(ix)
		got := nix_query(ix, c[0])
		assert got == want, 'indexed ≡ naive for `${c[0]}`:\n  indexed ${got}\n  naive   ${want}'
		pruned, names, n := nix_witness(ix)
		if c[1] == 'yes' {
			assert pruned, '`${c[0]}` is pruned'
			assert names.join(' ') == c[2], '`${c[0]}` needs ${c[2]}, got ${names}'
			assert n == c[3].int(), '`${c[0]}` visits ${c[3]} documents, got ${n}'
		} else {
			assert !pruned && n == c[3].int(), '`${c[0]}` is the scan: ${pruned} ${n}'
		}
	}
	// the raise is the evaluator's, answered alike
	assert nix_query(ix, '//line[> \$_@price 1]/qty').contains('cx-err:')
	// a store without the index keeps no witness
	_, _, pn := nix_witness(plain)
	assert pn == -1
}

fn test_name_index_follows_appends_and_deletes() {
	plain := nix_open('mem://nix-wplain', false, '')
	ix := nix_open('mem://nix-wix', true, '')
	mut hashes := []string{}
	for d in nix_docs[..3] {
		nix_put(plain, d)
		hashes << nix_put(ix, d)
	}
	// a predicate over an attribute: the step's name only, so every doc
	// document is a candidate
	q := '//doc[= \$_@id 4]'
	assert nix_query(ix, q) == nix_query(plain, q)
	// appends fold in incrementally
	for d in nix_docs[3..] {
		nix_put(plain, d)
		nix_put(ix, d)
	}
	nix_reset(ix)
	assert nix_query(ix, q) == nix_query(plain, q)
	_, _, n := nix_witness(ix)
	assert n == 4, 'after the appends `${q}` visits the four doc documents: ${n}'
	// a delete rebuilds: the deleted document is no candidate
	for h in [plain, ix] {
		r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hashes[0])]) or {
			panic('delete')
		}
		assert !is_err_value(r), 'delete: ${render_canonical(r)}'
	}
	nix_reset(ix)
	assert nix_query(ix, q) == nix_query(plain, q)
	_, _, n2 := nix_witness(ix)
	assert n2 == 3, 'after the delete `${q}` visits three: ${n2}'
}

fn test_name_index_intersects_a_range_seek() {
	ix := nix_open('mem://nix-rix', true, '//line/@price')
	plain := nix_open('mem://nix-rplain', false, '')
	for d in ['[order id=1 [line price=3]]', '[order id=2 [line price=9]]', '[note [line price=12]]',
		'[order id=4 [item price=20]]'] {
		nix_put(plain, d)
		nix_put(ix, d)
	}
	q := '//line[> \$_@price 5]'
	nix_reset(ix)
	assert nix_query(ix, q) == nix_query(plain, q)
	pruned, _, n := nix_witness(ix)
	assert pruned && n == 2, 'line holds in three documents, the seek answers two: ${n}'
	ms := store_for_guard(ix) or { panic('no store') }
	assert ms.range_ix.last_seek
}

fn nix_quote(src string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'cx:expr'
		items: [cx.mk_string(src)]
	})
}

fn test_explain_query_names_the_name_index() {
	ix := nix_open('mem://nix-ex', true, '')
	plain := nix_open('mem://nix-explain', false, '')
	src := '[?for [in \$d [\$store:source \$s "//doc[= \$_/status \'held\']"]] [yield \$d@id]]'
	mut env := code.new_sandbox_env()
	ex := store_planar_query_env('store-explain-query', [ix, nix_quote(src)], mut env) or {
		panic('explain')
	}
	r := render_canonical(ex)
	assert r.contains('kind=name-index'), 'explain names the index: ${r}'
	assert r.contains('needs doc, status'), r
	ex2 := store_planar_query_env('store-explain-query', [plain, nix_quote(src)], mut env) or {
		panic('explain')
	}
	assert !render_canonical(ex2).contains('name-index')
	// the SQL FROM is a generator over //line: pruned to the documents with line
	for d in nix_docs {
		nix_put(ix, d)
		nix_put(plain, d)
	}
	sq := 'SELECT qty FROM line WHERE qty > 1'
	a := store_planar_query_env('store-sql', [ix, cx.mk_string(sq)], mut env) or { panic('sql') }
	b := store_planar_query_env('store-sql', [plain, cx.mk_string(sq)], mut env) or { panic('sql') }
	assert render_canonical(a) == render_canonical(b)
	_, names, n := nix_witness(ix)
	assert names == ['line'] && n == 4, 'the SQL source visits the four documents with line: ${names} ${n}'
}

fn test_name_index_option_values() {
	h := nix_open('mem://nix-opt', false, '')
	if e := store_name_index_apply(h, 'yes') {
		assert render_canonical(e).contains('CXER0108')
	} else {
		assert false, 'name-index=yes refuses'
	}
	if e := store_name_index_apply(h, 'false') {
		assert false, 'name-index=false is off: ${render_canonical(e)}'
	}
	ms := store_for_guard(h) or { panic('no store') }
	assert ms.name_ix == unsafe { nil }
	// a daemon mount's name-index=true turns it on
	m := svc_open_mount(StoreMount{
		name:       'm'
		url:        'mem://nix-mount'
		name_index: 'true'
	})
	assert !is_err_value(m)
	mm := store_for_guard(m) or { panic('no store') }
	assert mm.name_ix != unsafe { nil }
}

// `$_/name` also reads a labeled slot `:name` (stored as the element
// `__cx_slot:name`), so a predicate's bound name is answered by either
fn test_name_index_predicate_reads_a_labeled_slot() {
	plain := nix_open('mem://nix-slot-plain', false, '')
	ix := nix_open('mem://nix-slot-ix', true, '')
	for d in ['[doc id=1 :status held]', '[doc id=2 [other]]', '[doc id=3 [status held]]'] {
		assert nix_put(plain, d) == nix_put(ix, d)
	}
	for q in ['//doc[= \$_/status "held"]', '//doc[= \$_/status held]'] {
		want := nix_query(plain, q)
		nix_reset(ix)
		got := nix_query(ix, q)
		assert got == want, 'indexed ≡ naive for `${q}`:\n  indexed ${got}\n  naive   ${want}'
	}
}

fn nix_projected(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	return if ms.name_ix == unsafe { nil } { -1 } else { ms.name_ix.last_projected }
}

fn nix_decoded(h cx.Node) int {
	ms := store_for_guard(h) or { panic('no store') }
	return if ms.name_ix == unsafe { nil } { -1 } else { ms.name_ix.last_decoded }
}

// store.md §6.5a (cx-platform-store#43's whole-corpus row): `//NAME` answers
// from the leaf projection — the rows the scan answers (documents, order, each
// leaf's value: attributes, text, a number apart from its text, a repeated
// leaf, the root itself named NAME) without decoding a document whose NAMEs
// are all leaves; a document with a NAME that holds elements is decoded; a
// labeled slot `:NAME` answers no NAME row either way; a predicate, an
// attribute tail or a second step is not the projection's; after a delete and
// an append it answers as the scan.
fn test_name_index_answers_a_name_step_from_its_leaves() {
	plain := nix_open('mem://nix-pplain', false, '')
	ix := nix_open('mem://nix-pix', true, '')
	docs := [
		'[rec id=1 [name "r1"] [kind k1]]',
		'[rec id=2 [name "r2"] [kind level=2 "k2"] [kind k2]]',
		'[rec id=3 [kind 7] [kind "7"] [sub [kind deep]]]',
		'[kind root-leaf]',
		'[rec id=5 [name "r5"]]',
		'[rec id=6 [kind [part a]] [kind k1]]',
		'[rec id=7 [kind] [kind k1]]',
	]
	mut hashes := []string{}
	for d in docs {
		nix_put(plain, d)
		hashes << nix_put(ix, d)
	}
	for q in ['//kind', '//name'] {
		nix_reset(ix)
		got := nix_query(ix, q)
		assert got == nix_query(plain, q), '`${q}` projected ≡ scan:\n  got  ${got}\n  want ${nix_query(plain, q)}'
	}
	nix_reset(ix)
	nix_query(ix, '//kind')
	_, _, visited := nix_witness(ix)
	assert visited == 6 && nix_decoded(ix) == 1 && nix_projected(ix) == 9, '//kind visits the six documents holding kind and decodes only the one with a non-leaf kind: ${visited}, ${nix_decoded(ix)}, projected ${nix_projected(ix)}'
	// not the projection's: each decodes its candidates as before
	for q in ["//kind[= \$_ 'k1']", '//kind/@level', '//rec/kind', '/rec//kind', '//sub/kind'] {
		nix_reset(ix)
		got := nix_query(ix, q)
		assert got == nix_query(plain, q), '`${q}`:\n  got  ${got}\n  want ${nix_query(plain, q)}'
		assert nix_projected(ix) == 0, '`${q}` is not answered from the projection'
	}
	// a delete rebuilds, an append extends; a labeled slot `:kind` turns the
	// projection off for that name (its element is not a `kind` element)
	r := store_stdlib_builtin_inner('store-delete-doc', [ix, store_str(hashes[1])]) or { panic('delete') }
	assert !is_err_value(r)
	r2 := store_stdlib_builtin_inner('store-delete-doc', [plain, store_str(hashes[1])]) or { panic('delete') }
	assert !is_err_value(r2)
	nix_put(plain, '[rec id=8 [kind k8]]')
	nix_put(ix, '[rec id=8 [kind k8]]')
	nix_reset(ix)
	assert nix_query(ix, '//kind') == nix_query(plain, '//kind'), 'after a delete and an append'
	assert nix_projected(ix) == 8, 'projected after the rebuild: ${nix_projected(ix)}'
	nix_put(plain, '[rec id=9 :kind slot]')
	nix_put(ix, '[rec id=9 :kind slot]')
	nix_reset(ix)
	assert nix_query(ix, '//kind') == nix_query(plain, '//kind'), 'with a labeled slot :kind (no kind row)'
}

// a name whose distinct leaves pass the cap keeps no projection, and answers
// as the scan
fn test_name_index_drops_a_projection_past_its_distinct_values() {
	plain := nix_open('mem://nix-cplain', false, '')
	ix := nix_open('mem://nix-cix', true, '')
	for k in 0 .. name_proj_max_values + 2 {
		d := '[rec id=${k} [name "r${k}"] [kind k${k % 3}]]'
		nix_put(plain, d)
		nix_put(ix, d)
	}
	nix_reset(ix)
	assert nix_query(ix, '//name') == nix_query(plain, '//name')
	assert nix_projected(ix) == 0, 'past the cap: no projection'
	nix_reset(ix)
	assert nix_query(ix, '//kind') == nix_query(plain, '//kind')
	assert nix_projected(ix) == name_proj_max_values + 2, 'three distinct kinds: projected'
}

// store.md §6.5a, the value prune (cx-platform-store#43's predicate row): a
// first predicate `[= $_/NAME/@ATTR 'TEXT']` prunes a document whose NAME
// elements are all leaves with no ATTR that may equal TEXT (absent, or an
// untyped string of another text); a non-leaf NAME, a typed ATTR, a second
// NAME that may match keep it. Indexed ≡ scan for
// every query, and the candidates are the documents the rule keeps.
fn test_name_index_prunes_by_a_first_predicates_attribute_value() {
	plain := nix_open('mem://nix-vplain', false, '')
	ix := nix_open('mem://nix-vix', true, '')
	docs := [
		'[rec id=1 [flag v=on]]', // a match
		'[rec id=2 [flag v=off]]', // pruned: another text
		'[rec id=3 [flag]]', // pruned: no v
		'[rec id=4 [flag v=off] [sub [flag v=on]]]', // kept: a flag in it may be on (not the rec's child)
		'[rec id=5 [flag v=1]]', // kept: a number attribute
		'[rec id=6 [flag v=off] [flag v=on]]', // kept: two flags, one may be on
		'[rec id=7 [flag v=off] [flag v=no]]', // pruned: neither is on
		'[rec id=8 [flag v=on [x]]]', // kept: a flag that is not a leaf
		'[rec id=9 [flag v="on"]]', // a match, quoted
		'[rec id=10 [name n]]', // no flag: the names prune it
		'[rec id=11 [rec id=12 [flag v=on]] [flag v=off]]', // kept: a nested rec's flag
		'[other [flag v=off]]', // no rec: the names prune it
	]
	for d in docs {
		nix_put(plain, d)
		nix_put(ix, d)
	}
	cases := [
		["//rec[= \$_/flag/@v 'on']", '7'],
		["//rec[= 'on' \$_/flag/@v]", '7'],
		["//rec[= \$_/flag/@v 'off']", '7'],
		["//rec[= \$_/flag/@v 'x']", '2'],
		// not the value prune's: the names alone
		["//rec[!= \$_/flag/@v 'on']", '10'],
		['//rec[= \$_/flag/@v 1]', '10'],
		["//rec[= \$_/flag 'on']", '10'],
		["//rec[= \$_/flag/@v 'on'][= \$_@id 1]", '7'],
		["//rec[= \$_@id 1][= \$_/flag/@v 'on']", '11'],
	]
	for c in cases {
		nix_reset(ix)
		got := nix_query(ix, c[0])
		want := nix_query(plain, c[0])
		assert got == want, '`${c[0]}` indexed ≡ scan:\n  got  ${got}\n  want ${want}'
		_, _, visited := nix_witness(ix)
		assert visited == c[1].int() && nix_decoded(ix) == c[1].int(), '`${c[0]}` visits ${c[1]}: ${visited} (decoded ${nix_decoded(ix)})'
	}
	// a labeled slot `:flag slot` is stored in its canonical form, a `flag`
	// element holding `slot` and no v: a leaf the prune reads like any other,
	// so the document is pruned and the answer is still the scan's
	nix_put(plain, '[rec id=13 :flag slot]')
	nix_put(ix, '[rec id=13 :flag slot]')
	q := "//rec[= \$_/flag/@v 'on']"
	nix_reset(ix)
	assert nix_query(ix, q) == nix_query(plain, q), 'with a labeled slot :flag'
	_, _, visited := nix_witness(ix)
	assert visited == 7, 'a labeled slot :flag with no v is pruned: ${visited}'
}

// store.md §6.5a, the value prune on a child's own text (cx-platform-store#62,
// reference#22's path row `//doc[= $_/status "held"]`): a first predicate
// `[= $_/NAME 'TEXT']` prunes a document whose NAME elements are all leaves
// none of which may equal TEXT — one untyped text or string item of another
// text; no item, two items, an element, a number keep it. Indexed ≡ scan.
fn test_name_index_prunes_by_a_first_predicates_child_text() {
	plain := nix_open('mem://nix-tplain', false, '')
	ix := nix_open('mem://nix-tix', true, '')
	docs := [
		'[rec id=1 [status held]]', // a match
		"[rec id=2 [status 'held']]", // a match, quoted
		'[rec id=3 [status no]]', // pruned: another text
		'[rec id=4 [status held [b]]]', // kept: not a leaf
		'[rec id=5 [status]]', // kept: no item
		'[rec id=6 [status 1]]', // kept: a number
		'[rec id=7 [status no] [status held]]', // kept: one may be held
		'[rec id=8 [status no] [status nope]]', // pruned: neither is held
		'[rec id=9 [name n]]', // no status: the names prune it
		'[other [status held]]', // no rec: the names prune it
	]
	for d in docs {
		nix_put(plain, d)
		nix_put(ix, d)
	}
	cases := [
		['//rec[= \$_/status "held"]', '6'],
		["//rec[= 'held' \$_/status]", '6'],
		["//rec[= \$_/status 'no']", '6'],
		// not the value prune's: the names alone
		["//rec[!= \$_/status 'held']", '8'],
		['//rec[= \$_/status 1]', '8'],
	]
	for c in cases {
		nix_reset(ix)
		got := nix_query(ix, c[0])
		want := nix_query(plain, c[0])
		assert got == want, '`${c[0]}` indexed ≡ scan:\n  got  ${got}\n  want ${want}'
		_, _, visited := nix_witness(ix)
		assert visited == c[1].int(), '`${c[0]}` visits ${c[1]}: ${visited}'
	}
}
