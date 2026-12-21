module store

import code { caps_set_all, did_key_from_seed, err_code_of, is_err_value, render_canonical }
import cx
import net
import net.http
import os
import testenv
import time

// store_path_corpus_test.v — store.md §12 (cx-platform-store#38): a store path
// query answers, per document in doc order, exactly the matches the in-memory
// CXPath evaluator answers over that document (`cx select PATH`, code.md §5.5),
// or refuses CXER5012 before any row. The corpus below runs through
// `$store:query` and `$store:source` on mem://, file:// and cx-store:// (a
// spawned `cx store-serve` over the store wire) and compares every case with
// the in-memory answer: the rows (payload and doc= per row), the error code
// when the evaluator raises, and the refusal set, which is pinned case by case
// (a fix that refused everything would fail here).
//
// The xpath_31_parity cases (cx-core-code conformance/xpath_31_parity.cxd)
// are carried with their documents spelled as CX, plus the store's own forms
// and the two probes the issue names: `//order[= $_/status "open"]` (a child
// predicate: 1 row in memory, 0 from the store before the fix) and `//t[1]`
// (a position: the first t per document, every t from the store before).

struct SpcCase {
	id     string
	docs   []string
	path   string
	refuse bool // the store refuses CXER5012 (the evaluator takes no path here)
}

fn spc_cases() []SpcCase {
	users3 := '[users [user id=1] [user id=2] [user id=3]]'
	items3 := '[doc [item n=1] [item n=2] [item n=3]]'
	ages := '[users [user age=20] [user age=25] [user age=30]]'
	tree := '[r [g [t a=1] [t a=2]] [g [t a=3]]]'
	orders := '[orders [order id=1 [status open] [line sku=x qty=2]] [order id=2 [status closed] [line sku=y qty=1]] [order id=3 [line sku=x qty=5]]]'
	return [
		// ── xpath_31_parity, the documents as CX ──
		SpcCase{'x001-descendant-or-self-name', [users3], '//user', false},
		SpcCase{'x002-attribute-predicate-typed', ['[users [user id=1 active=true] [user id=2 active=false]]'], "//user[= \$_@active 'true']", false},
		SpcCase{'x003-attribute-step', ['[users [user email="a@x.org"] [user email="b@x.org"]]'], '//user/@email', false},
		SpcCase{'x004-positional-predicate', [items3], '//item[2]', false},
		SpcCase{'x005-following-sibling-axis', [items3], '//item[1]/following-sibling::item', false},
		SpcCase{'x006-ancestor-axis', ['[doc [section [para "text"]]]'], '//para/ancestor::section', false},
		SpcCase{'x007-self-name-test', ['[doc [a] [b] [c]]'], '//*[or [= [\$name \$_] "a"] [= [\$name \$_] "c"]]', false},
		SpcCase{'x008-descendant-axis-explicit', ['[doc [x [y [z]]]]'], '//descendant::z', false},
		SpcCase{'x020-predicate-ge', [ages], '//user[>= \$_@age 25]', false},
		SpcCase{'x021-predicate-not-equal', ['[users [user role=admin] [user role=member]]'], "//user[!= \$_@role 'admin']", false},
		SpcCase{'x022-predicate-lt', ['[items [item price=5] [item price=10] [item price=15]]'], '//item[< \$_@price 10]', false},
		SpcCase{'x030-count-call', ['[users [user] [user] [user]]'], '[\$count //user]', true},
		SpcCase{'x031-name-paren-call', ['[doc [foo]]'], 'name(//foo)', true},
		SpcCase{'x035-last', [items3], '//item[= \$_position \$_last]', false},
		SpcCase{'x041-union', ['[doc [a id=1] [b id=2] [a id=3]]'], '//a | //b', true},
		SpcCase{'x042-string-concat', ['[doc]'], "'foo' || '-' || 'bar'", true},
		SpcCase{'x100-general-comparison', [ages], '//users/@age=25', true},
		SpcCase{'x101-xpath-for', ['[users [user email="a@x"]]'], 'for \$x in //user return \$x/@email', true},
		SpcCase{'x102-instance-of', ['[doc]'], '42 instance of xs:integer', true},
		// ── the two probes (cx-platform-store#38) ──
		SpcCase{'probe-child-predicate', [orders], '//order[= \$_/status "open"]', false},
		SpcCase{'probe-position', [tree, '[t a=9]', '[r [t a=10] [t a=11]]'], '//t[1]', false},
		// ── child predicates ──
		SpcCase{'child-exists', [orders], '//order[status]', false},
		SpcCase{'child-attr-compare', [orders], '//order[= \$_/line/@sku "x"]', false},
		SpcCase{'child-count', [tree], '//g[= [\$count \$_/t] 2]', false},
		SpcCase{'child-predicate-then-attr', [orders], '//order[= \$_/status "open"]/@id', false},
		SpcCase{'child-predicate-intermediate', [orders], '//order[status]/line', false},
		SpcCase{'child-not', [orders], '//order[not [status]]', false},
		SpcCase{'child-text', [orders], '//order/status/text()', false},
		// ── positions ──
		SpcCase{'position-2', [tree, '[r [t a=4]]'], '//t[2]', false},
		SpcCase{'position-step-sequence', [tree], '//g/t[1]', false},
		SpcCase{'position-then-attr', [tree], '//t[2]/@a', false},
		SpcCase{'position-of-filtered', [tree], '//t[> \$_@a 1][1]', false},
		SpcCase{'position-filter-of-position', [tree], '//t[1][> \$_@a 1]', false},
		SpcCase{'position-intermediate', [tree], '//g[2]/t', false},
		SpcCase{'position-last-per-doc', [tree, '[r [t a=4] [t a=5]]'], '//t[= \$_position \$_last]', false},
		SpcCase{'position-past-end', [tree], '//t[9]', false},
		// ── names, wildcards, anchoring (#768) ──
		SpcCase{'root-by-descendant', [tree], '//r', false},
		SpcCase{'root-absolute', [tree], '/r', false},
		SpcCase{'absolute-not-root', [tree], '/g', false},
		SpcCase{'absolute-steps', [tree], '/r/g/t', false},
		SpcCase{'absolute-then-descendant-axis', [tree], '/r/descendant::t', false},
		SpcCase{'mid-path-double-slash', [tree], '/r//t', true}, // the evaluator takes no mid-path `//` spelling
		SpcCase{'wildcard-children', [tree], '//g/*', false},
		SpcCase{'wildcard-all', ['[a [b [c]]]'], '//*', false},
		SpcCase{'attribute-wildcard', ['[r [t a=1 b=2]]'], '//t/@*', false},
		SpcCase{'attribute-head', [tree], '//@a', false},
		SpcCase{'attribute-typed-values', ['[r [i n=3 f=1.5 ok=true s=abc]]'], '//i/@*', false},
		SpcCase{'attr-exists', ['[r [t a=1] [t] [t a=2]]'], '//t[@a]', false},
		SpcCase{'parent-axis', [tree], '//t/parent::g', false},
		SpcCase{'no-match', [tree], '//missing', false},
		SpcCase{'multi-doc-order', [users3, '[root [user id=4]]', '[user id=5]'], '//user', false},
		// ── comparisons: the evaluator's own, type-strict ──
		SpcCase{'compare-numerals', ['[r [line price=10.0] [line price=9.5] [line price=3000000000]]'], '//line[> \$_@price 9.6]', false},
		SpcCase{'compare-decimal-equal', ['[r [line price=9.50] [line price=9.5] [line price=10]]'], '//line[= \$_@price 9.5]', false},
		SpcCase{'compare-absent-attr', ['[r [i] [i n=7]]'], '//i[> \$_@n 5]', false},
		SpcCase{'compare-unordered-raises', ['[r [i n=abc] [i n=7]]'], '//i[> \$_@n 5]', false},
		SpcCase{'compare-and', ['[r [i n=1] [i n=5] [i n=9]]'], '//i[and [> \$_@n 1] [< \$_@n 9]]', false},
		// ── what the store refuses ──
		SpcCase{'binding-read', [users3], '\$doc//user', true},
		SpcCase{'literal', [users3], '42', true},
	]
}

fn spc_refusals() int {
	return spc_cases().filter(it.refuse).len
}

// SpcWant is the in-memory answer for one case: rows (payloads in order, each
// with the index of its document), or the evaluator's error code.
struct SpcWant {
mut:
	rows   []string
	docs   []int
	errc   string
	refuse bool
}

// spc_inmem evaluates the path over each document the way `cx select` does:
// the in-memory CXPath evaluator, the document bound as $doc. A trailing
// attribute step's [name value] field is the store row's value (§6.2).
fn spc_inmem(c SpcCase) SpcWant {
	prog := cx.parse_program(c.path) or { return SpcWant{
		refuse: true
	} }
	body := prog.body
	if body !is cx.ProgramPathExpr {
		return SpcWant{
			refuse: true
		}
	}
	pe := body as cx.ProgramPathExpr
	attr_tail := pe.steps.len > 0 && pe.steps[pe.steps.len - 1].axis == .attribute
	mut w := SpcWant{}
	for di, text in c.docs {
		doc := spc_doc(text)
		// the cx select surface: the same count, independently
		sel := code.select_path_on_node(doc, c.path) or {
			return SpcWant{
				errc: spc_err_code(err)
			}
		}
		mut env := code.new_sandbox_env()
		env.bind_set('doc', doc)
		env.bind_set('input', doc)
		r := code.eval(body, mut env) or { return SpcWant{
			errc: spc_err_code(err)
		} }
		assert r.is_element() && r.element().name == '', '${c.id}: the evaluator answers a node set'
		assert r.element().items.len == sel.count, '${c.id}: eval vs cx select count'
		for it in r.element().items {
			mut row := it
			if attr_tail && it.is_element() && it.element().items.len == 1 {
				row = it.element().items[0]
			}
			w.rows << render_canonical(row)
			w.docs << di
		}
	}
	return w
}

fn spc_err_code(e IError) string {
	if e is code.EvalError {
		return e.code
	}
	return err_code_of(code.err_to_node(e))
}

fn spc_doc(text string) cx.Node {
	d := cx.parse(text) or { panic('doc: ${err}') }
	for n in d.elements {
		if n.is_element() {
			return n
		}
	}
	panic('doc: no element in ${text}')
}

// spc_got runs one case through `$store:query` (and `$store:source`) on an
// open handle seeded with the case's documents, answering rows the way
// SpcWant holds them (the doc= of each row mapped to its document's index).
fn spc_got(h cx.Node, c SpcCase, hashes []string) SpcWant {
	r := store_stdlib_builtin_inner('store-query', [h, cx.mk_string(c.path)]) or {
		panic('${c.id}: query: ${err}')
	}
	if is_err_value(r) {
		code_ := err_code_of(r)
		if code_ == 'cx-err:CXER5012' {
			return SpcWant{
				refuse: true
			}
		}
		return SpcWant{
			errc: code_
		}
	}
	mut w := SpcWant{}
	assert r.is_element(), '${c.id}: query answers a relation: ${render_canonical(r)}'
	for it in r.element().items {
		assert it.is_element() && it.element().name == 'result' && it.element().items.len == 1, '${c.id}: one [result doc= source= MATCH] per row: ${render_canonical(it)}'
		w.rows << render_canonical(it.element().items[0])
		w.docs << hashes.index(sw_attr(it.element(), 'doc'))
	}
	// source = the same scan's payloads
	s := store_stdlib_builtin_inner('store-source', [h, cx.mk_string(c.path)]) or {
		panic('${c.id}: source: ${err}')
	}
	assert !is_err_value(s), '${c.id}: source raised where query answered: ${render_canonical(s)}'
	mut srows := []string{}
	if s.is_element() {
		for it in s.element().items {
			srows << render_canonical(it)
		}
	}
	assert srows == w.rows, '${c.id}: source payloads == query payloads\n  source ${srows}\n  query  ${w.rows}'
	return w
}

// spc_run seeds a fresh handle per case (open_fn) and grades every case;
// answers (cases, refused).
fn spc_run(label string, keep bool, open_fn fn (string) cx.Node) (int, int) {
	mut n := 0
	mut refused := 0
	for c in spc_cases() {
		h := open_fn(c.id)
		mut hashes := []string{}
		for d in c.docs {
			p := store_stdlib_builtin_inner('store-put-doc-text', [h, cx.mk_string(d)]) or {
				panic('${label} ${c.id}: put: ${err}')
			}
			assert !is_err_value(p), '${label} ${c.id}: put: ${render_canonical(p)}'
			hashes << sw_scalar(p)
		}
		want := spc_inmem(c)
		got := spc_got(h, c, hashes)
		if c.refuse {
			assert got.refuse, '${label} ${c.id}: `${c.path}` must refuse CXER5012 before any row, got ${got}'
			refused++
		} else {
			assert !want.refuse, '${c.id}: the corpus says the evaluator takes `${c.path}`'
			assert !got.refuse, '${label} ${c.id}: `${c.path}` refused, the evaluator answers ${want}'
			assert got.errc == want.errc, '${label} ${c.id}: `${c.path}` error code ${got.errc} vs in memory ${want.errc}'
			assert got.rows == want.rows, '${label} ${c.id}: `${c.path}` rows\n  store     ${got.rows}\n  in memory ${want.rows}'
			assert got.docs == want.docs, '${label} ${c.id}: `${c.path}` rows by document ${got.docs} vs ${want.docs}'
		}
		if !keep {
			store_stdlib_builtin_inner('store-close', [h]) or {}
		}
		n++
	}
	println('store path corpus ${label}: ${n} cases identical to the in-memory evaluator (${refused} refused CXER5012, ${n - refused} answered)')
	return n, refused
}

fn spc_open(url string) cx.Node {
	caps_set_all()
	h := store_open_impl(url, '', '', false, true, map[string]string{})
	assert !is_err_value(h), 'open ${url}: ${render_canonical(h)}'
	return h
}

fn test_the_path_corpus_on_mem_answers_as_in_memory() {
	n, refused := spc_run('mem://', false, fn (id string) cx.Node {
		return spc_open('mem://spc-${id}')
	})
	assert n == spc_cases().len && refused == spc_refusals()
}

fn test_the_path_corpus_on_file_answers_as_in_memory() {
	root := os.join_path(os.temp_dir(), 'cx-spc-file-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n, _ := spc_run('file://', false, fn [root] (id string) cx.Node {
		return spc_open('file://${root}/${id}')
	})
	assert n == spc_cases().len
}

fn spc_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	port := l.addr() or { return 0 }.port() or { return 0 }
	l.close() or {}
	return port
}

// The service handle: one spawned `cx store-serve` (the binary under test)
// with an XSP listener over a file:// mount; each case runs on its own mount
// path is not possible on one daemon, so each case deletes the previous
// case's documents first (the daemon's store is the case's corpus).
fn test_the_path_corpus_on_cx_store_answers_as_in_memory() {
	cxbin := testenv.cx_bin()
	if !os.exists(cxbin) {
		eprintln('store path corpus cx-store://: SKIP — no cx binary at ${cxbin}')
		return
	}
	cport := spc_free_port()
	xport := spc_free_port()
	assert cport != 0 && xport != 0
	tmp := os.join_path(os.temp_dir(), 'cx-spc-svc-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
	sseed := []u8{len: 32, init: 0x16}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_SPC_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x15}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_SPC_CSEED', cseed.hex(), true)
	cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_SPC_SEED"]
    [policy mode=floor floor="guest"]]
  [workers query-pool=2]]'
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
		sw_kv('xsp-seed-env', cx.mk_string('CX_SPC_CSEED')),
	])
	h := store_stdlib_builtin_inner('store-open-opts', [
		cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/'),
		idopts,
	]) or { panic('xsp open: ${err}') }
	assert !is_err_value(h), 'xsp open: ${render_canonical(h)}'
	n, refused := spc_run('cx-store://', true, fn [h] (id string) cx.Node {
		// one daemon store: empty it, so the case's documents are the corpus
		l := store_stdlib_builtin_inner('store-list-docs', [h]) or { panic('list: ${err}') }
		if l.is_element() {
			for it in l.element().items {
				d := store_stdlib_builtin_inner('store-delete-doc', [h, cx.mk_string(sw_scalar(it))]) or {
					panic('delete: ${err}')
				}
				assert !is_err_value(d), 'delete: ${render_canonical(d)}'
			}
		}
		return h
	})
	assert n == spc_cases().len && refused == spc_refusals()
}
