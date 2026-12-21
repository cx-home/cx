module store

import code { caps_set_all, did_key_from_seed, err_code_of, is_err_value, render_canonical, ring2_registry_seal }
import cx
import net
import net.http
import os
import testenv
import time

// store_facets_test.v — store.md §6.5b (cx-platform-store#44): [$store:facets]
// counts one attribute's values by value and by range. On a store with the
// range index for the spec the counts come from the index (answered="index",
// no document decoded); they equal the grouping query's groups over the same
// documents (by value) and the path query's counts (by range); with a text
// query, only the documents the stored full-text index matches count; where
// the index's order is not the evaluator's, the same counts come from a scan;
// on a cx-store:// handle the daemon answers what a local call answers.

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

fn sfc_open(url string, decl string, ft bool) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if decl != '' {
		if e := store_range_apply(h, decl) {
			panic('declare: ${render_canonical(e)}')
		}
	}
	if ft {
		if e := store_ft_index_apply(h, 'true') {
			panic('ft-index: ${render_canonical(e)}')
		}
	}
	return h
}

fn sfc_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn sfc_delete(h cx.Node, key string) {
	r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(key)]) or {
		panic('delete: ${err}')
	}
	assert !is_err_value(r), 'delete: ${render_canonical(r)}'
}

fn sfc_facets(h cx.Node, spec string, opts []cx.MapEntry) cx.Node {
	mut args := [h, store_str(spec)]
	if opts.len > 0 {
		args << cx.mk_map(opts)
	}
	return store_stdlib_builtin_inner('store-facets', args) or { panic('facets: ${err}') }
}

// sfc_rows: the facet elements, rendered, in the answer's order
fn sfc_rows(r cx.Node) []string {
	assert r.is_element() && r.element().name == 'facets', 'facets: ${render_canonical(r)}'
	mut rows := []string{}
	for it in r.element().items {
		rows << render_canonical(it)
	}
	return rows
}

fn sfc_answered(r cx.Node) string {
	return sw_attr(r.element(), 'answered')
}

fn sfc_quote(src string) cx.Node {
	return cx.mk_element(cx.Element{
		name:  'cx:expr'
		items: [cx.mk_string(src)]
	})
}

// sfc_grouping: the grouping query of §6.5b over the store `h` — one
// [facet value=K count=N] per group of `$x@attr` at the elements PATH
// reaches, the elements without the attribute left out — rendered, sorted
fn sfc_grouping(h cx.Node, path string, attr string) []string {
	src := '[?for [in \$x [\$store:source \$s "${path}"]] [group-by \$x@${attr}] [yield [facet count=[\$count \$group] \$key]]]'
	mut env := code.new_sandbox_env()
	r := store_planar_query_env('store-query', [h, sfc_quote(src)], mut env) or {
		panic('grouping')
	}
	assert !is_err_value(r), 'grouping: ${render_canonical(r)}'
	mut rows := []string{}
	items := if r.is_element() { r.element().items } else { [r] }
	for it in items {
		if !it.is_element() {
			continue
		}
		// an element without the attribute groups under absence: no value
		e := it.element()
		if e.items.len != 1 || !e.items[0].is_scalar_node() {
			continue
		}
		rows << render_canonical(cx.mk_element(cx.Element{
			name:  'facet'
			attrs: [cx.Attribute{
				name:  'value'
				value: e.items[0].scalar_node().value
			}, e.attrs[0]]
		}))
	}
	rows.sort()
	return rows
}

// sfc_query_count: how many matches [$store:query h path] answers
fn sfc_query_count(h cx.Node, path string) int {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query') }
	assert !is_err_value(r), 'query ${path}: ${render_canonical(r)}'
	return if r.is_element() { r.element().items.len } else { 0 }
}

fn sfc_sorted(xs []string) []string {
	mut v := xs.clone()
	v.sort()
	return v
}

const sfc_docs = ['[order id="o1" [line sku=7 n=3] [line sku=12 n=40]]',
	'[order id="o2" [line sku=7.0 n=999] [line sku=3000000000 n=10]]',
	'[order id="o3" [line sku=-2 n=0] [line n=55]]', '[order id="o4" [line sku=12 n=100]]',
	'[order id="o5" [line sku=9.50 n=7] [line sku=9.5 n=1000]]',
	'[order id="o6" [line sku=7 n=250] [note sku=1]]', '[order id="o7" [line sku=2147483648 n=10]]']

fn test_facets_by_value_equal_the_grouping_query_and_come_from_the_index() {
	plain := sfc_open('mem://sfc-plain', '', false)
	ix := sfc_open('mem://sfc-ix', '//line/@sku //line/@n', false)
	for d in sfc_docs {
		assert sfc_put(plain, d) == sfc_put(ix, d)
	}
	r := sfc_facets(ix, '//line/@sku', [])
	assert sfc_answered(r) == 'index', render_canonical(r)
	assert sw_attr(r.element(), 'spec') == '//line/@sku'
	got := sfc_rows(r)
	want := sfc_grouping(plain, '//line', 'sku')
	assert sfc_sorted(got) == want, 'facets ${got}\n grouping ${want}'
	// ordered by value, numerals mathematically; a group's value is its first
	// in insertion order (7, not 7.0; 9.50, not 9.5)
	assert got == ['[facet value=-2 count=1]', '[facet value=7 count=3]', "[facet value='9.50' count=2]",
		'[facet value=12 count=2]', '[facet value=2147483648 count=1]',
		'[facet value=3000000000 count=1]'], '${got}'
	// the plain store (no index) answers the same counts from a scan
	s := sfc_facets(plain, '//line/@sku', [])
	assert sfc_answered(s) == 'scan', render_canonical(s)
	assert sfc_rows(s) == got
	// strings: code-point order, text equality ("9" and "09" are two values)
	sp := sfc_open('mem://sfc-str-plain', '', false)
	sx := sfc_open('mem://sfc-str-ix', '//item/@tag', false)
	for d in ['[doc [item tag="b"] [item tag="a"]]', '[doc [item tag="b"] [item tag="09"]]',
		'[doc [item tag="9"] [item tag="B"]]'] {
		sfc_put(sp, d)
		sfc_put(sx, d)
	}
	t := sfc_facets(sx, '//item/@tag', [])
	assert sfc_answered(t) == 'index'
	assert sfc_rows(t) == ["[facet value='09' count=1]", "[facet value='9' count=1]",
		'[facet value=B count=1]', '[facet value=a count=1]', '[facet value=b count=2]'], '${sfc_rows(t)}'
	assert sfc_sorted(sfc_rows(t)) == sfc_grouping(sp, '//item', 'tag')
}

fn test_facets_by_range_equal_the_path_query_counts() {
	plain := sfc_open('mem://sfr-plain', '', false)
	ix := sfc_open('mem://sfr-ix', '//line/@n', false)
	for d in sfc_docs {
		sfc_put(plain, d)
		sfc_put(ix, d)
	}
	bounds := [0, 10, 100, 1000]
	r := sfc_facets(ix, '//line/@n', [sw_kv('ranges', sfc_arr(bounds.map(cx.mk_int(it))))])
	assert sfc_answered(r) == 'index', render_canonical(r)
	rows := sfc_rows(r)
	assert rows.len == 3
	for i in 0 .. 3 {
		n := sfc_query_count(plain, '//line[and [>= \$_@n ${bounds[i]}] [< \$_@n ${bounds[i + 1]}]]')
		assert rows[i] == '[facet from=${bounds[i]} to=${bounds[i + 1]} count=${n}]', '${rows[i]} vs ${n}'
	}
	assert rows == ['[facet from=0 to=10 count=3]', '[facet from=10 to=100 count=4]',
		'[facet from=100 to=1000 count=3]']
	// string bounds over string values
	sp := sfc_open('mem://sfr-str', '//item/@tag', false)
	for d in ['[doc [item tag="apple"] [item tag="kiwi"]]', '[doc [item tag="melon"] [item tag="zebra"]]'] {
		sfc_put(sp, d)
	}
	t := sfc_facets(sp, '//item/@tag', [sw_kv('ranges', sfc_arr([cx.mk_string('a'),
		cx.mk_string('l'), cx.mk_string('z')]))])
	assert sfc_answered(t) == 'index'
	assert sfc_rows(t) == ['[facet from=a to=l count=2]', '[facet from=l to=z count=1]'], '${sfc_rows(t)}'
	// the plain store answers the same buckets from a scan
	s := sfc_facets(plain, '//line/@n', [sw_kv('ranges', sfc_arr(bounds.map(cx.mk_int(it))))])
	assert sfc_answered(s) == 'scan'
	assert sfc_rows(s) == rows
}

fn test_facets_of_a_text_query_count_only_the_documents_it_matches() {
	ix := sfc_open('mem://sft-ix', '//line/@sku', true)
	plain := sfc_open('mem://sft-plain', '', false)
	words := ['red', 'green', 'blue']
	mut hit := map[string]bool{}
	for i in 0 .. 60 {
		d := '[order id="o${i}" [line sku=${i % 5}] [line sku=${(i * 3) % 7}] [note "${words[i % 3]} ${words[(i / 3) % 3]}"]]'
		sfc_put(ix, d)
		sfc_put(plain, d)
		if i % 3 == 1 || (i / 3) % 3 == 1 {
			hit['o${i}'] = true
		}
	}
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  'term'
			items: [cx.mk_string('green')]
		})]
	})
	r := sfc_facets(ix, '//line/@sku', [sw_kv('query', q)])
	assert sfc_answered(r) == 'index', render_canonical(r)
	// the expected counts: the lines of the orders the query matches
	orders := store_stdlib_builtin_inner('store-query', [plain, store_str('//order')]) or {
		panic('q')
	}
	mut cnt := map[string]int{}
	for it in orders.element().items {
		o := it.element().items[0].element()
		if sw_attr(o, 'id') !in hit {
			continue
		}
		for l in o.items {
			if l.is_element() && l.element().name == 'line' {
				cnt[sw_attr(l.element(), 'sku')]++
			}
		}
	}
	mut want := []string{}
	for k in 0 .. 7 {
		if c := cnt['${k}'] {
			want << '[facet value=${k} count=${c}]'
		}
	}
	assert sfc_rows(r) == want, '${sfc_rows(r)}\n want ${want}'
	// with ranges as well
	rr := sfc_facets(ix, '//line/@sku', [sw_kv('query', q), sw_kv('ranges', sfc_arr([
		cx.mk_int(0),
		cx.mk_int(3),
		cx.mk_int(7),
	]))])
	mut lo := 0
	mut hi := 0
	for k, c in cnt {
		if k.int() < 3 {
			lo += c
		} else {
			hi += c
		}
	}
	assert sfc_rows(rr) == ['[facet from=0 to=3 count=${lo}]', '[facet from=3 to=7 count=${hi}]']
	// a put after the facets is counted on the next call (the index's places follow it)
	sfc_put(ix, '[order id="o60" [line sku=6] [line sku=6] [note "green green"]]')
	r2 := sfc_facets(ix, '//line/@sku', [sw_kv('query', q)])
	assert sfc_answered(r2) == 'index'
	c6 := cnt['6'] or { 0 }
	mut want2 := want.filter(!it.starts_with('[facet value=6 '))
	want2 << '[facet value=6 count=${c6 + 2}]'
	assert sfc_rows(r2) == want2, '${sfc_rows(r2)}\n want ${want2}'
	// a store without ft-index answers the same counts from a scan
	plain_ix := sfc_open('mem://sft-noft', '//line/@sku', false)
	for i in 0 .. 60 {
		sfc_put(plain_ix, '[order id="o${i}" [line sku=${i % 5}] [line sku=${(i * 3) % 7}] [note "${words[i % 3]} ${words[(i / 3) % 3]}"]]')
	}
	s := sfc_facets(plain_ix, '//line/@sku', [sw_kv('query', q)])
	assert sfc_answered(s) == 'scan'
	assert sfc_rows(s) == want
}

fn test_facets_scan_where_the_index_order_is_not_the_evaluators() {
	// a float, a boolean and a mix of numerals and strings: equalities the
	// text order does not see — the scan answers, equal to the grouping query
	for docs in [['[d [e a=7] [e a=7.0e0] [e a=3]]', '[d [e a=true] [e a=3]]'],
		['[d [e a=7] [e a="7"] [e a=8]]', '[d [e a="x"]]']] {
		plain := sfc_open('mem://sfs-plain-${docs[0].len}', '', false)
		ix := sfc_open('mem://sfs-ix-${docs[0].len}', '//e/@a', false)
		for d in docs {
			sfc_put(plain, d)
			sfc_put(ix, d)
		}
		r := sfc_facets(ix, '//e/@a', [])
		assert sfc_answered(r) == 'scan', render_canonical(r)
		assert sfc_sorted(sfc_rows(r)) == sfc_grouping(plain, '//e', 'a'), '${sfc_rows(r)}'
	}
	// a range over values of another family raises the path query's error
	ix := sfc_open('mem://sfs-mixed', '//e/@a', false)
	sfc_put(ix, '[d [e a=7] [e a="x"]]')
	r := sfc_facets(ix, '//e/@a', [sw_kv('ranges', sfc_arr([cx.mk_int(0), cx.mk_int(10)]))])
	q := store_stdlib_builtin_inner('store-query', [ix, store_str('//e[and [>= \$_@a 0] [< \$_@a 10]]')]) or {
		panic('q')
	}
	assert is_err_value(q) && is_err_value(r), '${render_canonical(r)} / ${render_canonical(q)}'
	assert err_code_of(r) == err_code_of(q)
}

fn test_facets_follow_puts_and_deletes() {
	plain := sfc_open('mem://sfw-plain', '', false)
	ix := sfc_open('mem://sfw-ix', '//line/@sku', false)
	mut keys := []string{}
	for d in sfc_docs {
		keys << sfc_put(ix, d)
		sfc_put(plain, d)
	}
	assert sfc_sorted(sfc_rows(sfc_facets(ix, '//line/@sku', []))) == sfc_grouping(plain, '//line', 'sku')
	for d in ['[order id="o8" [line sku=7]]', '[order id="o9" [line sku=44]]'] {
		sfc_put(ix, d)
		sfc_put(plain, d)
	}
	r := sfc_facets(ix, '//line/@sku', [])
	assert sfc_answered(r) == 'index'
	assert sfc_sorted(sfc_rows(r)) == sfc_grouping(plain, '//line', 'sku')
	sfc_delete(ix, keys[0])
	sfc_delete(plain, keys[0])
	r2 := sfc_facets(ix, '//line/@sku', [])
	assert sfc_answered(r2) == 'index'
	assert sfc_sorted(sfc_rows(r2)) == sfc_grouping(plain, '//line', 'sku'), '${sfc_rows(r2)}'
}

fn test_facets_refuse_a_malformed_spec_or_options() {
	ix := sfc_open('mem://sfm', '//line/@sku', false)
	sfc_put(ix, '[order [line sku=1]]')
	for spec in ['//line', '//line[= \$_@sku 1]/@sku', ''] {
		r := sfc_facets(ix, spec, [])
		assert is_err_value(r) && err_code_of(r) == 'cx-err:CXER0108', '${spec}: ${render_canonical(r)}'
	}
	for o in [[sw_kv('ranges', sfc_arr([cx.mk_int(5)]))],
		[sw_kv('ranges', sfc_arr([cx.mk_int(5), cx.mk_int(1)]))],
		[sw_kv('ranges', sfc_arr([cx.mk_int(1), cx.mk_string('z')]))],
		[sw_kv('ranges', cx.mk_int(3))], [sw_kv('query', cx.mk_int(3))],
		[sw_kv('limit', cx.mk_int(3))]] {
		r := sfc_facets(ix, '//line/@sku', o)
		assert is_err_value(r) && err_code_of(r) == 'cx-err:CXER0108', '${render_canonical(cx.mk_map(o))}: ${render_canonical(r)}'
	}
}

fn sfc_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

fn test_facets_on_a_cx_store_handle_answer_the_local_facets() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('facets wire: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := sfc_free_port()
	gport := sfc_free_port()
	xport := sfc_free_port()
	assert cport != 0 && gport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-sfcw-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x36}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_SFCW_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x35}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_SFCW_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [grpc enabled=true addr="127.0.0.1:${gport}"]
  [stores [store name="main" url="file://${tmp}/store" ft-index=true range-index="//line/@sku"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_SFCW_SEED"]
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
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_SFCW_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts]) or { panic('xsp open: ${err}') }
	assert !is_err_value(hx), 'xsp open: ${render_canonical(hx)}'
	hg := store_stdlib_builtin_inner('store-open-opts', [
		cx.mk_string('cx-store+grpc://127.0.0.1:${gport}/main/'),
		idopts,
	]) or { panic('grpc open: ${err}') }
	assert !is_err_value(hg), 'grpc open: ${render_canonical(hg)}'
	local := sfc_open('mem://sfcw-local', '//line/@sku', true)
	for d in sfc_docs {
		assert sfc_put(hx, d) == sfc_put(local, d)
	}
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  'term'
			items: [cx.mk_string('o5')]
		})]
	})
	for o in [[]cx.MapEntry{}, [sw_kv('ranges', sfc_arr([cx.mk_int(0), cx.mk_int(10),
		cx.mk_int(5000000000)]))], [sw_kv('query', q)]] {
		want := sfc_facets(local, '//line/@sku', o)
		assert sfc_answered(want) == 'index'
		for h in [hx, hg] {
			got := sfc_facets(h, '//line/@sku', o)
			assert render_canonical(got) == render_canonical(want), '${render_canonical(cx.mk_map(o))} on ${render_canonical(h)}:\n  got  ${render_canonical(got)}\n  want ${render_canonical(want)}'
		}
	}
	// a malformed spec is refused by name through both wires
	for h in [hx, hg] {
		r := sfc_facets(h, '//line', [])
		assert is_err_value(r) && err_code_of(r) == 'cx-err:CXER0108', render_canonical(r)
	}
}

fn sfc_arr(items []cx.Node) cx.Node {
	return cx.mk_array_node(cx.ArrayNode{
		items: items
	})
}

// a program passes OPTS by name, as every defaulted parameter is passed, and
// builds its arrays and queries as the evaluator builds them
fn test_facets_from_a_program_take_their_options_by_name() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('facets program: SKIP — no cx binary at ${cxbin}')
		return
	}
	tmp := os.join_path(os.temp_dir(), 'cx-sfcp-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic(err) }
	defer {
		os.rmdir_all(tmp) or {}
	}
	src := "[?lib 'cx-platform/store' as=store]\n[?lib 'cx-stdlib/ft' as=ft]\n" +
		'[?let [= \$s [\$store:open-opts "mem://" {range-index: "//line/@n" ft-index: true}]]\n' +
		'      [= \$h [\$store:put-doc \$s [order [line n=5] [line n=150] [note "red"]]]]\n' +
		'      [= \$i [\$store:put-doc \$s [order [line n=50] [line n=250] [note "blue"]]]]\n' +
		'      [= \$b [0, 100, 200, 300]]\n' +
		'  ([\$store:facets \$s "//line/@n" opts={ranges: \$b}],\n' +
		'   [\$store:facets \$s "//line/@n" opts={ranges: \$b query: [\$ft:parse-query "red"]}],\n' +
		'   [\$store:facets \$s "//line/@n"])]\n'
	os.write_file(os.join_path(tmp, 'f.cx'), src) or { panic(err) }
	r := os.execute('${cxbin} --allow-all ${os.join_path(tmp, 'f.cx')}')
	assert r.exit_code == 0, r.output
	out := r.output
	assert out.contains("[facets spec='//line/@n' answered=index [facet from=0 to=100 count=2] [facet from=100 to=200 count=1] [facet from=200 to=300 count=1]]"), out
	assert out.contains("[facets spec='//line/@n' answered=index [facet from=0 to=100 count=1] [facet from=100 to=200 count=1] [facet from=200 to=300 count=0]]"), out
	assert out.contains('[facet value=5 count=1] [facet value=50 count=1] [facet value=150 count=1] [facet value=250 count=1]'), out
}

// store.md §6.5b with query:: a facet over a text query's documents counts the
// matched places' own entries — the runs of equal values and each position's
// entries are taken once per version of the range index, not once per call —
// and the counts stay the scan's across calls, a put, a delete and a query
// that matches most documents, by value and by range
fn test_facets_of_a_text_query_take_the_runs_once_per_version() {
	ix := sfc_open('mem://sfq-ix', '//line/@sku //line/@n', true)
	plain := sfc_open('mem://sfq-plain', '', false)
	words := ['red', 'green', 'blue', 'amber']
	mut keys := []string{}
	for i in 0 .. 120 {
		d := '[order id="o${i}" [line sku=${i % 9} n=${(i * 7) % 50}] [line sku=${(i * 5) % 11} n=${i % 50}] [note "${words[i % 4]} ${words[(i / 4) % 4]} ${if i % 10 == 0 {
			''
		} else {
			'common'
		}}"]]'
		keys << sfc_put(ix, d)
		sfc_put(plain, d)
	}
	qs := ['green', 'amber', 'common', 'nothere'].map(cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  'term'
			items: [cx.mk_string(it)]
		})]
	}))
	bounds := sfc_arr([cx.mk_int(0), cx.mk_int(10), cx.mk_int(25), cx.mk_int(50)])
	ms, _, _ := store_get_open(ix)
	vreq := sfc_parse(store_str('//line/@sku'), none) or { panic('req') }
	takes := fn [ms, vreq] () int {
		x := sfc_index(ms, vreq) or { panic('no index') }
		return x.grp_takes
	}
	same := fn [ix, plain, qs, bounds] (what string) {
		for q in qs {
			for spec in ['//line/@sku', '//line/@n'] {
				for with_ranges in [false, true] {
					mut o := [sw_kv('query', q)]
					if with_ranges {
						o << sw_kv('ranges', bounds)
					}
					a := sfc_facets(ix, spec, o)
					b := sfc_facets(plain, spec, o)
					assert sfc_answered(a) == 'index', '${what}: ${render_canonical(a)}'
					assert sfc_answered(b) == 'scan'
					assert sfc_rows(a) == sfc_rows(b), '${what} ${spec} ${with_ranges} ${render_canonical(q)}:\n${sfc_rows(a)}\n${sfc_rows(b)}'
				}
			}
		}
	}
	same('after the puts')
	t1 := takes()
	assert t1 >= 1
	same('again')
	assert takes() == t1, 'the runs were taken again at the same version'
	sfc_put(ix, '[order id="o120" [line sku=8 n=49] [line sku=8 n=49] [note "green common"]]')
	sfc_put(plain, '[order id="o120" [line sku=8 n=49] [line sku=8 n=49] [note "green common"]]')
	same('after a put')
	t2 := takes()
	assert t2 > t1, 'a put did not retake the runs'
	sfc_delete(ix, keys[1])
	sfc_delete(plain, keys[1])
	same('after a delete')
	assert takes() > t2, 'a delete did not retake the runs'
}

// store.md §6.5b (cx-platform-store#66, RULING 192): facets of a `PATH/NAME`
// spec — the own text of each NAME child of the elements PATH reaches — answer
// the same facets from the index (range-index="PATH/NAME") and from the scan:
// by value, by range of string bounds, and with a text query.
fn test_facets_of_a_child_text_spec_agree_index_and_scan() {
	ix := sfc_open('mem://sfc-child-ix', '//doc/status', true)
	plain := sfc_open('mem://sfc-child-plain', '', true)
	states := ['held', 'open', 'closed', 'open']
	words := ['red', 'green', 'blue']
	for i in 0 .. 40 {
		d := '[doc id="d${i}" [status ${states[i % 4]}] [note "${words[i % 3]}"]]'
		sfc_put(ix, d)
		sfc_put(plain, d)
	}
	// a doc with no status child and one whose status has no own text: no value
	for d in ['[doc id="n1" [note "red"]]', '[doc id="n2" [status [x 1]]]'] {
		sfc_put(plain, d)
	}
	q := cx.mk_element(cx.Element{
		name:  'query'
		items: [cx.mk_element(cx.Element{
			name:  'term'
			items: [cx.mk_string('green')]
		})]
	})
	rng := sfc_arr([cx.mk_string('a'), cx.mk_string('i'), cx.mk_string('p')])
	cases := [[]cx.MapEntry{}, [sw_kv('ranges', rng)], [sw_kv('query', q)],
		[sw_kv('ranges', rng), sw_kv('query', q)]]
	for opts in cases {
		ri := sfc_facets(ix, '//doc/status', opts)
		rp := sfc_facets(plain, '//doc/status', opts)
		assert sfc_answered(ri) == 'index', render_canonical(ri)
		assert sfc_answered(rp) == 'scan', render_canonical(rp)
		assert sfc_rows(ri) == sfc_rows(rp), 'index ≡ scan:\n  ${render_canonical(ri)}\n  ${render_canonical(rp)}'
	}
	by_value := sfc_rows(sfc_facets(plain, '//doc/status', []))
	assert by_value == ['[facet value=closed count=10]', '[facet value=held count=10]',
		'[facet value=open count=20]'], by_value.str()
	by_range := sfc_rows(sfc_facets(plain, '//doc/status', [sw_kv('ranges', rng)]))
	assert by_range == ['[facet from=a to=i count=20]', '[facet from=i to=p count=20]'], by_range.str()
}
