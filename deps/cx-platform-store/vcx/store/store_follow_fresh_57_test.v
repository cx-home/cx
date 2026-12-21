module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import sync

// cx-platform-store#57 (bulk load vs PostgreSQL JSONB): the indexes that follow a write (store.md
// §6.9 the stored text index, §6.5 each declared range index) read every written document back
// from the store (store_follow_doc -> store_doc_node: on an object-graph store load_document_from
// rebuilds the tree from its objects) though the write had the document's tree in hand — the
// put built its object graph from it. The one-key memo answers a single put; a docs-put of
// 10,000 folds the text index over all of them and then each range index over all of them again,
// so each document was rebuilt twice: cxstore__load_document_from was 821 of the daemon's 6,936
// busiest-thread samples during a 1,000,000-document reference load (box-p-n3d57). A write's
// follows now read the trees its puts stored, by key; the store holds none of them past the
// write's follows; the indexes answer as the read-back trees' did.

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

// the documents: the reference load's row shape and the shapes a fold reads differently — typed
// attribute values, decimals, datetimes, nested elements, a sole string item, non-ASCII text,
// stopwords, numbers and booleans as items, several children, an empty element
fn sfr_docs(n int) []string {
	mut out := []string{cap: n}
	for i in 0 .. n {
		out << match i % 10 {
			0 { '[doc id=r${i} lat=${i % 9}.250 lon=-1.500 [status open] [title \'amber basin cedar ${i}\'] [body \'the quick brown fox and the lazy dog\']]' }
			1 { '[doc id=r${i} [status closed] [when 2026-11-14T12:${i % 60}:00Z] [body \'ember fjord grove\']]' }
			2 { '[doc id=r${i} lat=${i % 7} lon=${i} [status open] [meta [tag \'harbor\'] [tag \'lantern\'] [n ${i}]]]' }
			3 { '[doc \'just one string ${i}\']' }
			4 { '[doc id=r${i} [title \'Größe Ölfeld café naïve ${i}\'] [status shipped]]' }
			5 { '[doc id=r${i} [n ${i}] [ok true] [ratio 0.${i % 10}5] [status paid]]' }
			6 { '[doc id=r${i} kind=note [p \'one two\'] [p \'three four\'] [p \'five six\'] [status open]]' }
			7 { '[doc id=r${i}]' }
			8 { '[doc id=r${i} lat=-${i % 5}.000 lon=2.000 [status open] [body "isn\'t it the 2nd of May"]]' }
			else { '[doc id=r${i} [deep [deeper [deepest \'quartz ${i}\']]] [status closed]]' }
		}
	}
	return out
}

fn sfr_open(name string) cx.Node {
	caps_set_all()
	h := store_open_impl('mem://${name}', '', '', false, true, map[string]string{})
	assert !is_err_value(h), render_canonical(h)
	if r := store_ft_index_apply(h, 'true') {
		assert false, 'ft-index: ${render_canonical(r)}'
	}
	if r := store_range_apply(h, '//doc/status //doc/@lat //doc/@lon') {
		assert false, 'range-index declare: ${render_canonical(r)}'
	}
	return h
}

fn sfr_count(h cx.Node, q string) string {
	r := store_stdlib_builtin_inner('store-query-count', [h, cx.mk_string(q)]) or {
		panic('query-count ${q}: ${err}')
	}
	return render_canonical(r)
}

fn sfr_search(h cx.Node, words string) string {
	mut items := []cx.Node{}
	for w in words.split(' ') {
		items << cx.mk_string(w)
	}
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  'phrase'
			items: items
		})]
	})
	r := ft_search_store([h, q, cx.mk_int(-1)]) or { panic('search: ${err}') }
	assert !is_err_value(r), 'search: ${render_canonical(r)}'
	return render_canonical(r)
}

// the daemon's docs-put, served as sx_dispatch_locked serves it (the mount's op-lock held
// across the verb): each document crosses as framed ast_bin
fn sfr_docs_put(h cx.Node, mut ms MemStore, texts []string, base int) {
	mut srv := &StoreXspServer{
		mu:  sync.new_mutex()
		cfg: XspConfig{}
		ctx: ServeContext{
			mounts: {
				'main': h
			}
		}
	}
	srv.next_conn++
	mut c := &SxConn{
		id:          srv.next_conn
		out:         sx_out_queue()
		open:        true
		established: true
		mount:       'main'
	}
	srv.conns[c.id] = c
	mut sb := '[docs-put'
	for i, t in texts {
		d := cx.parse(t) or { panic('parse ${t}: ${err}') }.elements[0]
		bin := cx.emit_ast_bin(cx.Document{
			elements: [d]
		})
		sb += ' [d alias=\'orders/${base + i}\' [body::bytes 0x${bin.hex()}]]'
	}
	req := cx.parse(sb + ']') or { panic('request') }.elements[0].element()
	store_lock_enter(mut ms)
	srv.mu.lock()
	sx_docs_put_locked(mut srv, mut c, 3, req, h)
	srv.mu.unlock()
	assert ms.fresh.len == 0, 'the docs-put still holds ${ms.fresh.len} of its trees after its follows (they would live through the batch collection)'
	store_lock_exit(mut ms)
	mut b := []u8{}
	if sx_out_try_pop(c, mut b) {
		assert b.bytestr().contains('docs-put-result'), 'docs-put: ${b.bytestr()#[..200]}'
	}
}

fn test_a_docs_puts_follows_read_no_document_back() {
	h := sfr_open('follow-fresh-batch')
	mut ms := store_for_guard(h) or { panic('no store') }
	n := 400
	texts := sfr_docs(n)
	before := store_follow_reads
	sfr_docs_put(h, mut ms, texts[..n / 2], 0)
	sfr_docs_put(h, mut ms, texts[n / 2..], n / 2)
	got := store_follow_reads - before
	assert got == 0, 'the text index and the range indexes read ${got} of the ${n} written documents back from the store'
	assert ms.ft_ix.folded == n, 'the text index folded ${ms.ft_ix.folded} of ${n}'
	assert ms.fresh.len == 0
	// the indexes answer as before
	assert sfr_count(h, '//doc[= \$_/status "open"]') == '160'
	assert sfr_count(h, '//doc[<= \$_@lat 2]') == '${sfr_expect_lat(texts, 2.0)}'
	assert sfr_count(h, '//doc[>= \$_@lon 2]') == '${sfr_expect_lon(texts, 2.0)}'
	assert sfr_search(h, 'quick brown fox').count('[result ') == n / 10
	assert sfr_search(h, 'größe').count('[result ') == n / 10
	assert sfr_search(h, 'quartz').count('[result ') == n / 10
	assert sfr_search(h, 'just one string').count('[result ') == n / 10
}

fn sfr_expect_lat(texts []string, most f64) int {
	mut k := 0
	for t in texts {
		d := cx.parse(t) or { continue }
		e := d.elements[0].element()
		if e.has_attr('lat') && e.attr('lat').f64() <= most {
			k++
		}
	}
	return k
}

fn sfr_expect_lon(texts []string, least f64) int {
	mut k := 0
	for t in texts {
		d := cx.parse(t) or { continue }
		e := d.elements[0].element()
		if e.has_attr('lon') && e.attr('lon').f64() >= least {
			k++
		}
	}
	return k
}

// the Index the fresh trees built is the one the read-back trees build: a rebuild reads every
// document back from the store, and its image is the same, byte for byte
fn test_the_text_index_from_the_writes_trees_equals_a_rebuild_from_the_store() {
	h := sfr_open('follow-fresh-same')
	mut ms := store_for_guard(h) or { panic('no store') }
	n := 300
	texts := sfr_docs(n)
	sfr_docs_put(h, mut ms, texts, 0)
	mut f := unsafe { ms.ft_ix }
	assert f.folded == n
	fresh_img := code.ft_compact_manifest(f.idx) or { panic('no manifest') }
	// as a catch-up rebuilds: under the store's op-lock, its own reads not followed
	store_lock_enter(mut ms)
	f.folding = true
	before := store_follow_reads
	f.rebuild(ms) or { panic('rebuild: ${err}') }
	reads := store_follow_reads - before
	f.folding = false
	store_lock_exit(mut ms)
	assert reads == u64(n), 'the rebuild read ${reads} documents back, not every one of ${n}'
	back_img := code.ft_compact_manifest(f.idx) or { panic('no manifest') }
	assert fresh_img == back_img, 'the Index folded from the writes trees differs from the one folded from the store (${fresh_img.len} vs ${back_img.len} bytes)'
}

// a single put's follows read its own tree; a delete and a put of the same document again
// answer as before
fn test_a_single_puts_follows_read_no_document_back() {
	h := sfr_open('follow-fresh-single')
	mut ms := store_for_guard(h) or { panic('no store') }
	texts := sfr_docs(40)
	before := store_follow_reads
	mut keys := []string{}
	for t in texts {
		r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(t)]) or {
			panic('put-doc-text: ${err}')
		}
		assert !is_err_value(r), render_canonical(r)
		keys << render_canonical(r).trim('"\'')
		assert ms.fresh.len == 0, 'a put holds its tree past its write'
	}
	assert store_follow_reads - before == 0, 'the single puts read ${store_follow_reads - before} documents back'
	d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(keys[0])]) or {
		panic('delete')
	}
	assert !is_err_value(d), render_canonical(d)
	assert sfr_search(h, 'quick brown fox').count('[result ') == 3
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(texts[0])]) or {
		panic('put again')
	}
	assert !is_err_value(r), render_canonical(r)
	assert sfr_search(h, 'quick brown fox').count('[result ') == 4
	assert sfr_count(h, '//doc[= \$_/status "open"]') == '16'
}
