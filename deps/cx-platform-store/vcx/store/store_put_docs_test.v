module store

// store_put_docs_test.v — the bulk write (cx-platform-store#26 slice 1,
// store.md §6.1 `put-docs`): one call, one commit, all or nothing — on a
// refusal before staging, on a refusal while staging, on a failed flush, and
// on a crash that tears the batch's frame (file:// `G` record, the cxpack
// active log's append).
import code { caps_set_all, err_code_of, is_err_value }
import cx
import cxstore
import os

fn pd_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_pd_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn pd_open(url string) cx.Node {
	return store_stdlib_builtin('store-open', [cx.mk_string(url)]) or { panic('open ${url}') }
}

fn pd_open_flat(root string) cx.Node {
	return store_stdlib_builtin('store-open-opts', [cx.mk_string('file://${root}'),
		cx.mk_map([sw_kv('model', cx.mk_string('document'))])]) or { panic('open flat') }
}

fn pd_doc(text string) cx.Node {
	d := cx.parse(text) or { panic('parse ${text}') }
	return d.elements[0]
}

fn pd_docs(n int, tag string) []cx.Node {
	mut out := []cx.Node{}
	for i in 0 .. n {
		out << pd_doc('[order id="${tag}${i}" [total ${i}]]')
	}
	return out
}

fn pd_names(n int, tag string) []cx.Node {
	mut out := []cx.Node{}
	for i in 0 .. n {
		out << cx.mk_string('orders/${tag}${i}')
	}
	return out
}

fn pd_put_docs(h cx.Node, docs []cx.Node, names []cx.Node) cx.Node {
	mut args := [h, store_seq(docs)]
	if names.len > 0 {
		args << cx.mk_map([sw_kv('aliases', store_seq(names))])
	}
	return store_stdlib_builtin('store-put-docs', args) or { panic('put-docs') }
}

fn pd_put(h cx.Node, d cx.Node) string {
	r := store_stdlib_builtin('store-put-doc', [h, d]) or { panic('put') }
	return r.string_value()
}

fn pd_alias(h cx.Node, name string) ?string {
	r := store_stdlib_builtin('store-get-alias', [h, cx.mk_string(name)]) or { return none }
	if r.is_string() {
		return r.string_value()
	}
	return none
}

fn pd_set_alias(h cx.Node, name string, hash string) {
	store_stdlib_builtin('store-set-alias', [h, cx.mk_string(name), cx.mk_string(hash)]) or {
		panic('set-alias')
	}
}

fn pd_close(h cx.Node) {
	store_stdlib_builtin('store-close', [h]) or {}
}

fn pd_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('handle') }
}

fn pd_item(r cx.Node) string {
	for a in r.element().attrs {
		if a.name == 'item' {
			return cx.scalar_value_str_public(a.value)
		}
	}
	return ''
}

fn pd_hashes(r cx.Node) []string {
	assert !is_err_value(r), 'put-docs refused: ${err_code_of(r)}'
	mut out := []string{}
	for it in r.element().items {
		out << it.string_value()
	}
	return out
}

fn test_put_docs_answers_the_addresses_put_doc_would_and_sets_the_aliases() {
	caps_set_all()
	a := pd_open('mem://')
	b := pd_open('mem://')
	docs := pd_docs(5, 'a')
	hs := pd_hashes(pd_put_docs(a, docs, pd_names(5, 'a')))
	assert hs.len == 5
	for i, d in docs {
		assert hs[i] == pd_put(b, d), 'item ${i}: the address put-doc gives'
		assert (pd_alias(a, 'orders/a${i}') or { '' }) == hs[i]
	}
	// null names no alias; a name given twice ends at the later target
	r := pd_put_docs(a, pd_docs(3, 'b'), [cx.mk_string('dup'), cx.mk_null(),
		cx.mk_string('dup')])
	hs2 := pd_hashes(r)
	assert (pd_alias(a, 'dup') or { '' }) == hs2[2]
	pd_close(a)
	pd_close(b)
}

fn test_a_refusal_before_staging_names_its_item_and_changes_nothing() {
	caps_set_all()
	h := pd_open('mem://')
	h0 := pd_put(h, pd_doc('[keep [x 1]]'))
	pd_set_alias(h, 'orders/x1', h0)
	ms := pd_ms(h)
	n0 := ms.doc_order.len + store_root_count(ms)
	mut docs := pd_docs(3, 'r')
	docs[2] = pd_doc('[order [err code="E1" message="boom"]]')
	r := pd_put_docs(h, docs, pd_names(3, 'r'))
	assert is_err_value(r)
	assert err_code_of(r).contains('CXER0275'), 'the err-at-rest boundary refusal'
	assert pd_item(r) == '2', 'the refusal names its item'
	assert ms.doc_order.len + store_root_count(ms) == n0
	assert pd_alias(h, 'orders/r0') == none
	// a name count that is not the document count refuses
	r2 := pd_put_docs(h, pd_docs(3, 's'), pd_names(2, 's'))
	assert err_code_of(r2).contains('CXER1100')
	assert ms.doc_order.len + store_root_count(ms) == n0
	pd_close(h)
}

// a failed flush puts the handle back: the documents the batch added are
// gone, the aliases it moved are at their old targets, the aliases it made
// are absent — and the handle takes the next batch
fn pd_flush_failure_case(h cx.Node, reopen fn (string) &MemStore, root string) {
	h0 := pd_put(h, pd_doc('[keep [x 1]]'))
	pd_set_alias(h, 'orders/f0', h0)
	mut ms := pd_ms(h)
	ms.fail_flush_once = true
	docs := pd_docs(4, 'f')
	r := pd_put_docs(h, docs, pd_names(4, 'f'))
	assert is_err_value(r)
	assert err_code_of(r).contains('CXER1116'), 'a failed flush answers E_STORE_WRITE_FAILED'
	for i, d in docs {
		hd := store_put_prep(ms, 'store-put-doc', [h, d]).hash
		assert !store_doc_present(ms, hd), 'item ${i} must be undone'
	}
	assert (pd_alias(h, 'orders/f0') or { '' }) == h0, 'a moved alias returns to its old target'
	assert pd_alias(h, 'orders/f1') == none, 'an alias the batch made is gone'
	// the handle stays usable
	hs := pd_hashes(pd_put_docs(h, pd_docs(2, 'g'), pd_names(2, 'g')))
	assert (pd_alias(h, 'orders/g1') or { '' }) == hs[1]
	pd_close(h)
	// and the disk holds the committed state only
	ms2 := reopen(root)
	assert store_doc_present(ms2, h0)
	assert store_doc_present(ms2, hs[0]) && store_doc_present(ms2, hs[1])
	assert (store_alias(ms2, 'orders/f0') or { '' }) == h0
	assert store_alias(ms2, 'orders/f1') == none
	for d in docs {
		assert !store_doc_present(ms2, store_put_prep(ms2, 'store-put-doc', [h, d]).hash)
	}
}

fn pd_reopen_flat(root string) &MemStore {
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'file'
		root:    root
		is_open: true
		model:   'document'
	}
	store_read_index(os.join_path(root, store_index_name), mut ms) or { panic('replay: ${err}') }
	return ms
}

fn pd_reopen_pack(root string) &MemStore {
	mut ms := &MemStore{
		url:     'file://${root}'
		backend: 'cxpack'
		root:    root
		is_open: true
	}
	store_cxpack_load(mut ms) or { panic('load: ${err}') }
	return ms
}

fn test_a_failed_flush_undoes_the_batch_on_mem() {
	caps_set_all()
	h := pd_open('mem://')
	h0 := pd_put(h, pd_doc('[keep [x 1]]'))
	pd_set_alias(h, 'orders/f0', h0)
	mut ms := pd_ms(h)
	ms.fail_flush_once = true
	docs := pd_docs(4, 'f')
	r := pd_put_docs(h, docs, pd_names(4, 'f'))
	assert is_err_value(r)
	assert err_code_of(r).contains('CXER1116')
	for d in docs {
		assert !store_doc_present(ms, store_put_prep(ms, 'store-put-doc', [h, d]).hash)
	}
	assert pd_alias(h, 'orders/f1') == none
	assert (pd_alias(h, 'orders/f0') or { '' }) == h0
	pd_close(h)
}

// a batch past the bound refuses whole and is never split (store.md §6.1)
fn test_a_batch_past_the_bound_refuses_and_stages_nothing() {
	caps_set_all()
	h := pd_open('mem://')
	ms := pd_ms(h)
	mut many := []cx.Node{cap: store_put_docs_max_items + 1}
	for i in 0 .. store_put_docs_max_items + 1 {
		many << cx.mk_int(i64(i))
	}
	r := pd_put_docs(h, many, []cx.Node{})
	assert err_code_of(r).contains('CXER1100')
	assert ms.doc_order.len + store_root_count(ms) == 0
	pd_close(h)
}

fn test_a_failed_flush_undoes_the_batch_on_file() {
	caps_set_all()
	root := pd_root('ff')
	defer {
		os.rmdir_all(root) or {}
	}
	pd_flush_failure_case(pd_open_flat(root), pd_reopen_flat, root)
}

fn test_a_failed_flush_undoes_the_batch_on_cxpack() {
	caps_set_all()
	root := pd_root('fp')
	defer {
		os.rmdir_all(root) or {}
	}
	pd_flush_failure_case(pd_open('file://${root}'), pd_reopen_pack, root)
}

// a crash mid-batch: every cut inside the batch's frame replays the state
// before the batch, and the whole frame replays the whole batch
fn test_a_torn_file_batch_frame_replays_all_or_none() {
	caps_set_all()
	root := pd_root('tf')
	defer {
		os.rmdir_all(root) or {}
	}
	h := pd_open_flat(root)
	h0 := pd_put(h, pd_doc('[keep [x 1]]'))
	idx := os.join_path(root, store_index_name)
	before := os.file_size(idx)
	hs := pd_hashes(pd_put_docs(h, pd_docs(6, 't'), pd_names(6, 't')))
	pd_close(h)
	whole := os.read_bytes(idx) or { panic('read index') }
	assert whole[int(before)] == u8(`G`), 'the batch is one G frame'
	cuts := [int(before) + 1, int(before) + 12, int(before) + (whole.len - int(before)) / 2,
		whole.len - 2, whole.len - 1]
	for cut in cuts {
		os.write_file_array(idx, whole[..cut]) or { panic('cut') }
		ms := pd_reopen_flat(root)
		assert store_doc_present(ms, h0), 'cut ${cut}: the record before the batch stays'
		for x in hs {
			assert !store_doc_present(ms, x), 'cut ${cut}: a torn batch is dropped whole'
		}
		assert store_alias(ms, 'orders/t0') == none
	}
	// a flipped payload byte fails the CRC: dropped whole
	mut bad := whole.clone()
	bad[whole.len - 3] ^= 0x01
	os.write_file_array(idx, bad) or { panic('flip') }
	msb := pd_reopen_flat(root)
	for x in hs {
		assert !store_doc_present(msb, x)
	}
	os.write_file_array(idx, whole) or { panic('restore') }
	ms := pd_reopen_flat(root)
	for i, x in hs {
		assert store_doc_present(ms, x)
		assert (store_alias(ms, 'orders/t${i}') or { '' }) == x
	}
}

fn test_a_torn_cxpack_batch_append_replays_all_or_none() {
	caps_set_all()
	root := pd_root('tp')
	defer {
		os.rmdir_all(root) or {}
	}
	h := pd_open('file://${root}')
	h0 := pd_put(h, pd_doc('[keep [x 1]]'))
	log := os.join_path(root, '.cxpack-active')
	before := os.file_size(log)
	hs := pd_hashes(pd_put_docs(h, pd_docs(6, 'p'), pd_names(6, 'p')))
	pd_close(h)
	whole := os.read_bytes(log) or { panic('read log') }
	assert u64(whole.len) > before, 'the batch is appended to the active log'
	for cut in [int(before) + 1, int(before) + (whole.len - int(before)) / 2, whole.len - 1] {
		os.write_file_array(log, whole[..cut]) or { panic('cut') }
		ms := pd_reopen_pack(root)
		assert store_doc_present(ms, h0), 'cut ${cut}: the commit before the batch stays'
		for x in hs {
			assert !store_doc_present(ms, x), 'cut ${cut}: a torn batch is dropped whole'
		}
		assert store_alias(ms, 'orders/p0') == none
	}
	os.write_file_array(log, whole) or { panic('restore') }
	ms := pd_reopen_pack(root)
	for i, x in hs {
		assert store_doc_present(ms, x)
		assert (store_alias(ms, 'orders/p${i}') or { '' }) == x
	}
}

// one commit: a batch of 200 documents and aliases is one device flush on
// cxpack, where 200 put-doc + set-alias calls are 400
fn test_a_batch_is_one_flush() {
	caps_set_all()
	root := pd_root('one')
	defer {
		os.rmdir_all(root) or {}
	}
	h := pd_open('file://${root}')
	pd_put(h, pd_doc('[keep [x 1]]')) // the log's header flush
	f0, b0, s0 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
	pd_hashes(pd_put_docs(h, pd_docs(200, 'o'), pd_names(200, 'o')))
	f1, b1, s1 := cxstore.sync_count_full(), cxstore.sync_count_barrier(), cxstore.sync_count_fsync()
	n := (f1 - f0) + (b1 - b0) + (s1 - s0)
	assert n >= 1 && n <= 2, 'one batch, one flush: ${n} device flushes'
	pd_close(h)
}
