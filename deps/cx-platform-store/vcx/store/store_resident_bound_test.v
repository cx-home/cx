module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import cxstore
import os

// store.md §10.1 Resident memory (cx-platform-store#58): a store's resident memory after a bulk load
// is its working set, not its contents — the documents, the refs and every derived index (the stored
// full-text index among them) live in the store's files and are read in place; what stays on the
// collector's heap per document is bounded by the unflushed tail, not by the documents loaded.
// cx-platform-reference#22's daemon held 12,722 MB after its 1,000,000-document load (box-2 11-08:
// 12,761 MB, 10,692 MB of it live on the collector's heap; 100,000 documents: 1,156 MB live with the
// text index, 105 MB without it — the index held as one node tree per document, ~10.5 KB each).
// Documents of #22's corpus shape (an id, a status child, a four-word title, a thirty-word body, a
// point, one triple), put in slices as the load row does.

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

const rb_vocab = ['amber', 'basin', 'cedar', 'delta', 'ember', 'fjord', 'grove', 'heath', 'inlet',
	'jetty', 'knoll', 'ledge', 'marsh', 'nook', 'orchard', 'pier', 'quarry', 'ridge', 'shoal', 'tundra',
	'upland', 'valley', 'wharf', 'yard', 'zenith', 'anvil', 'bell', 'candle', 'drum', 'easel', 'flute',
	'gong', 'harp', 'ink', 'jar', 'kettle', 'loom', 'mallet', 'needle', 'oar', 'paddle', 'quill', 'rope',
	'saddle', 'trowel', 'urn', 'vane', 'wick', 'axle', 'beam', 'cog', 'dial', 'flange', 'gear', 'hinge',
	'joint', 'lever', 'nozzle', 'piston', 'rivet', 'spoke', 'tappet', 'valve', 'winch']

fn rb_words(k int, from int, n int) string {
	mut ws := []string{cap: n}
	for i in from .. from + n {
		m := (u64(k) * 2654435761 + u64(i) * 40503) % 4294967291
		ws << rb_vocab[int(m % 64)]
	}
	return ws.join(' ')
}

fn rb_doc(k int) string {
	id := 'd${k:07}'
	st := ['open', 'closed', 'held'][k % 3]
	return '[doc id=${id} lat=${(k * 7919) % 120000 - 60000} lon=${(k * 104729) % 360000 - 180000} [status ${st}] [title \'${rb_words(k,
		1, 4)}\'] [body \'${rb_words(k, 10, 30)}\'] [t s=${id} p=cites o=d${(k * 31) % 1000000 + 1:07}]]'
}

fn rb_live() i64 {
	gc_collect()
	gc_collect()
	u := gc_heap_usage()
	return i64(u.heap_size) - i64(u.free_bytes)
}

fn rb_put(h cx.Node, from int, to int) {
	for k in from .. to {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(rb_doc(k))]) or { panic(err) }
		assert !is_err_value(r), 'put: ${render_canonical(r)}'
	}
	store_stdlib_builtin_inner('store-flush', [h]) or {}
}

// the collector's live heap a document adds as the store grows from 2,000 to 2,000 + n documents.
// The refs checkpoint floor is lowered to 256 rows so the unflushed tail (the hot refs and lineage
// acts a flush has not yet written as a level, store.md §10.1 Refs checkpoint) is small here; the
// tail is bounded by that floor at any size, the documents are not
fn rb_per_doc(tag string, ft bool, n int, dur string) i64 {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_resident_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if ft {
		if e := store_ft_index_apply(h, 'true') {
			panic('ft-index: ${render_canonical(e)}')
		}
	}
	if dur != '' {
		if e := durability_apply(h, dur) {
			panic('durability: ${render_canonical(e)}')
		}
	}
	mut ms := store_for_guard(h) or { panic('no store behind the handle') }
	ms.refs_floor = 256
	ms.obj_pack.set_active_seal(512)
	if ft {
		// the stored text index's own unflushed tail (store.md §6.9
		// Segments: the hot places sealed every seal_at), small here as the
		// refs floor is
		mut fx := unsafe { ms.ft_ix }
		fx.seal_at = 256
	}
	rb_put(h, 1, 2001)
	before := rb_live()
	rb_put(h, 2001, 2001 + n)
	after := rb_live()
	return (after - before) / i64(n)
}

// rb_quiet joins the store's background work — the seal and the checkpoint in flight (adopted), the
// segment folds — so a job's buffers are not read as the documents' heap
fn rb_quiet(mut ms MemStore) {
	store_lock_enter(mut ms)
	store_seal_join(mut ms) or {}
	store_ckpt_join(mut ms)
	store_lock_exit(mut ms)
	store_fold_quiesce_root(ms.root)
}

// both arms' reading, stable on a loaded box and against the conservative collector's stale words.
// One growth read alone measures the heap's noise, not the documents: train 88's gate read 530 bytes a
// document beside a busy runner (the same tree 0 alone), train 90 475 and a seat run 554 with
// ft-index=true on store 8d849ab, and a median of three joined growths still read 521. Joined, the live
// heap of either arm stays 0.7-3.0 MB across 22,000 documents: the excess at a reading is one or two
// 1-2 MB buffers (a pack write's entry buffer, a payload view, a suspended thread's block) a stale stack
// word still names when the collector runs — not state a document added. So the figure is the floor's
// growth: the live heap read after each of seven growths of n documents (the background work joined
// before each), and the least of the last three less the least of the first three, over the 4n
// documents between them; a per-document sum shows in every reading, the stale buffers only in some
// `dur`: the store's durability ('' = the default, `full`). cx-platform-store#178 slice 2:
// at `full` a put waits on its F_FULLFSYNC (box-2 sample: 90 % of the run in fcntl) and
// the heap is what is read, so the text-index function puts at `none`; the plain one
// keeps the default, so the full-flush path is read here too
fn rb_per_doc_floor(tag string, ft bool, n int, dur string) i64 {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_resident_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if ft {
		if e := store_ft_index_apply(h, 'true') {
			panic('ft-index: ${render_canonical(e)}')
		}
	}
	if dur != '' {
		if e := durability_apply(h, dur) {
			panic('durability: ${render_canonical(e)}')
		}
	}
	mut ms := store_for_guard(h) or { panic('no store behind the handle') }
	ms.refs_floor = 256
	ms.obj_pack.set_active_seal(512)
	if ft {
		mut fx := unsafe { ms.ft_ix }
		fx.seal_at = 256
	}
	rb_put(h, 1, 2001)
	rb_quiet(mut ms)
	mut live := [rb_live()]
	mut from := 2001
	for _ in 0 .. 6 {
		rb_put(h, from, from + n)
		from += n
		rb_quiet(mut ms)
		live << rb_live()
	}
	first := rb_min(live[0..3])
	last := rb_min(live[4..7])
	eprintln('resident ${tag}: live ${live} -> ${(last - first) / i64(4 * n)} B/doc')
	return (last - first) / i64(4 * n)
}

fn rb_min(xs []i64) i64 {
	mut m := xs[0]
	for x in xs {
		if x < m {
			m = x
		}
	}
	return m
}

// the bound: 128 bytes of collector heap a document loaded (#58's bar is 287.9 MB resident for
// 1,000,000 documents: the documents' own share has to be a small part of it)
const rb_bound = i64(128)

fn test_a_loaded_store_keeps_no_per_document_state_on_the_heap() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case's subject is
	// not the device, and its thousands of device flushes stalled the tests beside it
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	// a first store warms the process (the runtime's and the evaluator's own one-time tables)
	rb_per_doc('warm', false, 1000, '')
	per := rb_per_doc_floor('plain', false, 4000, '')
	assert per < rb_bound, 'the store holds ${per} bytes of heap a document (the live floor over 16,000 documents; bound ${rb_bound})'
}

fn test_the_stored_full_text_index_is_read_in_place_not_held_on_the_heap() {
	per := rb_per_doc_floor('ft', true, 4000, 'none')
	assert per < rb_bound, 'with ft-index=true the store holds ${per} bytes of heap a document (the live floor over 16,000 documents; bound ${rb_bound}; the index lives in its files, read in place)'
}
