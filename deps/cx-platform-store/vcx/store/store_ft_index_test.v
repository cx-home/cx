module store

import code { caps_set_all, did_key_from_seed, err_code_of, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_ft_index_test.v — store.md §6.9 (cx-platform-store#39): a store with
// the stored full-text index answers [$ft:search-store] exactly as the
// per-call Index over [$store:iter-docs] answers (ft.md §3.3) — every query
// form, through puts, deletes, opaque documents, a close and a reopen from
// ft.idx, and an unreadable ft.idx; a put or a delete is maintained, not a
// rebuild.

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

const sfi_words = ['database', 'server', 'query', 'index', 'storage', 'engine', 'postgres', 'mysql', 'mongodb',
	'running', 'runs', 'customer', 'support', 'invoice', 'state', 'art', 'graph', 'search', 'rank', 'note']

fn sfi_doc(i int) string {
	mut x := u32(i) * u32(2654435761) + 12345
	mut title := []string{}
	for _ in 0 .. 3 {
		x = x * 1103515245 + 12345
		title << sfi_words[int((x >> 8) % u32(sfi_words.len))]
	}
	mut body := []string{}
	for k in 0 .. 10 {
		x = x * 1103515245 + 12345
		body << sfi_words[int((x >> 8) % u32(sfi_words.len))]
		if k % 4 == 1 {
			body << 'of the'
		}
	}
	id := if i % 5 == 0 { '' } else { ' id=d${i}x' }
	return '[doc${id} [title "${title.join(' ')}"] [body "${body.join(' ')}"]]'
}

const sfi_queries = [
	'[query [term "database"]]',
	'[query [phrase "customer support"]]',
	'[query [phrase slop=2 "state art"]]',
	'[query [near n=3 [term "query"] [term "index"]]]',
	'[query [field name="title" [term "graph"]]]',
	'[query [all [term "database"] [any [term "mysql"] [term "postgres"]] [none [term "mongodb"]]]]',
	'[query [none [term "database"]]]',
	'[query [field name="nofield" [term "x"]]]',
	'[query [term "zyzzyva"]]',
]

fn sfi_open(url string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if e := store_ft_index_apply(h, 'true') {
		panic('ft-index: ${render_canonical(e)}')
	}
	return h
}

fn sfi_ms(h cx.Node) &MemStore {
	id := store_handle_of(h) or { panic('handle') }
	return store_lookup(id) or { panic('store') }
}

fn sfi_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or { panic('put: ${err}') }
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn sfi_delete(h cx.Node, key string) {
	d := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(key)]) or { panic('delete') }
	assert !is_err_value(d), render_canonical(d)
}

fn sfi_q(text string) cx.Node {
	doc := cx.parse(text) or { panic('parse ${text}: ${err}') }
	el := doc.root() or { panic('no root') }
	return sfi_strings(cx.mk_element(el))
}

// the element with each text item a string, as code builds a [query …]
fn sfi_strings(n cx.Node) cx.Node {
	if !n.is_element() {
		return n
	}
	e := n.element()
	mut items := []cx.Node{}
	for it in e.items {
		if it.is_element() {
			items << sfi_strings(it)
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

// every query, limited and not, from the stored index ≡ the per-call Index
fn sfi_check(h cx.Node, what string) {
	mut ms := sfi_ms(h)
	mut rows := 0
	for qt in sfi_queries {
		q := sfi_q(qt)
		for lim in [-1, 5] {
			got := ft_search_store([h, q, cx.mk_int(lim)]) or { panic('search') }
			f := ms.ft_ix
			ms.ft_ix = unsafe { nil }
			want := ft_search_store([h, q, cx.mk_int(lim)]) or { panic('search') }
			ms.ft_ix = f
			assert render_canonical(got) == render_canonical(want), '${what} `${qt}` limit ${lim}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
			if got.is_element() || !is_err_value(got) {
				rows += render_canonical(got).count('[result ')
			}
		}
		// search-store-with-opts (ft.md §3.3): bm25 with an offset, from the
		// stored index ≡ the per-call Index
		o := cx.mk_map([sw_kv('scoring', cx.mk_string('bm25')), sw_kv('limit', cx.mk_int(6)),
			sw_kv('offset', cx.mk_int(2))])
		got := ft_search_store_with_opts([h, q, o]) or { panic('search') }
		f := ms.ft_ix
		ms.ft_ix = unsafe { nil }
		want := ft_search_store_with_opts([h, q, o]) or { panic('search') }
		ms.ft_ix = f
		assert render_canonical(got) == render_canonical(want), '${what} bm25 `${qt}`:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
	}
	assert rows > 20, '${what}: rows ${rows}'
}

fn test_the_stored_index_answers_as_the_per_call_index() {
	h := sfi_open('mem://sfi-mem')
	mut keys := []string{}
	for i in 0 .. 120 {
		keys << sfi_put(h, sfi_doc(i))
	}
	sfi_check(h, 'built')
	mut ms := sfi_ms(h)
	assert ms.ft_ix.built && ms.ft_ix.rebuilds == 1 && ms.ft_ix.n_folded == 120
	// a put is folded in, not a rebuild
	keys << sfi_put(h, '[doc id=late [title "zyzzyva graph"] [body "database note"]]')
	sfi_check(h, 'after a put')
	assert ms.ft_ix.rebuilds == 1 && ms.ft_ix.n_folded == 121, 'one document folded: ${ms.ft_ix.n_folded}'
	// deletes (an id-less document among them) are removed in place
	for k in [keys[0], keys[7], keys[55], keys[120]] {
		sfi_delete(h, k)
	}
	sfi_check(h, 'after deletes')
	assert ms.ft_ix.rebuilds == 1 && ms.ft_ix.n_folded == 121, 'no rebuild: ${ms.ft_ix.rebuilds} ${ms.ft_ix.n_folded}'
	// an opaque document is no document (ft.md §3.3)
	b := store_stdlib_builtin_inner('store-put-blob', [h, cx.mk_string('database database')]) or {
		panic('blob')
	}
	assert !is_err_value(b), render_canonical(b)
	for i in 120 .. 130 {
		keys << sfi_put(h, sfi_doc(i))
	}
	sfi_check(h, 'a blob and more puts')
	store_stdlib_builtin('store-close', [h]) or {}
}

fn test_the_stored_index_persists_and_reopens() {
	root := os.join_path(os.temp_dir(), 'cx_store_sfi_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := sfi_open('file://${root}')
	mut keys := []string{}
	for i in 0 .. 90 {
		keys << sfi_put(h, sfi_doc(i))
	}
	sfi_check(h, 'file store')
	sfi_delete(h, keys[3])
	sfi_check(h, 'file store after a delete')
	store_stdlib_builtin('store-close', [h]) or {}
	assert os.exists(os.join_path(root, store_ft_file)), 'ft.idx written at close'
	h2 := sfi_open('file://${root}')
	mut ms2 := sfi_ms(h2)
	assert ms2.ft_ix.loaded, 'the Index read back from ft.idx'
	sfi_check(h2, 'reopened')
	assert ms2.ft_ix.rebuilds == 0 && ms2.ft_ix.n_folded == 0, 'nothing rebuilt on reopen'
	sfi_delete(h2, keys[10])
	sfi_put(h2, sfi_doc(500))
	sfi_check(h2, 'reopened, then a delete and a put')
	store_stdlib_builtin('store-close', [h2]) or {}
	// an unreadable ft.idx is a rebuild, never a wrong answer
	os.write_file(os.join_path(root, store_ft_file), 'CXSFT1garbage') or { panic('write') }
	h3 := sfi_open('file://${root}')
	assert !sfi_ms(h3).ft_ix.loaded
	sfi_check(h3, 'ft.idx unreadable')
	assert sfi_ms(h3).ft_ix.rebuilds == 1
	store_stdlib_builtin('store-close', [h3]) or {}
}

// store.md §6.9 Compact (cx-platform-store#63, #64): the stored Index is the
// compact form (ft.md §6a) — built, maintained and read back as it — and an
// ft.idx holding the Index's older form is rebuilt, never read as it
fn test_the_stored_index_is_the_compact_form() {
	root := os.join_path(os.temp_dir(), 'cx_store_sfi_c_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := sfi_open('file://${root}')
	for i in 0 .. 60 {
		sfi_put(h, sfi_doc(i))
	}
	sfi_check(h, 'compact')
	assert code.ft_index_is_compact(sfi_ms(h).ft_ix.idx), 'the stored Index is the compact form'
	store_stdlib_builtin('store-close', [h]) or {}
	path := os.join_path(root, store_ft_file)
	data := os.read_bytes(path) or { panic('read') }
	assert data[..store_ft_magic.len].bytestr() == 'CXSFT4'
	h2 := sfi_open('file://${root}')
	assert sfi_ms(h2).ft_ix.loaded && code.ft_index_is_compact(sfi_ms(h2).ft_ix.idx)
	sfi_check(h2, 'compact, reopened')
	store_stdlib_builtin('store-close', [h2]) or {}
	// the older form's file (CXSFT2 + the Index's CXFT2 bytes): rebuilt
	mut old := 'CXSFT2'.bytes()
	old << data[store_ft_magic.len..]
	os.write_file_array(path, old) or { panic('write') }
	h3 := sfi_open('file://${root}')
	assert !sfi_ms(h3).ft_ix.loaded
	sfi_check(h3, 'an older ft.idx')
	assert sfi_ms(h3).ft_ix.rebuilds == 1 && code.ft_index_is_compact(sfi_ms(h3).ft_ix.idx)
	store_stdlib_builtin('store-close', [h3]) or {}
}

// store.md §6.9 Segments: past the seal size the hot places go to a segment
// file and a key table, read in place; past the merge count the segments
// become one. Through deletes of sealed and hot documents, a close and a
// reopen from the files, the answers are the per-call Index's
fn test_sealed_segments_answer_and_reopen_from_their_files() {
	root := os.join_path(os.temp_dir(), 'cx_store_sfi_seg_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := sfi_open('file://${root}')
	mut f := sfi_ms(h).ft_ix
	f.seal_at = 16
	f.merge_at = 3
	mut keys := []string{}
	for i in 0 .. 150 {
		keys << sfi_put(h, sfi_doc(i))
	}
	sfi_check(h, 'sealed')
	nseg, hot := code.ft_compact_segments(f.idx)
	assert nseg >= 1 && hot < 16, '${nseg} segments, ${hot} hot'
	assert f.di_of.len < 16, 'the sealed keys left the map: ${f.di_of.len}'
	sfi_delete(h, keys[3])
	sfi_delete(h, keys[148])
	sfi_check(h, 'sealed, a sealed and a hot document deleted')
	for i in 150 .. 170 {
		keys << sfi_put(h, sfi_doc(i))
	}
	sfi_check(h, 'grown again')
	store_stdlib_builtin('store-close', [h]) or {}
	assert os.ls(os.join_path(root, store_ft_dir)) or { []string{} }.len >= 2
	for e in os.ls(os.join_path(root, store_ft_dir)) or { []string{} } {
		assert !e.ends_with('.tmp'), 'a streamed merge left ${e}'
	}
	h2 := sfi_open('file://${root}')
	mut f2 := sfi_ms(h2).ft_ix
	assert f2.loaded && f2.rebuilds == 0, 'read back from its files'
	sfi_check(h2, 'reopened from the segment files')
	sfi_delete(h2, keys[10])
	sfi_check(h2, 'reopened, a sealed document deleted')
	store_stdlib_builtin('store-close', [h2]) or {}
}

// store.md §6.9 Maintained: a put-docs batch is folded within the write that
// made it — every batch, the last included — so a search after a bulk load
// finds nothing to fold (the 1 M daemon's first phrase took 1.1 s folding)
fn test_a_put_docs_batch_is_folded_within_its_write() {
	root := os.join_path(os.temp_dir(), 'cx_store_sfi_batch_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := sfi_open('file://${root}')
	mut f := sfi_ms(h).ft_ix
	for b in 0 .. 3 {
		mut docs := []cx.Node{}
		mut names := []cx.Node{}
		for i in 0 .. 1500 {
			d := cx.parse(sfi_doc(b * 1500 + i)) or { panic('parse') }
			docs << cx.mk_element(d.root() or { panic('root') })
			names << store_str('a${b}-${i}')
		}
		r := store_stdlib_builtin_inner('store-put-docs', [h, store_seq(docs), cx.mk_map([
			cx.mk_entry('aliases', store_seq(names)),
		])]) or { panic('put-docs') }
		assert !is_err_value(r), render_canonical(r)
		n := store_root_count(sfi_ms(h))
		assert f.folded == n, 'batch ${b}: the Index folded ${f.folded} of ${n} documents within the write'
	}
	sfi_check(h, 'batches')
	store_stdlib_builtin('store-close', [h]) or {}
}

// store.md §6.9: a fold's document reads leave the page cache as it was (the
// stored index reads each document once)
fn test_the_fold_leaves_the_page_cache_alone() {
	root := os.join_path(os.temp_dir(), 'cx_store_sfi_pc_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	caps_set_all()
	h := store_open_impl('file://${root}', '', '', false, true, map[string]string{})
	for i in 0 .. 300 {
		sfi_put(h, sfi_doc(i))
	}
	store_stdlib_builtin('store-close', [h]) or {}
	// reopened without ft.idx: the Index is built by the first search, a
	// fold over every document read back from the pack
	h2 := sfi_open('file://${root}')
	mut ms := sfi_ms(h2)
	ms.obj_cache = map[string][]u8{}
	mut fx := ms.ft_ix
	fx.catch_up(ms) or { panic('catch-up: ${err}') }
	assert fx.rebuilds == 1 && fx.n_folded == 300
	assert ms.obj_cache.len < 10, 'the fold kept ${ms.obj_cache.len} pages in the page cache'
	sfi_check(h2, 'built from the pack')
	store_stdlib_builtin('store-close', [h2]) or {}
}

// xsp_store_profile.md ft-search form=packed (cx-platform-store#63, #64): the
// packed rows read back to the very result elements the search built — ids,
// scores to the bit, hit counts, doc-index — and a hit that is no plain
// result row keeps the ast_bin form
fn test_packed_rows_read_back_to_the_same_results() {
	mut rows := []cx.Node{}
	for i in 0 .. 300 {
		sc := if i % 7 == 0 { 0.0 } else { 1.0 / f64(i + 3) * 1.0e-3 + f64(i) * 0.123456789 }
		rows << code.ft_result_node(if i % 5 == 0 { 'd${i}' } else { 'doc é ${i}' }, sc, i % 4,
			if i % 2 == 0 { i } else { -1 })
	}
	r := code.ft_result_seq(rows)
	b := store_ft_pack(r) or { panic('pack') }
	back := store_ft_unpack(b) or { panic('unpack') }
	assert render_canonical(back) == render_canonical(r)
	assert render_canonical(store_ft_unpack(store_ft_pack(code.ft_result_seq([]cx.Node{})) or {
		panic('empty')
	}) or { panic('empty back') }) == render_canonical(code.ft_result_seq([]cx.Node{}))
	text := store_ft_wire_reply(r, true)
	assert text.starts_with('[ft-hits n=300 form=packed [packed::bytes 0x')
	fast := store_ft_wire_hits_text(text) or { panic('fast read') }
	assert render_canonical(fast) == render_canonical(r)
	doc := cx.parse(text) or { panic('parse') }
	slow := store_ft_wire_hits(*doc.elements[0].element(), 'ft-search')
	assert render_canonical(slow) == render_canonical(r)
	// not asked, or not a plain row: the ast_bin form
	assert store_ft_wire_reply(r, false).contains('[hits::bytes 0x')
	odd := code.ft_result_seq([cx.mk_element(cx.Element{ name: 'result' })])
	assert store_ft_wire_reply(odd, true).contains('[hits::bytes 0x')
	assert render_canonical(store_ft_wire_hits_text(store_ft_wire_reply(odd, true)) or { panic('odd') }) == render_canonical(odd)
}

fn test_the_option_takes_true_or_false() {
	caps_set_all()
	h := store_open_impl('mem://sfi-opt', '', '', false, true, map[string]string{})
	e := store_ft_index_apply(h, 'maybe') or { panic('refused expected') }
	assert render_canonical(e).contains('CXER0108')
	assert store_ft_index_apply(h, 'false') == none
	assert sfi_ms(h).ft_ix == unsafe { nil }
}

// store.md §6.9 "Local and remote alike" (cx-platform-store#39):
// [$ft:search-store] on a cx-store:// handle (the XSP store profile) and on the
// gRPC edge runs on the daemon, against the mount's own Index (the wire's
// ft-search op), and answers what a local search of the same documents
// answers: every query form, limited and not, row for row; a refusal the
// daemon raises is the same code on both wires.

fn sfw_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

fn sfw_str(s string) cx.Node {
	return cx.mk_string(s)
}

fn test_ft_search_store_on_cx_store_and_grpc_answers_as_a_local_search() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('ft-search wire: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := sfw_free_port()
	gport := sfw_free_port()
	xport := sfw_free_port()
	assert cport != 0 && gport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-sfw-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x26}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_SFW_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x25}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_SFW_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [grpc enabled=true addr="127.0.0.1:${gport}"]
  [stores [store name="main" url="file://${tmp}/store" ft-index=true]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_SFW_SEED"]
    [policy mode=floor floor="guest"]]
  [workers query-pool=2]]'
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${cxbin}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${gport} --allow-net=127.0.0.1:${xport} --allow-env >"${tmp}/daemon.log" 2>&1'])
	proc.set_redirect_stdio()
	proc.run()
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	mut up := false
	for _ in 0 .. 150 {
		time.sleep(100 * time.millisecond)
		r0 := http.get('http://127.0.0.1:${cport}/cx-store/v1/ready') or { continue }
		if r0.status_code == 200 && r0.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	assert up, 'the store daemon never came up: ${os.read_file(os.join_path(tmp, 'daemon.log')) or {
		''
	}}'
	caps_set_all()
	idopts := cx.mk_map([
		sw_kv('xsp-did', sfw_str(cdid)),
		sw_kv('xsp-seed-env', sfw_str('CX_SFW_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [sfw_str('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	hg := store_stdlib_builtin_inner('store-open-opts', [
		sfw_str('cx-store+grpc://127.0.0.1:${gport}/main/'),
		idopts,
	]) or { panic('grpc open: ${err}') }
	assert !is_err_value(hg), 'grpc open: ${render_canonical(hg)}'
	local := sfi_open('mem://sfw-local')
	// the documents go in through the wire; the local store holds the same
	for i in 0 .. 80 {
		d := sfi_doc(i)
		assert sfi_put(hx, d) == sfi_put(local, d)
	}
	mut rows := 0
	for qt in sfi_queries {
		q := sfi_q(qt)
		for lim in [-1, 5] {
			want := ft_search_store([local, q, cx.mk_int(lim)]) or { panic('local search') }
			for h in [hx, hg] {
				got := ft_search_store([h, q, cx.mk_int(lim)]) or { panic('remote search') }
				assert render_canonical(got) == render_canonical(want), '`${qt}` limit ${lim} on ${render_canonical(h)}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
			}
			rows += render_canonical(want).count('[result ')
		}
	}
	assert rows > 20, 'the corpus answers rows: ${rows}'
	// search-store-with-opts (ft.md §3.3): the options ride the wire and are
	// read on the daemon exactly as locally — bm25, a limit and an offset —
	// and an unknown key is refused by name on both wires
	for qt in sfi_queries {
		q := sfi_q(qt)
		for o in [cx.mk_map([sw_kv('scoring', sfw_str('bm25')), sw_kv('limit', cx.mk_int(4)),
			sw_kv('offset', cx.mk_int(1))]), cx.mk_map([sw_kv('scoring', sfw_str('tf-idf')),
			sw_kv('limit', cx.mk_int(50))])] {
			want := ft_search_store_with_opts([local, q, o]) or { panic('local search') }
			for h in [hx, hg] {
				got := ft_search_store_with_opts([h, q, o]) or { panic('remote search') }
				assert render_canonical(got) == render_canonical(want), 'with opts `${qt}` on ${render_canonical(h)}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
			}
		}
	}
	unk := cx.mk_map([sw_kv('limt', cx.mk_int(2))])
	for h in [hx, hg, local] {
		r := ft_search_store_with_opts([h, sfi_q('[query [term "database"]]'), unk]) or { panic('search') }
		assert err_code_of(r) == 'cx-err:CXER0100', render_canonical(r)
	}
	// a delete through the wire leaves the daemon's Index in step
	keys := store_stdlib_builtin_inner('store-list-docs', [local]) or { panic('list') }
	first := sw_scalar(keys.element().items[0])
	sfi_delete(hx, first)
	sfi_delete(local, first)
	q := sfi_q('[query [term "database"]]')
	want := ft_search_store([local, q, cx.mk_int(-1)]) or { panic('local search') }
	for h in [hx, hg] {
		got := ft_search_store([h, q, cx.mk_int(-1)]) or { panic('remote search') }
		assert render_canonical(got) == render_canonical(want), 'after a delete: ${render_canonical(got)}'
	}
	// a malformed query refuses locally, before the wire; one the daemon
	// refuses comes back with the same code on both wires
	bad := sfi_q('[term "x"]')
	for h in [hx, hg, local] {
		r := ft_search_store([h, bad, cx.mk_int(5)]) or { panic('search') }
		assert err_code_of(r) == 'cx-err:CXER1205', render_canonical(r)
	}
	neg := sfi_q('[query [near n=-1 [term "query"] [term "index"]]]')
	lr := ft_search_store([local, neg, cx.mk_int(5)]) or { panic('search') }
	assert is_err_value(lr), 'a negative near n refuses: ${render_canonical(lr)}'
	for h in [hx, hg] {
		r := ft_search_store([h, neg, cx.mk_int(5)]) or { panic('search') }
		assert err_code_of(r) == err_code_of(lr), '${render_canonical(r)} vs ${render_canonical(lr)}'
	}
}

// a byte-source remote (no daemon to run a search) refuses by name, never a
// silent empty result
fn test_ft_search_store_on_a_byte_source_remote_refuses() {
	rb := &RemoteBackend{
		scheme: 's3'
	}
	r := store_remote_ft_search(rb, sfi_q('[query [term "x"]]'), FtStoreSearch{
		limit: 5
	})
	assert err_code_of(r) == 'cx-err:CXER5012', render_canonical(r)
}

// store.md §6.9, Persisted: ft.idx keeps each place's store key as its
// digest's 32 bytes when the key is a `sha2-256:` key (74 bytes as text), so
// the file carries no key text; read back, the Index answers as before.
fn test_the_stored_index_keeps_each_key_as_its_digest() {
	root := os.join_path(os.temp_dir(), 'cx_store_sfik_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := sfi_open('file://${root}')
	mut keys := []string{}
	for i in 0 .. 90 {
		keys << sfi_put(h, sfi_doc(i))
	}
	sfi_delete(h, keys[7])
	sfi_check(h, 'before the close')
	store_stdlib_builtin('store-close', [h]) or {}
	data := os.read_bytes(os.join_path(root, store_ft_file)) or { panic('ft.idx') }
	assert !data.bytestr().contains('sha2-256:'), 'no key text in ft.idx'
	h2 := sfi_open('file://${root}')
	mut ms2 := sfi_ms(h2)
	assert ms2.ft_ix.loaded, 'the Index read back from ft.idx'
	assert ms2.ft_ix.rebuilds == 0
	sfi_check(h2, 'reopened from digest keys')
	sfi_delete(h2, keys[20])
	sfi_check(h2, 'reopened, then a delete')
	store_stdlib_builtin('store-close', [h2]) or {}
}

fn sfi_krow(d u8, place u8) []u8 {
	mut r := []u8{len: 32, init: d}
	r << [place, u8(0), 0, 0]
	return r
}

// store.md §6.9 Segments: the key tables merge as one ordered merge of the
// sorted tables, streamed to the file — sorted by digest, a digest in more
// than one table kept from the newest (a key put again), no temporary left
fn test_the_key_tables_merge_streamed_newest_row_kept() {
	dir := os.join_path(os.temp_dir(), 'cx_store_sfi_ktab_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	rows := [[sfi_krow(1, 10), sfi_krow(4, 11), sfi_krow(9, 12)], [sfi_krow(2, 20), sfi_krow(4, 21)],
		[][]u8{}, [sfi_krow(0, 40), sfi_krow(9, 41), sfi_krow(200, 42)]]
	mut tabs := []SftMap{}
	for i, rs in rows {
		mut b := []u8{}
		for r in rs {
			b << r
		}
		p := os.join_path(dir, 'k${i}.ftk')
		sft_write(p, b) or { panic(err) }
		tabs << sft_map(p) or { panic(err) }
	}
	out := os.join_path(dir, 'merged.ftk')
	sft_ktab_merge(tabs, out) or { panic(err) }
	got := os.read_bytes(out) or { panic(err) }
	mut want := []u8{}
	for r in [sfi_krow(0, 40), sfi_krow(1, 10), sfi_krow(2, 20), sfi_krow(4, 21), sfi_krow(9, 41),
		sfi_krow(200, 42)] {
		want << r
	}
	assert got == want
	assert !os.exists(out + '.tmp')
	for t in tabs {
		t.unmap()
	}
	// more rows than the 64 KB buffer: every one written, in order
	mut big := []u8{}
	mut big2 := []u8{}
	for i in 0 .. 4000 {
		mut r := []u8{len: 32}
		r[0] = u8(i >> 8)
		r[1] = u8(i)
		r << [u8(i % 2), 0, 0, 0]
		if i % 2 == 0 {
			big << r
		} else {
			big2 << r
		}
	}
	sft_write(os.join_path(dir, 'b0.ftk'), big) or { panic(err) }
	sft_write(os.join_path(dir, 'b1.ftk'), big2) or { panic(err) }
	bt := [sft_map(os.join_path(dir, 'b0.ftk')) or { panic(err) },
		sft_map(os.join_path(dir, 'b1.ftk')) or { panic(err) }]
	sft_ktab_merge(bt, out) or { panic(err) }
	g2 := os.read_bytes(out) or { panic(err) }
	assert g2.len == 4000 * sft_ktab_rec
	for i in 0 .. 4000 {
		assert g2[i * sft_ktab_rec] == u8(i >> 8) && g2[i * sft_ktab_rec + 1] == u8(i)
	}
	for t in bt {
		t.unmap()
	}
}
