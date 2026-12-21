module store

import code { caps_set_all, did_key_from_seed, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_query_count_test.v — store.md §6.5 `PATH/NAME` (a child's own text in
// the range index) and §6.5c `query-count` (cx-platform-store#62/#65): a
// child-text index seeks `[OP $_/NAME LIT]` with the scan's rows; query-count
// answers what `$count` of the query answers, from the indexes (no document
// decoded) where they answer every final-step predicate and PATH reaches one
// element a document, else from the scan.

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

fn qc_open(url string, range string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if range != '' {
		if e := store_range_apply(h, range) {
			panic('range-index: ${render_canonical(e)}')
		}
	}
	return h
}

fn qc_put(h cx.Node, text string) {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or { panic('put: ${err}') }
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
}

// the rows (document, payload) or the error value, as text — the source=
// names the store, so it is left out
fn qc_rows(h cx.Node, path string) string {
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

fn qc_nrows(h cx.Node, path string) int {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	assert !is_err_value(r), 'query `${path}`: ${render_canonical(r)}'
	return if r.is_element() { r.element().items.len } else { 0 }
}

fn qc_count(h cx.Node, path string) int {
	r := store_stdlib_builtin_inner('store-query-count', [h, store_str(path)]) or { panic('count: ${err}') }
	assert !is_err_value(r), 'query-count `${path}`: ${render_canonical(r)}'
	return int(sw_scalar(r).i64())
}

fn qc_set(h cx.Node) &RangeIndexSet {
	ms := store_for_guard(h) or { panic('no store') }
	return ms.range_ix
}

const qc_docs = ['[doc id=1 lat=12.5 lon=15.25 [status held]]', "[doc id=2 lat=40.0 lon=15.0 [status 'held']]",
	'[doc id=3 lat=19.999 lon=10.0 [status open]]', '[doc id=4 lat=-5.5 lon=12.0 [status closed]]',
	'[doc id=5 lat=10 lon=19 [status held]]', '[doc id=6 lat=15.5 lon=25.0 [title t]]',
	'[other id=7 lat=12 lon=12 [status held]]']

fn test_a_child_text_index_seeks_with_the_scans_rows() {
	plain := qc_open('mem://qc-plain', '')
	ix := qc_open('mem://qc-ix', '//doc/status')
	for d in qc_docs {
		qc_put(plain, d)
		qc_put(ix, d)
	}
	for q in ['//doc[= \$_/status "held"]', "//doc[= 'open' \$_/status]", "//doc[= \$_/status 'nope']"] {
		assert qc_rows(ix, q) == qc_rows(plain, q), '`${q}` indexed ≡ scan'
		set := qc_set(ix)
		assert set.last_seek, '`${q}` seeks on //doc/status'
		assert set.last_candidates == qc_nrows(plain, q), '`${q}` visits only its rows: ${set.last_candidates}'
	}
	// an ordered comparison of a child raises in the evaluator: no seek, the
	// scan's raise alike
	oq := '//doc[> \$_/status "d"]'
	assert qc_rows(ix, oq) == qc_rows(plain, oq)
	assert qc_rows(ix, oq).contains('cx-err:'), 'the evaluator raises on `${oq}`'
	assert !qc_set(ix).last_seek, '`${oq}` takes no seek'
	// a malformed spec still refuses by name
	h := qc_open('mem://qc-bad', '')
	assert store_range_apply(h, '//doc/[x]') != none
}

fn test_query_count_answers_the_querys_count_from_the_indexes() {
	plain := qc_open('mem://qc-cplain', '')
	ix := qc_open('mem://qc-cix', '//doc/status //doc/@lat //doc/@lon')
	for d in qc_docs {
		qc_put(plain, d)
		qc_put(ix, d)
	}
	// (path, answered from the index?)
	cases := [
		['//doc[= \$_/status "held"]', 'yes'],
		['//doc[and [>= \$_@lat 10] [< \$_@lat 20] [>= \$_@lon 10] [< \$_@lon 20]]', 'yes'],
		['//doc[>= \$_@lat 10][< \$_@lat 20]', 'yes'],
		['//doc[and [= \$_/status "held"] [< \$_@lat 20]]', 'yes'],
		['//doc[> \$_@lat 12.5]', 'yes'],
		['//doc[<= \$_@lat 12.5]', 'yes'],
		['//doc[= \$_@lat 10]', 'yes'],
		['//doc[and [> \$_@lon 12] [<= \$_@lon 15.25] [>= \$_@lat 10]]', 'yes'],
		["//doc[= \$_/status 'open']", 'yes'],
		// another predicate, an unindexed name, a non-final step: the scan
		['//doc[= \$_/status "held"][= \$_@id 1]', 'no'],
		['//doc[= \$_/title "t"]', 'no'],
		['//doc', 'no'],
		['//doc[= \$_/status "held"]/status', 'no'],
	]
	for c in cases {
		want := qc_nrows(plain, c[0])
		assert qc_count(plain, c[0]) == want, '`${c[0]}` without indexes counts its rows'
		got := qc_count(ix, c[0])
		assert got == want, '`${c[0]}` counts ${want}: ${got}'
		assert qc_set(ix).last_count_index == (c[1] == 'yes'), '`${c[0]}` answered from the index: ${c[1]}'
		if c[1] == 'yes' {
			// cx-platform-store#65: one interval an index, a bitset across them
			assert qc_set(ix).last_count_bounds, '`${c[0]}` counted by bounds'
		}
	}
	// a document reaching two //doc elements: rows are elements, so the scan counts
	qc_put(plain, '[doc id=8 [status held] [doc id=9 [status held]]]')
	qc_put(ix, '[doc id=8 [status held] [doc id=9 [status held]]]')
	q := '//doc[= \$_/status "held"]'
	assert qc_count(ix, q) == qc_nrows(plain, q)
	assert !qc_set(ix).last_count_index, 'two elements in one document: the scan counts'
}

fn qc_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

// store.md §6.5c on a cx-store+xsp:// handle: the daemon counts (the store
// wire's query-count op), the answer the local count gives
fn test_query_count_on_a_cx_store_handle_counts_on_the_daemon() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('query-count wire: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := qc_free_port()
	xport := qc_free_port()
	assert cport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-qcw-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x46}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_QCW_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x45}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_QCW_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store" range-index="//doc/status //doc/@lat //doc/@lon"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_QCW_SEED"]
    [policy mode=floor floor="guest"]]]'
	cfg_path := os.join_path(tmp, 'svc.cx')
	os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c',
		'exec "${cxbin}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${xport} --allow-env >"${tmp}/daemon.log" 2>&1'])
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
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_QCW_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	local := qc_open('mem://qc-wlocal', '//doc/status //doc/@lat //doc/@lon')
	for d in qc_docs {
		qc_put(hx, d)
		qc_put(local, d)
	}
	for q in ['//doc[= \$_/status "held"]', '//doc[and [>= \$_@lat 10] [< \$_@lat 20] [>= \$_@lon 10] [< \$_@lon 20]]',
		'//doc', '//doc[= \$_/title "t"]'] {
		assert qc_count(hx, q) == qc_count(local, q), '`${q}` on the daemon counts as locally'
	}
	// a path the scan refuses is refused through the wire
	r := store_stdlib_builtin_inner('store-query-count', [hx, store_str('[x')]) or { panic('count: ${err}') }
	assert is_err_value(r), render_canonical(r)
}
