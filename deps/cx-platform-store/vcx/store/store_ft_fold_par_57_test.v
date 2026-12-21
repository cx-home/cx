module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os
import runtime

// store_ft_fold_par_57_test.v — cx-platform-store#57 (bulk load vs PostgreSQL
// JSONB): a store with the text index folded a put-docs batch one document
// after another on the thread that serves the batch, each fold a tokenizing
// and an append (code.ft_index_add) — 2,925 of that thread's 13,441 samples
// through the 1,000,000-document load (box-p-swg3w, store 691c668). A fold of
// store_ft_fold_par_min keys or more tokenizes on workers, a chunk at a time,
// and appends in the store's order. The Index it leaves is the one-thread
// fold's: the same places, the same hot segment and manifest, the same sealed
// segment and key files on a file store, the same answers.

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

const ffp_words = ['paddle', 'gong', 'wharf', 'nook', 'yard', 'orchard', 'fjord', 'spoke', 'dial', 'rope', 'ink',
	'zenith', 'pier', 'grove', 'harbor', 'lantern', 'running', 'runs', 'quick', 'brown', 'fox']

// the reference load's row shape, with the shapes a fold reads differently
// mixed in: no id (the id is the live ordinal), a field the others do not
// hold (discovered by an :auto Index), a repeated field, loose text
fn ffp_doc(i int) string {
	mut x := u32(i) * u32(2654435761) + 977
	mut title := []string{}
	for _ in 0 .. 4 {
		x = x * 1103515245 + 12345
		title << ffp_words[int((x >> 8) % u32(ffp_words.len))]
	}
	mut body := []string{}
	for k in 0 .. 12 {
		x = x * 1103515245 + 12345
		body << ffp_words[int((x >> 8) % u32(ffp_words.len))]
		if k % 5 == 2 {
			body << 'of the'
		}
	}
	return match i % 97 {
		13 { '[doc n=${i} [title "${title.join(' ')}"] [body "${body.join(' ')}"]]' }
		29 { '[doc id=f${i} [title "${title.join(' ')}"] [note${i % 3} "a field few hold ${i}"] [body "${body.join(' ')}"]]' }
		41 { '[doc id=f${i} [body "${body.join(' ')}"] [title "${title.join(' ')}"] [body "a second body ${i}"]]' }
		67 { '[doc id=f${i} "loose text ${i} ${title.join(' ')}"]' }
		else { '[doc id=f${i} lat=${i % 90}.5 [status open] [title "${title.join(' ')}"] [body "${body.join(' ')}"]]' }
	}
}

fn ffp_open(url string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_ft_index_apply(h, 'true') {
		panic('ft-index: ${render_canonical(e)}')
	}
	return h
}

fn ffp_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

// documents lo..hi landed by put-docs, `per` a call
fn ffp_put(h cx.Node, lo int, hi int, per int) {
	mut at := lo
	for at < hi {
		end := if at + per < hi { at + per } else { hi }
		mut docs := []cx.Node{cap: end - at}
		for i in at .. end {
			d := cx.parse(ffp_doc(i)) or { panic('parse ${ffp_doc(i)}: ${err}') }
			docs << d.elements[0]
		}
		r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs)]) or { panic('put-docs: ${err}') }
		assert !is_err_value(r), 'put-docs: ${render_canonical(r)}'
		at = end
	}
}

// the element with each text item a string, as code builds a [query …]
fn ffp_strings(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			items << ffp_strings(it)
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

fn ffp_search(h cx.Node, q string) string {
	doc := cx.parse(q) or { panic('parse ${q}') }
	r := ft_search_store([h, ffp_strings(doc.elements[0]), cx.mk_int(-1)]) or { panic('search: ${err}') }
	assert !is_err_value(r), 'search: ${render_canonical(r)}'
	return render_canonical(r)
}

const ffp_queries = ['[query [phrase "quick brown"]]', '[query [term "harbor"]]', '[query [field name="title" [term "lantern"]]]',
	'[query [near n=3 [term "harbor"] [term "lantern"]]]', '[query [field name="note1" [term "field"]]]',
	'[query [term "second"]]', '[query [term "loose"]]']

fn ffp_same_index(a &StoreFtIndex, b &StoreFtIndex, what string) {
	assert a.folded == b.folded, '${what}: folded ${a.folded} vs ${b.folded}'
	na, la := code.ft_index_counts(a.idx)
	nb, lb := code.ft_index_counts(b.idx)
	assert na == nb && la == lb, '${what}: places ${na} / live ${la} vs ${nb} / ${lb}'
	ma := code.ft_compact_manifest(a.idx) or { panic('no manifest') }
	mb := code.ft_compact_manifest(b.idx) or { panic('no manifest') }
	assert ma == mb, '${what}: the Index manifest differs (${ma.len} vs ${mb.len} bytes)'
	_, hota := code.ft_compact_segments(a.idx)
	_, hotb := code.ft_compact_segments(b.idx)
	assert hota == hotb, '${what}: ${hota} hot places vs ${hotb}'
	if hota > 0 {
		ha := code.ft_compact_hot_segment(a.idx) or { panic('no segment') }
		hb := code.ft_compact_hot_segment(b.idx) or { panic('no segment') }
		assert ha == hb, '${what}: the hot segment differs (${ha.len} vs ${hb.len} bytes)'
	}
	assert a.di_of.len == b.di_of.len, '${what}: ${a.di_of.len} hot keys vs ${b.di_of.len}'
	for k, di in a.di_of {
		assert b.di_of[k] or { -1 } == di, '${what}: key ${k} at place ${di} vs ${b.di_of[k] or { -1 }}'
	}
}

fn test_the_workers_share_follows_the_chunk() {
	assert store_ft_fold_workers(1) == 1
	assert store_ft_fold_workers(store_ft_fold_par_share * 2 - 1) == 1
	assert store_ft_fold_workers(1_000_000) <= store_ft_fold_par_cap
	assert store_ft_fold_par_chunk >= store_ft_fold_par_min
}

// RULING (OPERATOR) S57-CALL = (a), 11-29: the load lands 1,000 documents a
// call, and a 1,000-key fold fell under the threshold (1,024) — folded on the
// serving thread, 1,352 of its 3,756 samples through the load (box-p-swl3,
// store 9725bb3c: p50 36.6 ms a call against the bar's 27.7). A 1,000-document
// call tokenizes on workers.
fn test_a_1000_document_call_folds_on_workers_57() {
	assert store_ft_fold_par_min <= 1000, 'a 1,000-document call is under the threshold (${store_ft_fold_par_min})'
	assert store_ft_fold_workers(1000) >= 2
	h := ffp_open('mem://ffp-call-1000')
	r0 := store_ft_fold_par_runs
	ffp_put(h, 0, 3000, 1000)
	assert store_ft_fold_par_runs - r0 == 3, 'three 1,000-document calls folded on workers ${store_ft_fold_par_runs - r0} times'
}

// one batch past the threshold (two chunks and a part of a third) against the
// same documents in batches under it
// the serving thread tokenizes the first range itself while the workers run:
// with a share of 256 a 1,000-document call split three ways and that thread
// kept 334 documents — 151 of its ~1,000 busy samples through a fresh-store
// load (box-p-swn7, store 89f5fb89: the fold threshold on). A call splits into
// shares of store_ft_fold_par_share, so the serving thread keeps at most ~140
fn test_a_1000_document_call_keeps_a_small_share_on_the_serving_thread_57() {
	if runtime.nr_cpus() < store_ft_fold_par_cap {
		return
	}
	nw := store_ft_fold_workers(1000)
	per := (1000 + nw - 1) / nw
	assert per <= 150, 'the serving thread tokenizes ${per} of a 1,000-document call (${nw} threads)'
	assert store_ft_fold_workers(store_ft_fold_par_share * 2 - 1) == 1
}

fn test_a_large_fold_on_workers_leaves_the_one_thread_folds_index() {
	n := store_ft_fold_par_chunk * 2 + 700
	ha := ffp_open('mem://ffp-par')
	hb := ffp_open('mem://ffp-one')
	r0 := store_ft_fold_par_runs
	ffp_put(ha, 0, n, n)
	r1 := store_ft_fold_par_runs
	assert r1 - r0 == 1, 'a ${n}-document batch folded on workers ${r1 - r0} times'
	ffp_put(hb, 0, n, store_ft_fold_par_min - 24)
	assert store_ft_fold_par_runs == r1, 'batches under the threshold fold on their own thread'
	mut a := ffp_ms(ha)
	mut b := ffp_ms(hb)
	assert a.ft_ix.folded == n
	ffp_same_index(a.ft_ix, b.ft_ix, 'mem')
	for q in ffp_queries {
		ra := ffp_search(ha, q)
		assert ra == ffp_search(hb, q), 'the answers of ${q} differ'
		if q.contains('quick') || q.contains('harbor') || q.contains('second') || q.contains('loose') {
			assert ra.contains('[result '), '${q} finds nothing'
		}
	}
	// a later small put appends to the same Index on both
	ffp_put(ha, n, n + 30, 30)
	ffp_put(hb, n, n + 30, 30)
	ffp_same_index(a.ft_ix, b.ft_ix, 'mem, after a small batch')
}

// a file store seals its hot places every store_ft_seal folded: the segment
// and key files of a fold on workers are the one-thread fold's
fn test_a_large_fold_on_workers_seals_the_same_files() {
	base := os.join_path(os.temp_dir(), 'cx_store_ffp_${os.getpid()}')
	os.rmdir_all(base) or {}
	defer {
		os.rmdir_all(base) or {}
	}
	n := store_ft_seal * 2 + 900
	ha := ffp_open('file://${base}/par')
	hb := ffp_open('file://${base}/one')
	r0 := store_ft_fold_par_runs
	ffp_put(ha, 0, n, n)
	assert store_ft_fold_par_runs - r0 == 1
	ffp_put(hb, 0, n, store_ft_fold_par_min - 24)
	assert store_ft_fold_par_runs - r0 == 1
	mut a := ffp_ms(ha)
	mut b := ffp_ms(hb)
	ffp_same_index(a.ft_ix, b.ft_ix, 'file')
	da := os.join_path(base, 'par', store_ft_dir)
	db := os.join_path(base, 'one', store_ft_dir)
	mut fa := os.ls(da) or { panic('no ft directory: ${err}') }
	mut fb := os.ls(db) or { panic('no ft directory: ${err}') }
	fa.sort()
	fb.sort()
	assert fa == fb, 'the sealed files differ: ${fa} vs ${fb}'
	assert fa.len >= 4, 'two seals, a segment and a key file each: ${fa}'
	for name in fa {
		xa := os.read_bytes(os.join_path(da, name)) or { panic('read ${name}') }
		xb := os.read_bytes(os.join_path(db, name)) or { panic('read ${name}') }
		assert xa == xb, '${name} differs (${xa.len} vs ${xb.len} bytes)'
	}
	for q in ffp_queries {
		assert ffp_search(ha, q) == ffp_search(hb, q), 'the answers of ${q} differ'
	}
	store_stdlib_builtin('store-close', [ha]) or {}
	store_stdlib_builtin('store-close', [hb]) or {}
}

// a rebuild (an order the Index cannot follow, or a store opened with
// documents and no readable ft.idx) is a fold of every document: on workers
// too, and the same Index
fn test_a_rebuild_folds_on_workers() {
	n := store_ft_fold_par_min + 300
	h := ffp_open('mem://ffp-rebuild')
	ffp_put(h, 0, n, 400)
	mut ms := ffp_ms(h)
	mut f := unsafe { ms.ft_ix }
	before := code.ft_compact_manifest(f.idx) or { panic('no manifest') }
	r0 := store_ft_fold_par_runs
	store_lock_enter(mut ms)
	f.folding = true
	f.rebuild(ms) or { panic('rebuild: ${err}') }
	f.folding = false
	store_lock_exit(mut ms)
	assert store_ft_fold_par_runs - r0 == 1
	after := code.ft_compact_manifest(f.idx) or { panic('no manifest') }
	assert before == after, 'the rebuilt Index differs (${before.len} vs ${after.len} bytes)'
	assert f.folded == n
}
