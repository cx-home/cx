module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os
import time

// store_kept_registry_test.v — cx-platform-store#111 slice R (AREA A3, design-store111b's
// comment of 09:56 ET 12-03: "one test set — slice R"). The store keeps derived state for the
// keys it holds, on the rule that a key is a content address; two writes change the document at
// a live key without changing the keys (a refs-set that replaces a live root, a read-only
// handle's view swap). This file shows the list of what is kept complete instead of assuming it:
//
//   1. A REGISTRY of named readers, one for each kept / derived structure: the order, the
//      document read (store-get-doc: a table document reads through its columns, store.md
//      §11.1), the catalog summary, the kept column lists, the doc-cache source and node, and
//      the text, range, name, spatial and triple indexes.
//   2. EVERY MemStore field is classified (compile-time $for over MemStore.fields): kept state,
//      tied to the readers that read it, or not kept, with the reason. A kept state whose reader
//      is not in the registry fails; a field in neither list fails (a new field says which it is).
//   3. SEEDED SEQUENCES of put, delete, replace, checkpoint, reopen (a writer handle on a cxpack
//      store with a lowered floor) and view swap (a read-only handle on the writer's root, its
//      view re-taken as jrn_head_fresh does: a read-only open, store_swap_read_view under the
//      lock). After every step every reader on the handle equals the same reader on a store
//      opened fresh on the same documents in the same order; the column visit count is +0 after
//      a put / delete / checkpoint and at most +1 after a replace / reopen / swap, and +0 on the
//      statement after — asserted (cx-platform-store#127's last GREEN; 'KEPT-REGISTRY visits …'
//      names each read over the bound).
//
// Must read: 0 UNEQUAL, every step kind > 0 ('KEPT-REGISTRY' lines). Red: on store main before
// cx-platform-store#111 S2 the summary is UNEQUAL at the first replace; on 3548561d (S1-S4 alone)
// the five index readers are UNEQUAL there.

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

const kr_cap = '100000000'
const kr_range = '//line/@price'
const kr_spatial = '//place/point'
const kr_terms = ['applepie', 'banana', 'zebraquux', 'kiwi', 'mango']
const kr_prices = [10, 20, 55, 77]
const kr_points = [10.0, 30.0, 50.0]
const kr_named = 'kr-named-ref'

// ---------------------------------------------------------------- the stores

// a store with every kept structure on: col-cache, doc-cache and the five indexes
fn kr_open(url string, ro bool) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', ro, true, map[string]string{})
	assert !is_err_value(h), 'open ${url}: ${render_canonical(h)}'
	if e := store_col_cache_apply(h, kr_cap) {
		panic('col-cache: ${render_canonical(e)}')
	}
	if e := store_doc_cache_apply(h, '100000') {
		panic('doc-cache: ${render_canonical(e)}')
	}
	if e := store_ft_index_apply(h, 'true') {
		panic('ft-index: ${render_canonical(e)}')
	}
	if e := store_range_apply(h, kr_range) {
		panic('range-index: ${render_canonical(e)}')
	}
	if e := store_name_index_apply(h, 'true') {
		panic('name-index: ${render_canonical(e)}')
	}
	if e := store_spatial_apply(h, kr_spatial) {
		panic('spatial-index: ${render_canonical(e)}')
	}
	if e := store_triple_index_apply(h, 'true') {
		panic('triple-index: ${render_canonical(e)}')
	}
	return h
}

fn kr_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('no store') }
}

fn kr_call(name string, args []cx.Node) cx.Node {
	return store_stdlib_builtin_inner(name, args) or { panic('${name}: ${err}') }
}

fn kr_put(h cx.Node, doc cx.Node) string {
	r := if doc.is_element() {
		kr_call('store-put-doc-text', [h, store_str(render_canonical(doc))])
	} else {
		kr_call('store-put-doc', [h, doc])
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn kr_delete(h cx.Node, key string) {
	r := kr_call('store-delete-doc', [h, store_str(key)])
	assert !is_err_value(r), 'delete ${key}: ${render_canonical(r)}'
}

// the live document keys in the store's order (blobs skipped)
fn kr_keys(h cx.Node) []string {
	mut ms := kr_ms(h)
	store_lock_enter(mut ms)
	keys := store_root_keys(ms).clone()
	store_lock_exit(mut ms)
	return keys.filter(!store_root_is_blob(ms, it))
}

fn kr_visits(h cx.Node) int {
	ms := kr_ms(h)
	if ms.col_cache == unsafe { nil } {
		return -1
	}
	cc := unsafe { ms.col_cache }
	return cc.visits
}

// a value read, in one representation: a list read through its columns (a shaped record list)
// and the same list parsed from text compare equal (store_table_cols_test.v's tc_want)
fn kr_value(n cx.Node) string {
	if is_err_value(n) {
		return render_canonical(n)
	}
	return kr_canon(store_tc_parse(render_canonical(n)) or { n })
}

fn kr_canon(n cx.Node) string {
	return cx.cx_node_canonical(n) or { render_canonical(n) }
}

// the document at a key, read from its root (store_doc_node: never the doc-cache nor a column
// file; a named ref reads too, which store-get-doc refuses as not an address)
fn kr_node(h cx.Node, k string) cx.Node {
	return store_doc_node(kr_ms(h), k) or { panic('node of ${k}: ${err.msg()}') }
}

// the canonical document at each key (kr_node), as
// the label a key is replaced by in every answer — so the kept store (C's document at A's key)
// and the fresh store (C at its own address) compare on content and order
fn kr_labels(h cx.Node) map[string]string {
	mut out := map[string]string{}
	for k in kr_keys(h) {
		out[k] = '<${kr_canon(kr_node(h, k))}>'
	}
	return out
}

fn kr_label(labels map[string]string, text string) string {
	mut out := text
	for k, l in labels {
		out = out.replace(k, l)
	}
	return out
}

// a store opened fresh on the documents `h` holds, in its order, with the same options, and the
// same key -> root refs: a key that is its document's address is a put; any other key (the
// named ref, an address whose root was replaced) is advanced to a spare root of its document
// (put, its root copied, deleted: kr_spare_root), as the kept store's refs-set made it — no column file is kept for it
fn kr_fresh(h cx.Node, url string) cx.Node {
	f := kr_open(url, false)
	mut fms := kr_ms(f)
	for k in kr_keys(h) {
		a := kr_put(f, kr_node(h, k))
		if a == k {
			continue
		}
		store_lock_enter(mut fms)
		rt := (store_root(fms, a) or { panic('no root of ${a}') }).clone()
		store_lock_exit(mut fms)
		kr_delete(f, a)
		store_lock_enter(mut fms)
		store_ref_advance_local(mut fms, k, rt)
		store_lock_exit(mut fms)
	}
	return f
}

// ---------------------------------------------------------------- the documents

fn kr_order_doc(i int) cx.Node {
	return kr_parse('[orders id=${i} customer_id=${i % 37 + 1} total=${(i * 37) % 900} paid=${i % 3 != 0}]')
}

fn kr_customer_doc(i int) cx.Node {
	return kr_parse('[customers id=${i} name="c${i}" city="t${i % 5}"]')
}

// a document every index reads: a term, a range value, a point, a triple
fn kr_item_doc(i int) cx.Node {
	t := kr_terms[i % kr_terms.len]
	p := kr_prices[(i / 2) % kr_prices.len]
	c := kr_points[(i / 3) % kr_points.len]
	return kr_parse('[item id=${i} [line qty=${i % 9 + 1} price=${p}] [tag "${t}"] [place [point [lat ${c}] [lon ${c}]]] [t s="${t}" p="is" o="o${i}"]]')
}

// a table document (store.md §11.1): a list the column form takes, read through its columns
fn kr_table_doc(i int) cx.Node {
	sh := cx.mk_map_shape_strings(['id', 'x', 'name']) or { panic('shape') }
	mut b := cx.new_record_list_builder()
	for r in 0 .. 4 {
		b.push_record(cx.mk_shaped_map(sh, [cx.mk_int(i64(i) * 10 + r),
			cx.mk_float(f64(i * r) * 0.5), cx.mk_string('n${(i + r) % 7}')]))
	}
	return cx.mk_map([cx.mk_entry('rows', cx.mk_shaped_record_list('__cx_seq__', b.finish())),
		cx.mk_entry('n', cx.mk_int(i64(i)))])
}

fn kr_parse(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	return doc.elements[0]
}

fn kr_doc(kind int, i int) cx.Node {
	return match kind {
		0 { kr_order_doc(i) }
		1 { kr_customer_doc(i) }
		2 { kr_item_doc(i) }
		else { kr_table_doc(i) }
	}
}

// ---------------------------------------------------------------- the readers

struct KrReader {
	name string
	read fn (cx.Node, map[string]string) []string = unsafe { nil }
}

fn kr_readers() []KrReader {
	return [
		KrReader{
			name: 'summary'
			read: kr_read_summary
		},
		KrReader{
			name: 'col-list'
			read: kr_read_col_list
		},
		KrReader{
			name: 'count'
			read: kr_read_count
		},
		KrReader{
			name: 'get'
			read: kr_read_get
		},
		KrReader{
			name: 'doc-cache-source'
			read: kr_read_source
		},
		KrReader{
			name: 'doc-cache-node'
			read: kr_read_node
		},
		KrReader{
			name: 'ft'
			read: kr_read_ft
		},
		KrReader{
			name: 'range'
			read: kr_read_range
		},
		KrReader{
			name: 'name'
			read: kr_read_name
		},
		KrReader{
			name: 'spatial'
			read: kr_read_spatial
		},
		KrReader{
			name: 'triple'
			read: kr_read_triple
		},
	]
}

// store_root_count, then the documents in the store's order, each as its text
fn kr_read_count(h cx.Node, labels map[string]string) []string {
	mut out := ['root count ${store_root_count(kr_ms(h))}']
	out << kr_keys(h).map(labels[it] or { '<no label ${it}>' })
	return out
}

// store-get-doc of each key: a table document answers from its column file (tc_digest[key]).
// Compared as the verb answers (cx-platform-store#126, design-store111c 13:01 ET 12-03): both
// stores refuse with the same code, or both answer the same value. The fresh store holds the
// same key -> root refs (kr_fresh), so a key the verb refuses there — the named ref (no
// address), an address whose root was replaced by another document's (E_STORE_INTEGRITY_MISMATCH,
// the store-without-columns read) — is the reference refusal; the message names hashes, the
// code is compared
fn kr_read_get(h cx.Node, labels map[string]string) []string {
	mut out := []string{}
	for k in kr_keys(h) {
		d := kr_call('store-get-doc', [h, store_str(k)])
		if is_err_value(d) {
			out << '${labels[k] or { k }} ERR ${kr_err_code(d)}'
			continue
		}
		out << kr_value(d)
	}
	return out
}

fn kr_err_code(n cx.Node) string {
	if n.is_element() {
		for a in n.element().attrs {
			if a.name == 'code' {
				return cx.scalar_value_str_public(a.value)
			}
		}
	}
	return render_canonical(n)#[..80]
}

// the catalog summary, field by field (store_col_delta_test.v's cd_snap, its first half). It is
// the first read of a check: on a store whose kept state is not current it makes the visit.
fn kr_read_summary(h cx.Node, labels map[string]string) []string {
	c := store_sql_catalog_summary(h) or { return ['summary: ${err.msg()}'] }
	mut out := ['order ${c.order}']
	for t in c.order {
		out << '${t} cols ${c.cols[t] or { []string{} }} count ${c.counts[t] or { -1 }}'
		mut tv := map[string][]string{}
		if t in c.vals {
			tv = c.vals[t].clone()
		}
		mut tvk := tv.keys()
		tvk.sort()
		for col in tvk {
			out << '${t}.${col} vals ${tv[col] or { []string{} }}'
		}
		mut tp := map[string]int{}
		if t in c.present {
			tp = c.present[t].clone()
		}
		mut tpk := tp.keys()
		tpk.sort()
		for col in tpk {
			out << '${t}.${col} present ${tp[col] or { -1 }}'
		}
	}
	return out
}

fn kr_sql(h cx.Node, q string) string {
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-sql', [h, cx.mk_string(q)], mut env) or {
		return 'error: ${err}'
	}
	return render_canonical(r)
}

// the statements over each root table (a name a document's root has; the summary also names
// the child elements' tables, which no list is kept for): SELECT *, count(*), and a sum over
// orders — answered from the kept column lists on a store that keeps them
fn kr_read_col_list(h cx.Node, labels map[string]string) []string {
	c := store_sql_catalog_summary(h) or { return ['summary: ${err.msg()}'] }
	mut roots := map[string]bool{}
	for k in kr_keys(h) {
		n := kr_node(h, k)
		if n.is_element() {
			roots[n.element().name] = true
		}
	}
	mut out := []string{}
	for t in c.order {
		if t !in roots || !store_colscan_ident(t) {
			continue
		}
		out << '${t}: ${kr_sql(h, 'SELECT * FROM ${t}')}'
		out << '${t}: ${kr_sql(h, 'SELECT count(*) FROM ${t}')}'
	}
	out << kr_sql(h, 'SELECT count(*) AS n, sum(total) AS t FROM orders')
	return out
}

fn kr_read_source(h cx.Node, labels map[string]string) []string {
	mut out := []string{}
	for p in ['//orders', '//item'] {
		s := store_source_cached(h, p) or { cx.mk_string('no source') }
		out << '${p} => ${kr_label(labels, render_canonical(s))}'
	}
	return out
}

// each key's node through the doc-cache (store_doc_node_read keeps it)
fn kr_read_node(h cx.Node, labels map[string]string) []string {
	ms := kr_ms(h)
	mut out := []string{}
	for k in kr_keys(h) {
		n := store_doc_node_read(ms, k) or {
			out << 'node ${k}: ${err.msg()}'
			continue
		}
		out << kr_canon(n)
	}
	return out
}

// the element with each text item a string, as code builds a [query …]
fn kr_strings(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			items << kr_strings(it)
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

// the documents a search answers (doc-id labelled, the score left out: a kept index and a
// fresh one score on their own corpus statistics), sorted
fn kr_read_ft(h cx.Node, labels map[string]string) []string {
	mut out := []string{}
	for t in kr_terms {
		r := ft_search_store([h, kr_strings(kr_parse('[query [term "${t}"]]')), cx.mk_int(-1)]) or {
			out << 'ft ${t}: no answer'
			continue
		}
		mut docs := []string{}
		if r.is_element() {
			for it in r.element().items {
				if it.is_element() && it.element().name == 'result' {
					docs << kr_label(labels, sw_attr(it.element(), 'doc-id'))
				}
			}
		} else {
			docs << kr_label(labels, render_canonical(r))
		}
		docs.sort()
		out << 'ft ${t} => ${docs}'
	}
	return out
}

// the rows (document, payload) of a store-query, or its error value
fn kr_query(h cx.Node, labels map[string]string, path string) string {
	r := kr_call('store-query', [h, store_str(path)])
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
	return '${path} => ${kr_label(labels, '[${rows.join(' | ')}]')}'
}

fn kr_read_range(h cx.Node, labels map[string]string) []string {
	mut out := kr_prices.map(kr_query(h, labels, '//line[= \$_@price ${it}]'))
	out << kr_query(h, labels, '//line[> \$_@price 50]')
	return out
}

fn kr_read_name(h cx.Node, labels map[string]string) []string {
	return ['//tag', '//line'].map(kr_query(h, labels, it))
}

fn kr_read_spatial(h cx.Node, labels map[string]string) []string {
	return kr_points.map(kr_query(h, labels, '//place/point[\$geo:within-bbox \$_ [bbox [min-lat ${it - 5.0}] [max-lat ${it +
		5.0}] [min-lon ${it - 5.0}] [max-lon ${it + 5.0}]]]'))
}

fn kr_read_triple(h cx.Node, labels map[string]string) []string {
	mut out := []string{}
	mut qs := kr_terms.map('[t s=${it}]')
	qs << '[t p=is]'
	for q in qs {
		r := graph_match_store([h, kr_parse(q)]) or {
			out << 'match-store ${q}: no answer'
			continue
		}
		out << 'match-store ${q} => ${kr_label(labels, render_canonical(r))}'
	}
	return out
}

// ---------------------------------------------------------------- the field registry

// each MemStore field that holds kept / derived state, and the registry readers that read it
const kept_states = {
	// the documents themselves: the order the fresh store is built in
	'docs':            'count,get'
	'doc_order':       'count,get'
	'blob_kind':       'count'
	'aliases':         'count'
	'alias_order':     'count'
	'cold':            'count,get'
	'cold_dead':       'count'
	'cold_alias_dead': 'count'
	'cold_unheaded':   'count'
	// a journal's first-touch read of the cold stack off the op-lock (cx-private#2037 W2)
	'cold_memo':       'count'
	'obj_roots':       'count,get'
	'obj_sink':        'get'
	'obj_cache':       'get'
	'obj_pack':        'get'
	'obj_backend':     'get'
	// store.md §11.1: a table document's column digests and files, by document key
	'tc_loaded':       'get'
	'tc_digest':       'get'
	'tc_whole':        'get'
	'tc_mem':          'get'
	// the SQL path's kept state (#93, #108, #109)
	'sql_cat':         'summary'
	'col_cache':       'col-list'
	'col_stand':       'summary,col-list'
	// the doc-cache (store.md §6.5d)
	'doc_cache':       'doc-cache-source,doc-cache-node'
	// the indexes, and the trees their follows share (#57, #59, #60)
	'ft_ix':           'ft'
	'range_ix':        'range'
	'name_ix':         'name'
	'spatial_ix':      'spatial'
	'triple_ix':       'triple'
	'doc_memo_key':    'ft,range,name,spatial,triple'
	'doc_memo':        'ft,range,name,spatial,triple'
	'fresh':           'ft,range,name,spatial,triple'
}

// every other MemStore field, by what it is: none holds a document's derived value by key
const kr_not_kept = {
	'open options and identity':                                 'placed placed_h placed_seen group_served url alias_res backend encoding compression read_only is_open model root declared_consistency replica_role durability flush_interval_ms gather_max_ns enc_key_id lazy_objects col_warm'
	'locks and their counters':                                  'op_lock op_jl open_count closing_ids close_sealing lock_owner lock_depth lock_waiters lock_last lock_key lock_t0 visit_lock ap_t ap_take lock_rel wl_mark gs_on gs_in_ns lock_ra0 lock_ra1'
	'flush, checkpoint and log bookkeeping (positions, no values)': 'log_records compactions refs_delta refs_gen refs_floor ckpt_job bg_ckpt ckpt_defer ckpt_due seal_job cold_cap doc_scanned alias_dirty has_removals doc_over_dirty doc_removed alias_removed alias_scanned flush_hold flush_dirty cold_dead_dirty cold_alias_dead_dirty obj_flushed s3_refs remote bg_flush batch_level batch_noted job_level job_noted next_level next_set level_pinned pinned_level manifest_made gc_staged gc_state refs_crc pack_seal obj_pack_enc doc_manifested alias_manifested manifest_log rec_log fail_flush_once append_held append_commit held_owed fold_running held_recs batch_frame olp_from fold_quiet_ns ckpt_sweeps mp_path mp_root lead_full bg1_owed bg1_err'
	'the lineage (history of acts, never a current value)':      'advances adv_pos adv_floor adv_refs feed_boot lineage_path lineage_active lineage_records lineage_pend lin_defer lin_defer_from lin_drain lin_drain_buf lin_enc lineage_log lin_cold lin_memo lin_gen lin_merge lin_merge_hold lin_merge_min lin_sweep_th lin_sweep_on lin_sweep_paths lin_sweeps lin_listed lin_lists lineage_gen lineage_seq feed_key lineage_tail'
	'erase bookkeeping (authority, read by the order)':          'erased erased_order erased_roots erased_dirty erased_manifested erased_lazy'
	'what an s3 subtree open did not read (alias name hash -> key from the store\'s own records; no value derived from a document)': 'names_lazy names_lazy_order names_lazy_known'
	'work buffers of one call':                                  'put_lists put_alloc_on put_alloc_ph put_alloc_tid put_alloc_mark put_alloc_sub bulk_gc_term jrn_gc_floor post_unlock'
	'the put-docs worker pool (threads and their job slots; cx-platform-store#99 P5): no value derived from a document outlives the call': 'put_pool'
	'working memory reused from flush to flush / checkpoint to checkpoint (cx-private#2037 P22X gd_buf, P23X ck_*): rewritten before each use, never read as a value': 'gd_buf ck_eb ck_docs ck_als ck_lin'
	'generation counters the kept states compare':               'order_epoch root_gen'
	'counters read by tests and diagnostics':                    'doc_loads iter_docs_calls doc_texts col_listed col_lists'
	'a replication group\'s deleted set on this voter (cx-group/ aliases, addresses and indexes, no document value; cx-platform-store#185)': 'grp_del'
	'gauges re-walked on a (doc count, object count) fingerprint': 'graph_stats_docs graph_stats_objects graph_logical graph_distinct'
	'the columnar backend (its own parts, not this store kind)':  'columnar_pushdown columnar_delta_recs columnar_delta_level col columnar_s3 columnar_s3_key columnar_s3_endpoint columnar_s3_bucket columnar_cache columnar_schema'
	'a content-addressed hint (cx-platform-fabric#36 L1): payload address -> its serialized byte count, a function of the address; a fresh store, a reopen or an erase reads 0 and fabric then writes the event for bytes= as before': 'pay_bytes'
	'visibility: keyed by class addresses (hashes of a projection), never by a live key; an erase drops them': 'vis vis_on vis_derived vis_links vis_objs vis_roots vis_gen vis_objs_gen'
}

fn test_kept_registry_every_field_is_classified() {
	mut fields := []string{}
	$for f in MemStore.fields {
		fields << f.name
	}
	readers := kr_readers().map(it.name)
	mut not_kept := map[string]string{}
	for why, names in kr_not_kept {
		for n in names.fields() {
			assert n !in not_kept, '${n} is listed twice'
			assert n !in kept_states, '${n} is listed as kept and as not kept'
			not_kept[n] = why
		}
	}
	mut faults := []string{}
	for f in fields {
		if rs := kept_states[f] {
			for r in rs.split(',') {
				if r !in readers {
					faults << 'kept state ${f}: its reader "${r}" is not in the registry'
				}
			}
		} else if f !in not_kept {
			faults << 'field ${f}: neither kept (with its reader) nor not kept (with the reason)'
		}
	}
	for n, _ in kept_states {
		if n !in fields {
			faults << 'kept list names ${n}: MemStore has no such field'
		}
	}
	for n, _ in not_kept {
		if n !in fields {
			faults << 'not-kept list names ${n}: MemStore has no such field'
		}
	}
	println('KEPT-REGISTRY fields ${fields.len}: kept ${kept_states.len}, not kept ${not_kept.len}, readers ${readers.len} ${readers}, faults ${faults.len}')
	for l in faults {
		println('KEPT-REGISTRY FAULT ${l}')
	}
	assert faults.len == 0, faults.join('\n')
}

// ---------------------------------------------------------------- the sequences

// a deterministic sequence (no clock, no global rand): a 32-bit LCG
struct KrRand {
mut:
	s u32
}

fn (mut r KrRand) next(n int) int {
	r.s = r.s * 1664525 + 1013904223
	return int((r.s >> 8) % u32(n))
}

const kr_kinds = ['put', 'delete', 'replace', 'checkpoint', 'reopen', 'swap']
// the drawn steps' weights, in kr_kinds' order (out of their sum)
const kr_weights = [5, 3, 3, 2, 1, 2]
const kr_seeds = [u32(20261203), 1110509, 117]
const kr_steps = 40

@[heap]
struct KrRun {
	seed  u32
	url   string
	floor int
mut:
	h       cx.Node // the writer: every step is checked on it
	ro      cx.Node // a read-only handle of the same root with its own kept state: checked at a swap
	step    int
	next_id int = 1000
	kinds   map[string]int
	unequal []string
	visits  []string
	first   map[string]string // reader -> the first step it read UNEQUAL at
}

fn (mut r KrRun) id() int {
	r.next_id++
	return r.next_id
}

// one check of the handle `h` after a step: every reader against the same reader on a store
// opened fresh on h's documents; the visits the reads made, held to the step kind's bound, and
// +0 on the statement after
fn (mut r KrRun) check(h cx.Node, who string, kind string) {
	tag := '${r.seed} step ${r.step} ${kind.to_upper()}${who}'
	sw := time.new_stopwatch()
	v0 := kr_visits(h)
	labels := kr_labels(h)
	mut got := map[string][]string{}
	mut by := []string{}
	for rd in kr_readers() {
		pre := kr_probe_pre(h)
		va := kr_visits(h)
		got[rd.name] = rd.read(h, labels)
		if kr_visits(h) > va {
			by << '${rd.name} +${kr_visits(h) - va}'
			println('KR-PROBE ${tag} ${rd.name} +${kr_visits(h) - va}: ${pre} | visit tried ${kr_probe_tried(h)}')
		}
	}
	v1 := kr_visits(h)
	kr_read_summary(h, labels)
	kr_read_col_list(h, labels)
	v2 := kr_visits(h)
	t_kept := sw.elapsed().milliseconds()
	f := kr_fresh(h, 'mem://kr-fresh-${r.seed}-${r.step}${who.replace(' ', '-')}-${os.getpid()}')
	t_fresh := sw.elapsed().milliseconds()
	flabels := kr_labels(f)
	mut bad := []string{}
	for rd in kr_readers() {
		want := rd.read(f, flabels)
		have := got[rd.name]
		mut diff := ''
		n := if have.len < want.len { have.len } else { want.len }
		for i in 0 .. n {
			if have[i] != want[i] {
				diff = '${have[i]} | ${want[i]}'
				break
			}
		}
		if diff == '' && have.len != want.len {
			diff = 'kept ${have.len} lines | fresh ${want.len} lines'
		}
		if diff == '' {
			println('KEPT-REGISTRY ${tag} ${rd.name} EQUAL')
			continue
		}
		line := 'KEPT-REGISTRY ${tag} ${rd.name} UNEQUAL: ${diff#[..700]}'
		println(line)
		bad << rd.name
		r.unequal << line
		if rd.name !in r.first {
			r.first[rd.name] = 'step ${r.step} ${kind}${who}'
		}
	}
	kr_call('store-close', [f])
	bound := if kind in ['replace', 'reopen', 'swap'] { 1 } else { 0 }
	// the cost side: each read over the bound is a fault, asserted in test_kept_registry_sequences
	// (cx-platform-store#127's last GREEN)
	if kind != 'start' && v1 - v0 > bound {
		line := 'KEPT-REGISTRY visits ${tag} +${v1 - v0} (bound +${bound})'
		println(line)
		r.visits << line
	}
	if v2 != v1 {
		line := 'KEPT-REGISTRY visits ${tag} the statement after +${v2 - v1} (bound +0)'
		println(line)
		r.visits << line
	}
	println('KEPT-REGISTRY ${tag}: keys ${labels.len}, ${t_kept}/${t_fresh}/${sw.elapsed().milliseconds()} ms, visits +${v1 - v0} ${by} then +${v2 - v1}, stand ${kr_probe_stand(kr_ms(h))}, ${if bad.len == 0 {
		'EQUAL'
	} else {
		'UNEQUAL ${bad}'
	}}')
}

// a root no live key holds: the document put, its root copied, the document deleted (its
// objects stay), as store_col_cache_test.v's co_spare_root makes it
fn kr_spare_root(h cx.Node, doc cx.Node) []u8 {
	k := kr_put(h, doc)
	mut ms := kr_ms(h)
	store_lock_enter(mut ms)
	rt := (store_root(ms, k) or { panic('no root of ${k}') }).clone()
	store_lock_exit(mut ms)
	kr_delete(h, k)
	return rt
}

fn kr_kind_of(h cx.Node, key string) int {
	d := store_doc_node(kr_ms(h), key) or { panic('node ${key}: ${err.msg()}') }
	if !d.is_element() {
		return 3
	}
	return match d.element().name {
		'orders' { 0 }
		'customers' { 1 }
		else { 2 }
	}
}

fn (mut r KrRun) w_put(mut g KrRand) string {
	n := g.next(3) + 1
	mut ks := []int{}
	for _ in 0 .. n {
		k := g.next(4)
		ks << k
		kr_put(r.h, kr_doc(k, r.id()))
	}
	return 'x${n} kinds ${ks}'
}

// a hot or a cold key (after a checkpoint most keys are cold; a put makes a hot one)
fn (mut r KrRun) w_delete(mut g KrRand) string {
	ms := kr_ms(r.h)
	hot := g.next(2) == 0
	mut ks := kr_keys(r.h).filter(it != kr_named && (it in ms.obj_roots) == hot)
	if ks.len == 0 {
		kr_put(r.h, kr_doc(g.next(4), r.id()))
		ks = kr_keys(r.h).filter(it != kr_named && (it in ms.obj_roots) == hot)
	}
	if ks.len == 0 {
		ks = kr_keys(r.h).filter(it != kr_named)
	}
	k := ks[g.next(ks.len)]
	tier := if k in ms.obj_roots { 'hot' } else { 'cold' }
	before := kr_probe_gone(ms, k)
	kr_delete(r.h, k)
	after := if ms.col_stand == unsafe { nil } {
		'none'
	} else {
		'kept(gone ${ms.col_stand.gone.len})'
	}
	return '${tier} | probe: ${before} -> stand after the delete ${after}'
}

// #127 F2c: before a delete, the standing visit (kr_probe_stand) and what the next catch-up's
// refill will need of it for `key` (ColStand.refill): whether the key gave one of a column's
// first 64 values, and for each table that value is a first of, the fill refill reads
// (fill_of: kept, standing, no duplicates)
fn kr_probe_gone(ms &MemStore, key string) string {
	if ms.col_stand == unsafe { nil } {
		return 'stand none'
	}
	st := ms.col_stand
	mut stand := kr_probe_stand(ms)
	if st.v.cat == unsafe { nil } {
		return 'stand ${stand}, no cat'
	}
	cat := st.v.cat
	id := col_key_id(key)
	idx := ms.doc_order.index(key)
	if idx < 0 && (key in ms.obj_roots || key in ms.docs) {
		stand += ' [a live key outside the order]'
	}
	ord := cat.firsts[id] or { return 'stand ${stand}, not a first${if cat.unkeyed { ', unkeyed' } else { '' }}' }
	mut tables := []string{}
	for t, m in cat.fords {
		for _, fs in m {
			if ord in fs && t !in tables {
				tables << t
			}
		}
	}
	for t, f in cat.tfirst {
		if f == ord && t !in tables {
			tables << t
		}
	}
	tables.sort()
	mut fills := []string{}
	for t in tables {
		mut what := 'no fill'
		for f in st.v.fills {
			if f.name == t {
				what = '${if f.ok { 'ok' } else { 'dropped' }}${if f.standing { '' } else { ',not standing' }}${if f.dups { ',dups' } else { '' }}'
			}
		}
		fills << '${t}:${what}'
	}
	return 'stand ${stand}, a first (cc ${if st.cc == unsafe { nil } { 'nil' } else { 'kept' }}) of ${fills}'
}

// a live key — a document address or the named ref, hot or cold — advanced to the root of a
// document no key holds (mostly one of its own kind, one in five another kind: the table set
// changes), then made durable as the refs-set verbs make it (store_persist)
fn (mut r KrRun) w_replace(mut g KrRand) string {
	ks := kr_keys(r.h)
	k := if g.next(4) == 0 && kr_named in ks { kr_named } else { ks[g.next(ks.len)] }
	kind := if g.next(5) == 0 { g.next(4) } else { kr_kind_of(r.h, k) }
	mut ms := kr_ms(r.h)
	tier := if k == kr_named {
		'named'
	} else if k in ms.obj_roots {
		'hot'
	} else {
		'cold'
	}
	rt := kr_spare_root(r.h, kr_doc(kind, r.id()))
	store_lock_enter(mut ms)
	store_ref_advance_local(mut ms, k, rt)
	store_lock_exit(mut ms)
	store_persist(mut ms) or { panic('persist: ${err.msg()}') }
	return tier
}

// a refs checkpoint now (store_col_delta_test.v's): the flush, the background job joined, else
// a synchronous one
fn kr_checkpoint(h cx.Node) {
	mut ms := kr_ms(h)
	before := voidptr(ms.cold)
	store_lock_enter(mut ms)
	store_cxpack_flush(mut ms) or { panic('flush: ${err.msg()}') }
	store_ckpt_join(mut ms)
	if voidptr(ms.cold) == before {
		store_cxpack_checkpoint_mode(mut ms, false) or { panic('checkpoint: ${err.msg()}') }
	}
	store_lock_exit(mut ms)
}

fn (mut r KrRun) reopen() {
	mut m := kr_ms(r.h)
	store_persist(mut m) or { panic('persist: ${err.msg()}') }
	kr_call('store-close', [r.h])
	r.h = kr_open(r.url, false)
	mut m2 := kr_ms(r.h)
	m2.refs_floor = r.floor
}

// the read-only handle's view re-taken as jrn_head_fresh re-takes it (stdlib_journal.v): the
// writer's state made durable, a read-only open of the root, store_swap_read_view under the
// handle's lock, the scratch handle closed
fn (mut r KrRun) swap() {
	mut wms := kr_ms(r.h)
	store_persist(mut wms) or { panic('persist: ${err.msg()}') }
	caps_set_all()
	scratch := store_open_impl(r.url, '', '', true, true, map[string]string{})
	assert !is_err_value(scratch), 'read-only open: ${render_canonical(scratch)}'
	mut fresh := kr_ms(scratch)
	mut ms := kr_ms(r.ro)
	store_lock_enter(mut ms)
	store_swap_read_view(mut ms, mut fresh)
	store_lock_exit(mut ms)
	kr_call('store-close', [scratch])
}

// one seeded sequence: a cxpack store with the floor lowered, seeded with documents of the four
// kinds and a named ref, checkpointed; a read-only handle of its root; then kr_steps steps — the
// first six one of each kind, the rest drawn by kr_weights
fn kr_run(seed u32) &KrRun {
	base := os.join_path(os.temp_dir(), 'cx_kr_${seed}_${os.getpid()}')
	os.rmdir_all(base) or {}
	mut r := &KrRun{
		seed:  seed
		url:   'file://${base}/s'
		floor: 12
	}
	r.h = kr_open(r.url, false)
	mut ms := kr_ms(r.h)
	ms.refs_floor = r.floor
	for i in 0 .. 16 {
		kr_put(r.h, kr_doc(i % 4, r.id()))
	}
	rt := kr_spare_root(r.h, kr_item_doc(r.id()))
	store_lock_enter(mut ms)
	store_ref_advance_local(mut ms, kr_named, rt)
	store_lock_exit(mut ms)
	store_persist(mut ms) or { panic('persist: ${err.msg()}') }
	kr_checkpoint(r.h)
	store_persist(mut ms) or { panic('persist: ${err.msg()}') }
	r.ro = kr_open(r.url, true)
	r.check(r.h, '', 'start')
	r.check(r.ro, ' (read-only)', 'start')
	mut g := KrRand{
		s: seed
	}
	mut total := 0
	for w in kr_weights {
		total += w
	}
	println('KEPT-REGISTRY seed ${seed}: ${kr_steps} steps, weights ${kr_kinds} ${kr_weights}')
	for s in 0 .. kr_steps {
		r.step = s + 1
		mut kind := ''
		if s < kr_kinds.len {
			kind = kr_kinds[(s + int(seed % 6)) % kr_kinds.len]
		} else {
			mut x := g.next(total)
			for i, w in kr_weights {
				if x < w {
					kind = kr_kinds[i]
					break
				}
				x -= w
			}
		}
		what := match kind {
			'put' { r.w_put(mut g) }
			'delete' { r.w_delete(mut g) }
			'replace' { r.w_replace(mut g) }
			'checkpoint' {
				kr_checkpoint(r.h)
				''
			}
			'reopen' {
				r.reopen()
				''
			}
			else {
				r.swap()
				''
			}
		}
		println('KEPT-REGISTRY ${seed} step ${r.step} ${kind.to_upper()} ${what}')
		r.kinds[kind] = (r.kinds[kind] or { 0 }) + 1
		if kind == 'swap' {
			r.check(r.ro, ' (read-only)', kind)
		}
		r.check(r.h, '', kind)
	}
	kr_call('store-close', [r.ro])
	kr_call('store-close', [r.h])
	os.rmdir_all(base) or {}
	return r
}

// ---------------------------------------------------------------- the visit probe (#127 F2a)
// cx-platform-store#127 F2a (test only): before a read, what kept column state the read will
// find and why it misses. The standing visit (col_stand) as the read's catch-up will judge it
// (store_col_catch_up's drop conditions, read without running it), then — after that catch-up,
// which the read makes first anyway — the summary's (sql_cat) and each kept list's (col_cache
// srcs) document set against the store's (store_doc_set), field by field (DocSet.same_set: the
// cold pointer, root_gen, the dead keys, the hot keys). Printed by check() when a read visits:
// 'KR-PROBE <seed> step <n> <KIND> <reader> +<v>: stand … | summary … | lists … | visit tried …'.

fn kr_set_diff(a DocSet, b DocSet) string {
	mut d := []string{}
	if voidptr(a.cold) != voidptr(b.cold) {
		d << 'cold'
	}
	if a.gen != b.gen {
		d << 'gen ${a.gen}->${b.gen}'
	}
	if a.dead != b.dead {
		d << 'dead ${a.dead.len}->${b.dead.len}'
	}
	if a.hot != b.hot {
		pre := a.hot.len <= b.hot.len && b.hot[..a.hot.len] == a.hot
		d << 'hot ${a.hot.len}->${b.hot.len}${if pre { ' (a prefix)' } else { '' }}'
	}
	return if d.len == 0 { 'same' } else { d.join(',') }
}

// the standing visit as store_col_catch_up will judge it
fn kr_probe_stand(ms &MemStore) string {
	if ms.col_stand == unsafe { nil } {
		return 'none'
	}
	st := ms.col_stand
	mut why := []string{}
	if voidptr(ms.cold) != voidptr(st.cold) {
		why << 'cold'
	}
	if ms.order_epoch != st.epoch {
		why << 'epoch ${st.epoch}->${ms.order_epoch}'
	}
	if ms.doc_order.len < st.applied {
		why << 'order ${st.applied}->${ms.doc_order.len}'
	}
	if st.cc != ms.col_cache {
		why << 'cc'
	}
	if st.v.cat == unsafe { nil } {
		why << 'no cat'
	} else if st.v.cat != ms.sql_cat {
		why << 'cat not the kept summary'
	}
	if why.len > 0 {
		return 'DROP(${why.join(',')})'
	}
	fills := st.v.fills.filter(it.ok).len
	return 'ok(applied ${st.applied}/${ms.doc_order.len}, gone ${st.gone.len}, fills ${fills}/${st.v.fills.len}, set ${kr_set_diff(st.set,
		store_doc_set(ms))})'
}

fn kr_probe_pre(h cx.Node) string {
	ms := kr_ms(h)
	if ms.col_cache == unsafe { nil } {
		return 'no col cache'
	}
	stand := kr_probe_stand(ms)
	store_col_catch_up(ms, false)
	k0 := store_doc_set(ms)
	cat := if ms.sql_cat == unsafe { nil } { 'none' } else { kr_set_diff(ms.sql_cat.set, k0) }
	cc := unsafe { ms.col_cache }
	mut same := 0
	mut miss := []string{}
	mut paths := cc.srcs.keys()
	paths.sort()
	for p in paths {
		e := cc.srcs[p]
		d := kr_set_diff(e.set, k0)
		if d == 'same' {
			same++
		} else {
			miss << '${p}${if e.full { '' } else { '(scan)' }}:${d}'
		}
	}
	after := if ms.col_stand == unsafe { nil } { 'none' } else { 'kept' }
	return 'stand ${stand} -> ${after} | summary ${cat} | lists ${same} same${if miss.len > 0 {
		', ' + miss.join(' ')
	} else {
		''
	}}'
}

fn kr_probe_tried(h cx.Node) []string {
	ms := kr_ms(h)
	return if ms.col_cache == unsafe { nil } { []string{} } else { ms.col_cache.tried.clone() }
}

// one probe case: `act` on h, then the summary and col-list readers, each a cause line when it
// visits ('KR-PROBE-CASE <case> <reader> +<v>: …'); the visits the case made, summed
fn kr_probe_case(h cx.Node, name string, act fn (cx.Node)) ?int {
	act(h)
	labels := kr_labels(h)
	mut total := 0
	for rd in kr_readers() {
		if rd.name !in ['summary', 'col-list'] {
			continue
		}
		pre := kr_probe_pre(h)
		va := kr_visits(h)
		rd.read(h, labels)
		dv := kr_visits(h) - va
		total += dv
		println('KR-PROBE-CASE ${name} ${rd.name} +${dv}: ${pre}${if dv > 0 {
			' | visit tried ' + kr_probe_tried(h).str()
		} else {
			''
		}}')
	}
	println('KR-PROBE-CASE ${name}: visits +${total}')
	if total == 0 {
		return none
	}
	return total
}

// a cxpack store of `docs` (kind list), checkpointed, its summary and columns read once
fn kr_probe_store(tag string, kinds []int) (cx.Node, string) {
	base := os.join_path(os.temp_dir(), 'cx_krp_${tag}_${os.getpid()}')
	os.rmdir_all(base) or {}
	h := kr_open('file://${base}/s', false)
	mut ms := kr_ms(h)
	ms.refs_floor = 12
	for i, k in kinds {
		kr_put(h, kr_doc(k, 500 + i))
	}
	kr_checkpoint(h)
	kr_read_summary(h, map[string]string{})
	kr_read_col_list(h, map[string]string{})
	return h, base
}

fn kr_probe_close(h cx.Node, base string) {
	kr_call('store-close', [h])
	os.rmdir_all(base) or {}
}

// #127 F2a's three cases on a minimal store, one cause line each. Cases (i), (ii), (iv), (v) are
// held to +0 (#127 F2b: a table document — a document that is not an element — names no table, so the
// cache's visit and the catch-up skip it); (iii) is printed (in its bound, +1)
fn test_kept_visit_probe_cases() {
	mut over := []string{}
	// (i) a plain put on a store holding a table document, and the same put without one
	for with_table in [false, true] {
		tag := if with_table { 'table' } else { 'notable' }
		h, base := kr_probe_store('put-${tag}', if with_table { [0, 1, 3, 0] } else { [0, 1, 2, 0] })
		c1 := '(i) put on a store ${if with_table { 'with' } else { 'without' }} a table document'
		if v := kr_probe_case(h, c1, fn (h cx.Node) {
			kr_put(h, kr_doc(0, 901))
		}) {
			over << '${c1} +${v}'
		}
		c2 := '(i) a table document put on a store ${if with_table { 'with' } else { 'without' }} one'
		if v := kr_probe_case(h, c2, fn (h cx.Node) {
			kr_put(h, kr_doc(3, 902))
		}) {
			over << '${c2} +${v}'
		}
		kr_probe_close(h, base)
	}
	// (ii) a hot delete (a key put since the checkpoint), then a cold one — on a store without
	// a table document and on one holding one
	for with_table in [false, true] {
		h, base := kr_probe_store('delete-${with_table}', if with_table {
			[0, 1, 3, 0, 1, 2]
		} else {
			[0, 1, 2, 0, 1, 2]
		})
		println('KR-PROBE-CASE (ii) a store ${if with_table { 'with' } else { 'without' }} a table document')
		kr_put(h, kr_doc(0, 903))
		kr_read_summary(h, map[string]string{})
		kr_read_col_list(h, map[string]string{})
		w := if with_table { 'with' } else { 'without' }
		if v := kr_probe_case(h, '(ii) hot delete, ${w} a table document', fn (h cx.Node) {
			ms := kr_ms(h)
			ks := kr_keys(h).filter(it in ms.obj_roots)
			assert ks.len > 0, 'no hot key'
			kr_delete(h, ks.last())
		}) {
			over << '(ii) hot delete, ${w} a table document +${v}'
		}
		if v := kr_probe_case(h, '(ii) cold delete, ${w} a table document', fn (h cx.Node) {
			ms := kr_ms(h)
			ks := kr_keys(h).filter(it !in ms.obj_roots)
			assert ks.len > 0, 'no cold key'
			kr_delete(h, ks[0])
		}) {
			over << '(ii) cold delete, ${w} a table document +${v}'
		}
		kr_probe_close(h, base)
	}
	// (iii) a replace on a store with two root tables (orders, customers): a key advanced to a
	// spare root of its own kind
	{
		h, base := kr_probe_store('replace', [0, 1, 0, 1])
		_ := kr_probe_case(h, '(iii) replace, two root tables', fn (h cx.Node) {
			k := kr_keys(h)[0]
			rt := kr_spare_root(h, kr_doc(kr_kind_of(h, k), 904))
			mut ms := kr_ms(h)
			store_lock_enter(mut ms)
			store_ref_advance_local(mut ms, k, rt)
			store_lock_exit(mut ms)
			store_persist(mut ms) or { panic('persist: ${err.msg()}') }
		}) or { 0 }
		kr_probe_close(h, base)
	}
	// (iv) #127 F2c N1a: a cold delete of a document that gave a first value of a table the
	// visit keeps no fill for (an item's nested [line] / [t])
	{
		h, base := kr_probe_store('n1a', [2, 2, 0, 1])
		c := '(iv) cold delete of an item document (a first of its nested tables)'
		if v := kr_probe_case(h, c, fn (h cx.Node) {
			ks := kr_keys(h).filter(kr_kind_of(h, it) == 2)
			println('KR-PROBE-CASE (iv) ${kr_probe_gone(kr_ms(h), ks[0])}')
			kr_delete(h, ks[0])
		}) {
			over << '${c} +${v}'
		}
		kr_probe_close(h, base)
	}
	// (v) #127 F2c N1b: the delete of a cold key a replace advanced (its root hot, its place in
	// the order cold)
	{
		h, base := kr_probe_store('n1b', [0, 1, 0, 1])
		k := kr_keys(h)[0]
		rt := kr_spare_root(h, kr_doc(0, 905))
		mut ms := kr_ms(h)
		store_lock_enter(mut ms)
		store_ref_advance_local(mut ms, k, rt)
		store_lock_exit(mut ms)
		store_persist(mut ms) or { panic('persist: ${err.msg()}') }
		kr_read_summary(h, map[string]string{})
		kr_read_col_list(h, map[string]string{})
		c := '(v) delete of a key a replace advanced'
		if v := kr_probe_case(h, c, fn [k] (h cx.Node) {
			println('KR-PROBE-CASE (v) ${kr_probe_gone(kr_ms(h), k)}')
			kr_delete(h, k)
		}) {
			over << '${c} +${v}'
		}
		kr_probe_close(h, base)
	}
	assert over.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127 F2b / F2c: a put / delete visits: ${over}'
}

// #127 F2b (design-store111c 14:29 ET 12-03): a document that is not an element but holds one at
// depth ({a: [orders …]}) can answer `//orders` rows through the evaluator, so the cache's visit
// may not skip it: the column-cached store answers SELECT * / count(*) and the catalog summary as
// a store with no column cache does — first read (the visit), again (the kept lists), and after
// a put (the catch-up)
fn test_kept_map_document_holding_an_element_reads_as_the_uncached_store() {
	base := os.join_path(os.temp_dir(), 'cx_krm_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	h := kr_open('file://${base}/s', false)
	caps_set_all()
	u := store_open_impl('mem://kr-map-${os.getpid()}', '', '', false, true, map[string]string{})
	assert !is_err_value(u), 'open: ${render_canonical(u)}'
	nested := cx.mk_map([cx.mk_entry('a', kr_order_doc(9001)), cx.mk_entry('n', cx.mk_int(1))])
	docs := [kr_order_doc(1), kr_customer_doc(2), nested, kr_order_doc(3), kr_table_doc(4)]
	for d in docs {
		kr_put(h, d)
		kr_put(u, d)
	}
	qs := ['SELECT * FROM orders', 'SELECT count(*) AS n, sum(total) AS t FROM orders']
	mut bad := []string{}
	for pass in ['first', 'again', 'after a put'] {
		if pass == 'after a put' {
			kr_put(h, kr_order_doc(5))
			kr_put(u, kr_order_doc(5))
		}
		for q in qs {
			a := kr_sql(h, q)
			b := kr_sql(u, q)
			println('KR-MAP-DOC ${pass} ${q}: ${if a == b { 'EQUAL' } else { 'UNEQUAL' }}: ${a#[..200]} | ${b#[..200]}')
			if a != b {
				bad << '${pass} ${q}'
			}
		}
		sa := kr_read_summary(h, map[string]string{})
		sb := kr_read_summary(u, map[string]string{})
		println('KR-MAP-DOC ${pass} summary: ${if sa == sb { 'EQUAL' } else { 'UNEQUAL' }}')
		if sa != sb {
			bad << '${pass} summary'
		}
	}
	kr_call('store-close', [h])
	kr_call('store-close', [u])
	assert bad.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127 F2b: a map document holding an element: ${bad}'
}

fn test_kept_registry_sequences() {
	mut unequal := []string{}
	mut visits := []string{}
	mut kinds := map[string]int{}
	for seed in kr_seeds {
		r := kr_run(seed)
		mut counts := []string{}
		for k in kr_kinds {
			counts << '${k} ${r.kinds[k] or { 0 }}'
			kinds[k] = (kinds[k] or { 0 }) + (r.kinds[k] or { 0 })
		}
		println('KEPT-REGISTRY seed ${seed}: ${r.unequal.len} UNEQUAL, visit faults ${r.visits.len}, steps {${counts.join(', ')}}, first UNEQUAL ${r.first}')
		unequal << r.unequal
		visits << r.visits
	}
	println('KEPT-REGISTRY ${kr_readers().len} readers, ${kept_states.len} kept states, ${kr_seeds.len} seeds: ${unequal.len} UNEQUAL (steps put ${kinds['put'] or {
		0
	}} / delete ${kinds['delete'] or { 0 }} / replace ${kinds['replace'] or { 0 }} / checkpoint ${kinds['checkpoint'] or {
		0
	}} / reopen ${kinds['reopen'] or { 0 }} / swap ${kinds['swap'] or { 0 }}), visit faults ${visits.len}')
	assert unequal.len == 0, '${unequal.len} reads UNEQUAL to a fresh store, the first:\n${unequal#[..8].join('\n')}'
	for k in kr_kinds {
		assert (kinds[k] or { 0 }) > 0, 'no ${k} step'
	}
	println('KEPT-REGISTRY visit faults ${visits.len} (bound asserted: https://github.com/cx-home/cx-platform-store/issues/127)')
	assert visits.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127: ${visits.len} reads over the visit bound, the first:\n${visits#[..8].join('\n')}'
}

// #127 F2c / F2d guard (design-store111d 14:55 ET 12-03): a table may start at a document only
// for a name no earlier document holds at any depth. G1: an item holding a nested [customers …]
// with attributes, then root customers; G2: the same with the nested element carrying no
// attributes. The column-cached store answers SELECT * / count(*) FROM customers (after a
// statement over item, so the visit is not started for customers) and the catalog summary as a
// store with no column cache — first read, again, after a put of a third root customers, after
// the delete of the item document
fn test_kept_nested_name_first_then_root_reads_as_the_uncached_store() {
	mut bad := []string{}
	for g in ['G1', 'G2'] {
		base := os.join_path(os.temp_dir(), 'cx_krg_${g}_${os.getpid()}')
		os.rmdir_all(base) or {}
		h := kr_open('file://${base}/s', false)
		caps_set_all()
		u := store_open_impl('mem://kr-guard-${g}-${os.getpid()}', '', '', false, true,
			map[string]string{})
		assert !is_err_value(u), 'open: ${render_canonical(u)}'
		first := if g == 'G1' {
			'[item id=1 [customers id=9 name="x"]]'
		} else {
			'[item id=1 [customers "x"]]'
		}
		mut ik := ''
		for t in [first, '[customers id=1 name="a"]', '[customers id=2 name="b"]'] {
			k := kr_put(h, kr_parse(t))
			kr_put(u, kr_parse(t))
			if ik == '' {
				ik = k
			}
		}
		qs := ['SELECT * FROM item', 'SELECT * FROM customers',
			'SELECT count(*) AS n FROM customers']
		for pass in ['first', 'again', 'after a put', 'after the delete of the item document'] {
			if pass == 'after a put' {
				kr_put(h, kr_parse('[customers id=3 name="c"]'))
				kr_put(u, kr_parse('[customers id=3 name="c"]'))
			}
			if pass == 'after the delete of the item document' {
				kr_delete(h, ik)
				kr_delete(u, ik)
			}
			for q in qs {
				a := kr_sql(h, q)
				b := kr_sql(u, q)
				println('KR-GUARD ${g} ${pass} ${q}: ${if a == b { 'EQUAL' } else { 'UNEQUAL' }}: ${a#[..200]} | ${b#[..200]}')
				if a != b {
					bad << '${g} ${pass} ${q}'
				}
			}
			sa := kr_read_summary(h, map[string]string{})
			sb := kr_read_summary(u, map[string]string{})
			println('KR-GUARD ${g} ${pass} summary: ${if sa == sb { 'EQUAL' } else { 'UNEQUAL' }}')
			if sa != sb {
				bad << '${g} ${pass} summary'
			}
		}
		kr_call('store-close', [h])
		kr_call('store-close', [u])
		os.rmdir_all(base) or {}
	}
	assert bad.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127 F2c / F2d guard: ${bad}'
}

// #127 F2d (N2): an item document (nested elements) first, then root tables first met after it
// (orders, customers). The first reads (the summary, then one statement per root table) make ONE
// visit; a put then reads +0; a replace at most +1, and the statement after +0
fn test_kept_root_tables_after_a_nested_document_visit_once() {
	base := os.join_path(os.temp_dir(), 'cx_krp_n2_${os.getpid()}')
	os.rmdir_all(base) or {}
	h := kr_open('file://${base}/s', false)
	mut ms := kr_ms(h)
	ms.refs_floor = 12
	for i, k in [2, 0, 1, 0, 1] {
		kr_put(h, kr_doc(k, 600 + i))
	}
	kr_checkpoint(h)
	mut over := []string{}
	v0 := kr_probe_case(h, '(vi) first reads, root tables after an item document', fn (h cx.Node) {}) or {
		0
	}
	if v0 != 1 {
		over << '(vi) first reads +${v0} (bound +1)'
	}
	if v := kr_probe_case(h, '(vi) put after them', fn (h cx.Node) {
		kr_put(h, kr_doc(1, 690))
	}) {
		over << '(vi) put +${v}'
	}
	vr := kr_probe_case(h, '(vi) replace', fn (h cx.Node) {
		k := kr_keys(h).filter(kr_kind_of(h, it) == 0)[0]
		rt := kr_spare_root(h, kr_doc(0, 691))
		mut ms := kr_ms(h)
		store_lock_enter(mut ms)
		store_ref_advance_local(mut ms, k, rt)
		store_lock_exit(mut ms)
		store_persist(mut ms) or { panic('persist: ${err.msg()}') }
	}) or { 0 }
	if vr > 1 {
		over << '(vi) replace +${vr} (bound +1)'
	}
	if v := kr_probe_case(h, '(vi) the statement after the replace', fn (h cx.Node) {}) {
		over << '(vi) the statement after the replace +${v}'
	}
	kr_probe_close(h, base)
	assert over.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127 F2d: ${over}'
}

// #127 F2c (N1a refilled): a delete of the document that was the first of item, line and t (an
// item document) moves the three tables' first elements to the next item document — the
// summary lists them as a fresh store does (that document's walk order: item, line, t), after a
// cold and a hot delete, and the delete reads +0
fn test_kept_refilled_tables_keep_the_walk_order() {
	mut bad := []string{}
	for cold in [true, false] {
		tag := if cold { 'cold' } else { 'hot' }
		h, base := kr_probe_store('order-${tag}', if cold { [2, 2, 0, 1] } else { [0, 1] })
		if !cold {
			kr_put(h, kr_doc(2, 700))
			kr_put(h, kr_doc(2, 701))
			kr_read_summary(h, map[string]string{})
			kr_read_col_list(h, map[string]string{})
		}
		ks := kr_keys(h).filter(kr_kind_of(h, it) == 2)
		v := kr_probe_case(h, '(iv) ${tag} delete of the first item document, the order', fn [ks] (h cx.Node) {
			kr_delete(h, ks[0])
		}) or { 0 }
		if v > 0 {
			bad << '${tag} delete visits +${v}'
		}
		f := kr_fresh(h, 'mem://kr-order-${tag}-${os.getpid()}')
		a := kr_read_summary(h, map[string]string{})
		b := kr_read_summary(f, map[string]string{})
		println('KR-ORDER ${tag}: ${if a == b { 'EQUAL' } else { 'UNEQUAL' }}: ${a[0]} | ${b[0]}')
		if a != b {
			bad << '${tag} summary ${a[0]} | ${b[0]}'
		}
		kr_call('store-close', [f])
		kr_probe_close(h, base)
	}
	assert bad.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127 F2c refill order: ${bad}'
}

// #127 F2c (design-store111d 15:1x ET 12-03): the delete of a table's FIRST document refills the
// summary from the kept lists; tables, or columns of one table, whose new first document is the
// same one must stand in that document's own order, as a walk of the store lists them. T1: the
// second item document nests its tables in another order than the first; T2: the second orders
// document carries its attributes in another order. The column-cached store's summary and
// SELECT * equal a store's with no column cache before the delete, after it (visits +0), and
// after a put.
fn test_kept_first_document_delete_keeps_the_walk_order() {
	mut bad := []string{}
	mut cases := {
		'T1 nested tables in another order': ['[item id=1 [line qty=1 price=10] [t s="a" p="is" o="o1"]]',
			'[item id=2 [t s="b" p="is" o="o2"] [line qty=2 price=20]]', '[item id=3 [line qty=3 price=30] [t s="c" p="is" o="o3"]]']
		'T2 attributes in another order':    ['[orders id=1 total=5 paid=true]', '[orders paid=false total=7 id=2]',
			'[orders id=3 total=9 paid=true]']
	}
	// T3: 70 orders; the first (a first-value carrier) and the 65th (none until the first is
	// gone) are deleted before a read — the refill reads no row of a document deleted with it
	cases['T3 a first row and the 65th deleted before a read'] = []string{len: 70, init: '[orders id=${index +
		1} total=${index * 3} paid=true]'}
	for tag, texts in cases {
		base := os.join_path(os.temp_dir(), 'cx_krt_${tag[..2]}_${os.getpid()}')
		os.rmdir_all(base) or {}
		h := kr_open('file://${base}/s', false)
		caps_set_all()
		u := store_open_impl('mem://kr-tie-${tag[..2]}-${os.getpid()}', '', '', false, true, map[string]string{})
		assert !is_err_value(u), 'open: ${render_canonical(u)}'
		mut kh := []string{}
		mut ku := []string{}
		for i, tx in texts {
			a := kr_put(h, kr_parse(tx))
			b := kr_put(u, kr_parse(tx))
			if i == 0 || i == 64 {
				kh << a
				ku << b
			}
		}
		root := if tag.starts_with('T1') { 'item' } else { 'orders' }
		for pass in ['first', 'after the delete of the first document', 'after a put'] {
			v0 := kr_visits(h)
			if pass.starts_with('after the delete') {
				for k in kh {
					kr_delete(h, k)
				}
				for k in ku {
					kr_delete(u, k)
				}
			}
			if pass == 'after a put' {
				kr_put(h, kr_parse(texts[0].replace('id=1 ', 'id=404 ')))
				kr_put(u, kr_parse(texts[0].replace('id=1 ', 'id=404 ')))
			}
			sa := kr_read_summary(h, map[string]string{})
			sb := kr_read_summary(u, map[string]string{})
			qa := kr_sql(h, 'SELECT * FROM ${root}')
			qb := kr_sql(u, 'SELECT * FROM ${root}')
			dv := kr_visits(h) - v0
			println('KR-TIE ${tag} ${pass}: summary ${if sa == sb { 'EQUAL' } else { 'UNEQUAL' }}, SELECT * ${if qa == qb {
				'EQUAL'
			} else {
				'UNEQUAL'
			}}, visits +${dv} | ${sa.str()#[..700]} | ${sb.str()#[..300]}')
			if sa != sb {
				bad << '${tag} ${pass} summary: ${sa} | ${sb}'
			}
			if qa != qb {
				bad << '${tag} ${pass} SELECT *'
			}
			if pass != 'first' && dv != 0 {
				bad << '${tag} ${pass} visits +${dv}'
			}
		}
		kr_call('store-close', [h])
		kr_call('store-close', [u])
		os.rmdir_all(base) or {}
	}
	assert bad.len == 0, 'https://github.com/cx-home/cx-platform-store/issues/127 F2c: the delete of a first document: ${bad.join('\n')}'
}
