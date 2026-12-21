module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_root_replace_probe_test.v — cx-platform-store#111 slice X (the design comment
// issuecomment-7379239909, 'Cause', last paragraph): after store_ref_advance_local replaces a
// live key's root, do the stored text index (store.md §6.9), a declared range index (§6.5) and
// the element-name index's leaf projection (§6.5a) answer as a store opened fresh on the same
// documents? Read in the code they follow appends and deletes only (store_ft_index.v catch_up;
// store_range_index.v store_range_write_follow / refresh_to; store_name_index.v refresh: key
// positions, never content). It prints one 'INDEX-PROBE <index> EQUAL' or
// 'INDEX-PROBE <index> UNEQUAL: <kept> | <fresh>' line per index; cx-platform-store#117 (X1)
// asserts each EQUAL — on a live store and on a file:// store closed and reopened after the
// replacement. Red before #117 X2: each index answered the old document.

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

const rp_range = '//line/@price'
const rp_spatial = '//place/point'
// the five indexes the probe reads (cx-platform-store#117: the spatial and the triple index
// follow the store by the same rule as the other three)
const rp_indexes = ['ft', 'range', 'name', 'spatial', 'triple']

// a store with the stored text index, one declared range index and the name index
fn rp_open(url string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open ${url}: ${render_canonical(h)}'
	if e := store_ft_index_apply(h, 'true') {
		panic('ft-index: ${render_canonical(e)}')
	}
	if e := store_range_apply(h, rp_range) {
		panic('range-index: ${render_canonical(e)}')
	}
	if e := store_name_index_apply(h, 'true') {
		panic('name-index: ${render_canonical(e)}')
	}
	if e := store_spatial_apply(h, rp_spatial) {
		panic('spatial-index: ${render_canonical(e)}')
	}
	if e := store_triple_index_apply(h, 'true') {
		panic('triple-index: ${render_canonical(e)}')
	}
	return h
}

fn rp_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('no store') }
}

fn rp_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put ${text}: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn rp_delete(h cx.Node, key string) {
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(key)]) or {
		panic('delete: ${err}')
	}
	assert !is_err_value(r), 'delete ${key}: ${render_canonical(r)}'
}

// the live document keys in the store's order
fn rp_keys(h cx.Node) []string {
	mut ms := rp_ms(h)
	store_lock_enter(mut ms)
	keys := store_root_keys(ms).clone()
	store_lock_exit(mut ms)
	return keys.filter(!store_root_is_blob(ms, it))
}

// an answer with every store key in it replaced by the document the key now reads, so the
// kept store (C's content at A's key) and the fresh store (C's content at C's own address)
// compare on content and order
fn rp_label(h cx.Node, text string) string {
	ms := rp_ms(h)
	mut out := text
	for k in rp_keys(h) {
		d := store_doc_node(ms, k) or { panic('doc ${k}: ${err.msg()}') }
		out = out.replace(k, '<${render_canonical(d)}>')
	}
	return out
}

fn rp_q(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	el := doc.root() or { panic('no root') }
	return rp_strings(cx.mk_element(el))
}

// the element with each text item a string, as code builds a [query …]
fn rp_strings(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			items << rp_strings(it)
		} else {
			items << cx.mk_string(render_canonical(it).trim('"\''))
		}
	}
	return cx.mk_element(cx.Element{
		name:  e.name
		attrs: e.attrs
		items: items
	})
}

fn rp_ft(h cx.Node, term string) string {
	r := ft_search_store([h, rp_q('[query [term "${term}"]]'),
		cx.mk_int(-1)]) or { panic('search') }
	return rp_label(h, render_canonical(r))
}

// the rows (document, payload) or the error value, as text
fn rp_query(h cx.Node, path string) string {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or {
		panic('query: ${err}')
	}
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
	return rp_label(h, '[${rows.join(' | ')}]')
}

// the reads one index answers, each as 'read => answer'
fn rp_reads(h cx.Node, which string) []string {
	mut out := []string{}
	match which {
		'ft' {
			for t in ['applepie', 'zebraquux', 'banana'] {
				out << 'ft ${t} => ${rp_ft(h, t)}'
			}
		}
		'range' {
			for p in ['//line[= $_@price 10]', '//line[= $_@price 77]', '//line[> $_@price 50]'] {
				out << '${p} => ${rp_query(h, p)}'
			}
		}
		'spatial' {
			for c in [10.0, 50.0] {
				p := '//place/point[\$geo:within-bbox \$_ [bbox [min-lat ${c - 5.0}] [max-lat ${c +
					5.0}] [min-lon ${c - 5.0}] [max-lon ${c + 5.0}]]]'
				out << '${p} => ${rp_query(h, p)}'
			}
		}
		'triple' {
			for t in ['[t s=applepie]', '[t s=zebraquux]', '[t p=is]'] {
				doc := cx.parse(t) or { panic('parse ${t}') }
				r := graph_match_store([h, doc.elements[0]]) or { panic('match-store ${t}') }
				out << 'match-store ${t} => ${rp_label(h, render_canonical(r))}'
			}
		}
		else {
			for p in ['//tag', '//line'] {
				out << '${p} => ${rp_query(h, p)}'
			}
		}
	}

	return out
}

fn rp_verdict(which string, kept []string, fresh []string) string {
	for i in 0 .. kept.len {
		if kept[i] != fresh[i] {
			return 'INDEX-PROBE ${which} UNEQUAL: ${kept[i]} | ${fresh[i]}'
		}
	}
	return 'INDEX-PROBE ${which} EQUAL'
}

// a store opened fresh on the same documents (the kept store's, in its order), with the same options
fn rp_fresh(h cx.Node, url string) cx.Node {
	ms := rp_ms(h)
	f := rp_open(url)
	for k in rp_keys(h) {
		doc := store_doc_node(ms, k) or { panic('doc ${k}: ${err.msg()}') }
		r := store_stdlib_builtin_inner('store-put-doc', [f, doc]) or { panic('fresh put: ${err}') }
		assert !is_err_value(r), 'fresh put: ${render_canonical(r)}'
	}
	return f
}

// A, B and C put; C's root kept and C deleted (its objects stay), as store_col_delta_test.v's
// overwrite probe does; each index read once (the delete taken in); then A's key advanced to
// C's root. Answers A's key.
fn rp_replace(h cx.Node) string {
	ka := rp_put(h,
		'[order id=1 [line qty=2 price=10] [tag "applepie"] [place [point [lat 10.0] [lon 10.0]]] [t s="applepie" p="is" o="fruit"]]')
	rp_put(h,
		'[order id=2 [line qty=4 price=20] [tag "banana"] [place [point [lat 30.0] [lon 30.0]]] [t s="banana" p="is" o="fruit"]]')
	// C: a term, a range value, a point and a triple no other document has
	kc := rp_put(h,
		'[order id=3 [line qty=7 price=77] [tag "zebraquux"] [place [point [lat 50.0] [lon 50.0]]] [t s="zebraquux" p="is" o="animal"]]')
	mut ms := rp_ms(h)
	store_lock_enter(mut ms)
	rc := (ms.obj_roots[kc] or { panic('no root of ${kc}') }).clone()
	store_lock_exit(mut ms)
	rp_delete(h, kc)
	println('INDEX-PROBE before: ${rp_indexes.map(rp_reads(h, it).str()).join(' ')}')
	store_lock_enter(mut ms)
	store_ref_advance_local(mut ms, ka, rc)
	store_lock_exit(mut ms)
	// as the refs-set verbs do after the advance (store_profile_ops.v store_persist,
	// store_xsp_serve.v sx_graph_persist): the advance made durable
	store_persist(mut ms) or { panic('persist: ${err.msg()}') }
	d := store_doc_node(ms, ka) or {
		panic('${ka} does not read after the overwrite: ${err.msg()}')
	}
	println('INDEX-PROBE ${ka} now reads ${render_canonical(d)}')
	return ka
}

// each index's reads on `h` against a store opened fresh on its documents: the verdict lines
fn rp_compare(h cx.Node, tag string) []string {
	f := rp_fresh(h, 'mem://rp-fresh-${tag}-${os.getpid()}')
	mut out := []string{}
	for which in rp_indexes {
		kept := rp_reads(h, which)
		fresh := rp_reads(f, which)
		for i in 0 .. kept.len {
			println('INDEX-PROBE ${which} read ${i}: kept ${kept[i]}')
			println('INDEX-PROBE ${which} read ${i}: fresh ${fresh[i]}')
		}
		v := rp_verdict(which, kept, fresh)
		println(if tag == '' { v } else { '${v} (${tag})' })
		out << v
	}
	store_stdlib_builtin_inner('store-close', [f]) or {}
	return out
}

fn test_root_replace_index_probe() {
	h := rp_open('mem://rp-kept-${os.getpid()}')
	rp_replace(h)
	v := rp_compare(h, '')
	// the witness: whether each index answered (not a scan) on the kept store
	ms := rp_ms(h)
	if ms.name_ix != unsafe { nil } {
		println('INDEX-PROBE name witness: projected ${ms.name_ix.last_projected} decoded ${ms.name_ix.last_decoded}')
	}
	mut seek := false
	mut n := -1
	if ms.range_ix != unsafe { nil } {
		seek = ms.range_ix.last_seek
		n = ms.range_ix.last_candidates
	}
	println('INDEX-PROBE range witness: last seek ${seek} candidates ${n}')
	for i, which in rp_indexes {
		assert v[i] == 'INDEX-PROBE ${which} EQUAL', v[i]
	}
}

// the same replacement on a file:// store: the three reads, then a close and a reopen (the
// stored text index read back from its files), the three reads again — no stored form holds
// the old document (cx-platform-store#117 done-when 2)
fn test_root_replace_indexes_after_a_reopen() {
	root := os.join_path(os.temp_dir(), 'cx_rp_reopen_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := rp_open('file://${root}')
	ka := rp_replace(h)
	now := render_canonical(store_doc_node(rp_ms(h), ka) or { panic('doc ${ka}') })
	v := rp_compare(h, 'live')
	for i, which in rp_indexes {
		assert v[i] == 'INDEX-PROBE ${which} EQUAL', 'live: ${v[i]}'
	}
	store_stdlib_builtin_inner('store-close', [h]) or {}
	h2 := rp_open('file://${root}')
	again := render_canonical(store_doc_node(rp_ms(h2), ka) or { panic('doc ${ka}') })
	println('INDEX-PROBE reopened: ${ka} reads ${again}')
	assert again == now, 'reopened: the store reads ${again} at ${ka}, before the close ${now}'
	w := rp_compare(h2, 'reopened')
	for i, which in rp_indexes {
		assert w[i] == 'INDEX-PROBE ${which} EQUAL', 'reopened: ${w[i]}'
	}
	store_stdlib_builtin_inner('store-close', [h2]) or {}
}

// each index's rebuild count, in rp_indexes' order
fn rp_rebuilds(h cx.Node) []int {
	ms := rp_ms(h)
	return [ms.ft_ix.rebuilds, ms.range_ix.ixs[0].rebuilds, ms.name_ix.rebuilds, ms.spatial_ix.ixs[0].rebuilds,
		ms.triple_ix.rebuilds]
}

// the same root set again replaces nothing: no index rebuilds (cx-platform-store#117
// done-when 3); a replacement rebuilds each index once at its next read, and a put and a
// delete after it still follow — every read answers as a fresh store's
fn test_root_replace_the_same_root_rebuilds_nothing() {
	pid := os.getpid()
	h := rp_open('mem://rp-same-${pid}')
	ka := rp_replace(h)
	for w in rp_compare(h, 'replaced') {
		assert w.ends_with(' EQUAL'), 'replaced: ${w}'
	}
	b0 := rp_rebuilds(h)
	println('INDEX-PROBE rebuilds after the replacement and its reads: ${rp_indexes} ${b0}')
	mut ms := rp_ms(h)
	store_lock_enter(mut ms)
	ra := (store_root(ms, ka) or { panic('no root of ${ka}') }).clone()
	store_lock_exit(mut ms)
	store_ref_advance_local(mut ms, ka, ra)
	for w in rp_compare(h, 'the same root again') {
		assert w.ends_with(' EQUAL'), 'the same root again: ${w}'
	}
	b1 := rp_rebuilds(h)
	assert b1 == b0, 'the same root again: rebuilds ${rp_indexes} ${b0} -> ${b1} (want +0 each)'
	kd := rp_put(h, '[order id=4 [line qty=1 price=55] [tag "kiwi"]]')
	for w in rp_compare(h, 'a put after') {
		assert w.ends_with(' EQUAL'), 'a put after: ${w}'
	}
	rp_delete(h, kd)
	for w in rp_compare(h, 'a delete after') {
		assert w.ends_with(' EQUAL'), 'a delete after: ${w}'
	}
	b2 := rp_rebuilds(h)
	assert b2[0] == b0[0], 'a put and a delete: the text index rebuilt +${b2[0] - b0[0]} (it follows them)'
}

// cx-platform-store#111 slice S5a (VIEW-PROBE, the indexes): a head-fresh reopen's
// store_swap_read_view brings in a view with the same keys in the same order where A's root is
// C's (the writer advanced it). The five indexes stay with the handle: each must answer the new
// view as a store opened fresh on it does. One 'VIEW-PROBE <index> EQUAL' / 'UNEQUAL' line each.
fn rp_view(h cx.Node) {
	ka := rp_put(h,
		'[order id=1 [line qty=2 price=10] [tag "applepie"] [place [point [lat 10.0] [lon 10.0]]] [t s="applepie" p="is" o="fruit"]]')
	rp_put(h,
		'[order id=2 [line qty=4 price=20] [tag "banana"] [place [point [lat 30.0] [lon 30.0]]] [t s="banana" p="is" o="fruit"]]')
	kc := rp_put(h,
		'[order id=3 [line qty=7 price=77] [tag "zebraquux"] [place [point [lat 50.0] [lon 50.0]]] [t s="zebraquux" p="is" o="animal"]]')
	rp_delete(h, kc)
	_ = ka
}

fn test_view_swap_index_probe() {
	root := os.join_path(os.temp_dir(), 'cx_rp_view_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := rp_open('file://${root}/kept')
	rp_view(h)
	// every index read once on the old view (built / folded)
	for which in rp_indexes {
		rp_reads(h, which)
	}
	// the new view: the same documents, A advanced to C's root
	nv := rp_open('file://${root}/new')
	ka := rp_put(nv,
		'[order id=1 [line qty=2 price=10] [tag "applepie"] [place [point [lat 10.0] [lon 10.0]]] [t s="applepie" p="is" o="fruit"]]')
	rp_put(nv,
		'[order id=2 [line qty=4 price=20] [tag "banana"] [place [point [lat 30.0] [lon 30.0]]] [t s="banana" p="is" o="fruit"]]')
	kc := rp_put(nv,
		'[order id=3 [line qty=7 price=77] [tag "zebraquux"] [place [point [lat 50.0] [lon 50.0]]] [t s="zebraquux" p="is" o="animal"]]')
	mut nms := rp_ms(nv)
	store_lock_enter(mut nms)
	rc := (nms.obj_roots[kc] or { panic('no root of ${kc}') }).clone()
	store_lock_exit(mut nms)
	rp_delete(nv, kc)
	store_lock_enter(mut nms)
	store_ref_advance_local(mut nms, ka, rc)
	store_lock_exit(mut nms)
	mut ms := rp_ms(h)
	assert ms.doc_order == nms.doc_order, 'precondition: the same keys in the same order'
	store_lock_enter(mut ms)
	store_swap_read_view(mut ms, mut nms)
	store_lock_exit(mut ms)
	d := store_doc_node(ms, ka) or { panic('doc ${ka}: ${err.msg()}') }
	println('VIEW-PROBE ${ka} now reads ${render_canonical(d)}')
	v := rp_compare(h, 'view')
	for i, which in rp_indexes {
		println('VIEW-PROBE ${which} ${if v[i].starts_with('INDEX-PROBE ${which} EQUAL') { 'EQUAL' } else { 'UNEQUAL' }}')
	}
	for i, which in rp_indexes {
		assert v[i].starts_with('INDEX-PROBE ${which} EQUAL'), 'view swap: ${v[i]}'
	}
}

// cx-platform-store#117 slice X4a: a replacement while a text-index fold is in flight. A
// catch-up reads documents outside the op-lock (its reads take and release it), so a
// refs-set on another thread can replace a root mid-fold. The hook must not write the maps
// the fold writes: the Index stays as the fold leaves it, and the replacement is taken at
// the fold's end — the next search rebuilds once and answers as a fresh store does.
fn test_root_replace_during_a_text_fold() {
	root := os.join_path(os.temp_dir(), 'cx_rp_fold_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := rp_open('file://${root}')
	ka := rp_put(h,
		'[order id=1 [line qty=2 price=10] [tag "applepie"] [place [point [lat 10.0] [lon 10.0]]] [t s="applepie" p="is" o="fruit"]]')
	rp_put(h,
		'[order id=2 [line qty=4 price=20] [tag "banana"] [place [point [lat 30.0] [lon 30.0]]] [t s="banana" p="is" o="fruit"]]')
	kc := rp_put(h,
		'[order id=3 [line qty=7 price=77] [tag "zebraquux"] [place [point [lat 50.0] [lon 50.0]]] [t s="zebraquux" p="is" o="animal"]]')
	mut ms := rp_ms(h)
	store_lock_enter(mut ms)
	rc := (ms.obj_roots[kc] or { panic('no root of ${kc}') }).clone()
	store_lock_exit(mut ms)
	rp_delete(h, kc)
	rp_reads(h, 'ft')
	mut f := unsafe { ms.ft_ix }
	assert f.built, 'precondition: the text index is built'
	folded0 := f.folded
	places0 := f.di_of.len
	rb0 := f.rebuilds
	// a fold in flight (as catch_up sets it), then the replacement
	f.folding = true
	store_lock_enter(mut ms)
	store_ref_advance_local(mut ms, ka, rc)
	store_lock_exit(mut ms)
	assert f.built && f.folded == folded0 && f.di_of.len == places0, 'a replacement during a fold: the maps were written (built ${f.built} folded ${folded0} -> ${f.folded} places ${places0} -> ${f.di_of.len})'
	// the fold ends; the next search takes the replacement: one rebuild, a fresh store's answers
	f.folding = false
	v := rp_compare(h, 'after the fold')
	assert v[0].starts_with('INDEX-PROBE ft EQUAL'), 'a replacement during a fold: ${v[0]}'
	assert f.rebuilds == rb0 + 1, 'a replacement during a fold: rebuilds +${f.rebuilds - rb0} (want +1)'
	println('INDEX-PROBE fold: ${v[0]} rebuilds +${f.rebuilds - rb0}')
}
