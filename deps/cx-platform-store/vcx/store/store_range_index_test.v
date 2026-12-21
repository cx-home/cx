module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

// store_range_index_test.v — store.md §6.5 (cx-private#800 member 2, #798):
// the typed value-range index. The campaign's invariant 4 (indexed ≡ naive,
// byte-identical): every query over a store with a declared index answers the
// relation the SAME documents answer on a store without one, and a seek
// visits fewer documents than the scan (the witness RangeIndexSet records).

fn rix_open(url string, decl string) cx.Node {
	caps_set_all()
	mut auth := map[string]string{}
	h := store_open_impl(url, '', '', false, true, auth)
	assert !is_err_value(h), 'open: ${render_canonical(h)}'
	if decl != '' {
		if e := store_range_apply(h, decl) {
			panic('declare: ${render_canonical(e)}')
		}
	}
	return h
}

fn rix_put(h cx.Node, text string) string {
	r := store_stdlib_builtin_inner('store-put-doc-text', [h, store_str(text)]) or {
		panic('put: ${err}')
	}
	assert !is_err_value(r), 'put: ${render_canonical(r)}'
	return sw_scalar(r)
}

fn rix_query(h cx.Node, path string) string {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	// the source= provenance names the store's own URL — compare the rows
	mut rows := []string{}
	if r.is_element() {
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

// rix_raises: the query's answer is an error value (the evaluator raised)
fn rix_raises(h cx.Node, path string) bool {
	r := store_stdlib_builtin_inner('store-query', [h, store_str(path)]) or { panic('query: ${err}') }
	return is_err_value(r)
}

fn rix_witness(h cx.Node) (bool, int) {
	ms := store_for_guard(h) or { panic('no store') }
	if ms.range_ix == unsafe { nil } {
		return false, -1
	}
	return ms.range_ix.last_seek, ms.range_ix.last_candidates
}

const rix_docs = ['[order id=1 [line qty=2 price=10.0]]', '[order id=2 [line qty=4 price=9.5]]',
	'[order id=3 [line qty=1 price=12] [line qty=7 price=3000000000]]',
	'[order id=4 [line qty=3 price=abc]]', '[order id=5 [line qty=9]]',
	'[order id=6 [line qty=5 price=-7.25] [note price=1]]', '[order id=7 [line qty=6 price="9.50"]]',
	'[order id=8 [line qty=2 price=b]]']

const rix_queries = ['//line[> $_@price 9.6]', '//line[>= $_@price 9.5]', '//line[< $_@price 0]',
	'//line[<= $_@price 10]', '//line[= $_@price 9.5]', "//line[= $_@price '9.50']",
	'//line[> $_@price "a"]', '//line[< $_@price "b"]', '//line[= $_@price abc]',
	'//line[> $_@price 2147483647]', '//line[and [> $_@price 1] [< $_@price 11]]',
	'//line[and [> $_@price 1] [> $_@qty 3]]', '//line[> $_@qty 3]', '//line[!= $_@price 9.5]',
	'//line', '//order/line[> $_@price 9.6]', '//line[> $_@price 9.6]/@qty']

fn test_range_index_equals_scan() {
	plain := rix_open('mem://rix-plain', '')
	ix := rix_open('mem://rix-ix', '//line/@price //line/@qty')
	for d in rix_docs {
		assert rix_put(plain, d) == rix_put(ix, d)
	}
	for q in rix_queries {
		want := rix_query(plain, q)
		got := rix_query(ix, q)
		assert got == want, 'indexed ≡ naive for `${q}`:\n  indexed ${got}\n  naive   ${want}'
	}
	// the seek witness: an indexed conjunct visits only its candidates. The
	// price values mix strings with numerals, and the evaluator's ordered
	// comparison of a string with a number raises (store.md §12,
	// cx-platform-store#38), so an ordered seek here could hide that error in
	// a pruned document: it is the scan, and both stores answer the error.
	raised := rix_raises(ix, '//line[> $_@price 9.6]')
	seek, n := rix_witness(ix)
	assert !seek && n == rix_docs.len, 'a mixed-family ordered conjunct scans: ${seek} ${n}'
	assert raised && rix_raises(plain, '//line[> $_@price 9.6]'), 'the evaluator raises on "abc" > 9.6, indexed and naive alike'
	_ := rix_query(ix, '//line[= $_@price 9.5]')
	seek2, n2 := rix_witness(ix)
	// order 7's "9.50" is a quoted string: the evaluator's = never equates it
	// with the number 9.5 (the rows above are the scan's), and the index keeps
	// it in the text order, so the seek visits order 2 only (cx-platform-store#58:
	// each value kept once, in its own family's order)
	assert seek2 && n2 == 1, '= 9.5 visits order 2: ${n2}'
	// a shape no index answers is the full scan
	_ := rix_query(ix, '//line[!= $_@price 9.5]')
	seek3, n3 := rix_witness(ix)
	assert !seek3 && n3 == rix_docs.len, '!= scans: ${seek3} ${n3}'
	// a path the index does not cover is the full scan
	_ := rix_query(ix, '//order/line[> $_@price 9.6]')
	seek4, _ := rix_witness(ix)
	assert !seek4, 'another path never seeks'
}

// One family per index: every value an exact numeral, or every value a
// string — the evaluator orders each pair, so an ordered conjunct seeks and
// the pruned documents could only have answered false (store.md §6.5).
const rix_num_docs = ['[order id=1 [line qty=2 price=10.0]]', '[order id=2 [line qty=4 price=9.5]]',
	'[order id=3 [line qty=1 price=12] [line qty=7 price=3000000000]]', '[order id=4 [line qty=3]]',
	'[order id=5 [line qty=5 price=-7.25] [note price=1]]', '[order id=6 [line qty=6 price=9.50]]']

const rix_num_queries = ['//line[> $_@price 9.6]', '//line[>= $_@price 9.5]', '//line[< $_@price 0]',
	'//line[<= $_@price 10]', '//line[= $_@price 9.5]', '//line[> $_@price 2147483647]',
	'//line[and [> $_@price 1] [< $_@price 11]]', '//line[> $_@price 9.6][1]',
	'//line[> $_@price 9.6]/@qty']

const rix_str_docs = ['[order id=1 [line sku="b"]]', '[order id=2 [line sku="ab"]]', '[order id=3 [line sku="10"]]',
	'[order id=4 [line sku="9"]]', '[order id=5 [line]]']

const rix_str_queries = ['//line[> $_@sku "a"]', '//line[< $_@sku "9"]', '//line[>= $_@sku "10"]',
	'//line[= $_@sku "ab"]']

fn test_range_index_seeks_within_one_family() {
	plain := rix_open('mem://rix-nplain', '')
	ix := rix_open('mem://rix-nix', '//line/@price')
	for d in rix_num_docs {
		assert rix_put(plain, d) == rix_put(ix, d)
	}
	for q in rix_num_queries {
		want := rix_query(plain, q)
		got := rix_query(ix, q)
		assert got == want, 'indexed ≡ naive for `${q}`:\n  indexed ${got}\n  naive   ${want}'
		assert !rix_raises(ix, q), '`${q}` answers rows: ${got}'
	}
	_ := rix_query(ix, '//line[> $_@price 9.6]')
	seek, n := rix_witness(ix)
	assert seek && n == 2, 'price > 9.6 visits orders 1 and 3 (10.0, 12, 3e9): ${seek} ${n}'
	// a quoted literal against numerals is an unordered pair: the scan
	sraised := rix_raises(ix, '//line[> $_@price "a"]')
	sseek, _ := rix_witness(ix)
	assert !sseek && sraised && rix_raises(plain, '//line[> $_@price "a"]'), 'a string literal over numerals scans and raises'
	// strings: a quoted literal seeks in code-point order — "10" < "9"
	splain := rix_open('mem://rix-splain', '')
	six := rix_open('mem://rix-six', '//line/@sku')
	for d in rix_str_docs {
		assert rix_put(splain, d) == rix_put(six, d)
	}
	for q in rix_str_queries {
		want := rix_query(splain, q)
		got := rix_query(six, q)
		assert got == want, 'indexed ≡ naive for `${q}`:\n  indexed ${got}\n  naive   ${want}'
		assert !rix_raises(six, q), '`${q}` answers rows: ${got}'
	}
	_ := rix_query(six, '//line[< $_@sku "9"]')
	tseek, tn := rix_witness(six)
	assert tseek && tn == 1, 'sku < "9" visits order 3 ("10") only: ${tseek} ${tn}'
}

fn test_range_index_follows_writes() {
	plain := rix_open('mem://rix-wplain', '')
	ix := rix_open('mem://rix-wix', '//line/@price')
	mut hashes := []string{}
	for d in rix_num_docs[..3] {
		rix_put(plain, d)
		hashes << rix_put(ix, d)
	}
	q := '//line[> $_@price 9.6]'
	assert rix_query(ix, q) == rix_query(plain, q)
	// appends fold in incrementally
	for d in rix_num_docs[3..] {
		rix_put(plain, d)
		rix_put(ix, d)
	}
	assert rix_query(ix, q) == rix_query(plain, q), 'after appends'
	// a delete rebuilds (the prefix witness breaks)
	for h in [plain, ix] {
		r := store_stdlib_builtin_inner('store-delete-doc', [h, store_str(hashes[0])]) or {
			panic('delete: ${err}')
		}
		assert !is_err_value(r), 'delete: ${render_canonical(r)}'
	}
	got := rix_query(ix, q)
	assert got == rix_query(plain, q), 'after a delete: ${got}'
	assert !got.contains(hashes[0]), 'the deleted order is gone'
	seek, _ := rix_witness(ix)
	assert seek
}

fn test_range_index_refuses_a_malformed_spec() {
	h := rix_open('mem://rix-bad', '')
	for bad in ['//line', '//line[> $_@price 1]/@price', '//*/@price'] {
		e := store_range_apply(h, bad) or { panic('`${bad}` must refuse') }
		assert sw_attr(e.element(), 'code') == 'cx-err:CXER0108', '${bad}: ${render_canonical(e)}'
	}
}

// store.md §6.5 resident cost (cx-platform-store#58: the three indexes
// reference#22's harness declares cost ~27 MB live at 100 k documents,
// ~270 MB at 1 M — nearly all of #58's 287.9 MB bar): every value is kept
// ONCE (an exact-family numeral in num, any other value in txt_non, no
// all-values copy), and equal texts share one string. Indexed ≡ scan still.
fn test_range_index_keeps_each_value_once() {
	ix := rix_open('mem://rix-once', '//doc/@lat //doc/status')
	plain := rix_open('mem://rix-once-plain', '')
	states := ['held', 'open', 'closed']
	for i in 0 .. 300 {
		d := '[doc id=${i} lat=${i % 90}.${i % 7} [status ${states[i % 3]}]]'
		rix_put(ix, d)
		rix_put(plain, d)
	}
	for q in ['//doc[>= \$_@lat 10.5]', '//doc[= \$_/status "held"]', "//doc[= \$_@lat '12.5']"] {
		assert rix_query(ix, q) == rix_query(plain, q), '`${q}` indexed ≡ scan'
	}
	ms := store_for_guard(ix) or { panic('no store') }
	mut seen := 0
	for x in ms.range_ix.ixs {
		total := x.num.len + x.pnum.len + x.txt_len()
		assert total == 300, '${x.spec}: 300 values kept once, got ${total}'
		if x.spec == '//doc/status' {
			assert x.ptexts.len == 3, 'three distinct texts held once: ${x.ptexts.len}'
			assert x.num.len == 0
		}
		seen++
	}
	assert seen == 2
}

// store.md §6.5 resident cost, step 2 (cx-platform-store#58): exact numerals
// are kept packed — a scaled integer and a position, no string — and seek,
// count and facet exactly as the string entries did: rows ≡ scan over every
// comparison, query-count ≡ the rows' count, facets name each value as the
// documents spell it ("9.50", "+5", "007"); a value that does not pack (past
// i64) unpacks the index to strings, the answers unchanged.
fn test_range_index_packs_its_numerals() {
	ix := rix_open('mem://rix-pack', '//p/@v')
	plain := rix_open('mem://rix-pack-plain', '')
	vals := ['9.50', '9.5', '+5', '007', '-0.25', '12', '3.125', '-12', '0', '0.0', '9.499', '10', '1000000', '-3.125']
	for i, v in vals {
		d := '[p id=${i} v=${v}]'
		rix_put(ix, d)
		rix_put(plain, d)
	}
	qs := ['//p[= \$_@v 9.5]', '//p[= \$_@v 9.500]', '//p[> \$_@v 9.5]', '//p[>= \$_@v 9.5]',
		'//p[< \$_@v 0]', '//p[<= \$_@v 0]', '//p[= \$_@v 7]', '//p[> \$_@v 3.1249]', '//p[< \$_@v -3.125]',
		'//p[and [> \$_@v -1] [<= \$_@v 10]]', '//p[= \$_@v 5]']
	for q in qs {
		assert rix_query(ix, q) == rix_query(plain, q), '`${q}` packed ≡ scan'
		ci := store_stdlib_builtin_inner('store-query-count', [ix, store_str(q)]) or { panic('count') }
		cp := store_stdlib_builtin_inner('store-query-count', [plain, store_str(q)]) or { panic('count') }
		assert render_canonical(ci) == render_canonical(cp), '`${q}` counts alike'
	}
	ms := store_for_guard(ix) or { panic('no store') }
	x := ms.range_ix.ixs[0]
	// every exact numeral packed (a spelling the evaluator types otherwise —
	// a string — sits in the text order, as before)
	assert x.packed && x.num.len == 0 && x.pnum.len + x.txt_len() == vals.len && x.pnum.len >= vals.len - 1, 'packed: ${x.packed} ${x.num.len} ${x.pnum.len} ${x.txt_len()}'
	fi := store_stdlib_builtin_inner('store-facets', [ix, store_str('//p/@v')]) or { panic('facets') }
	fp := store_stdlib_builtin_inner('store-facets', [plain, store_str('//p/@v')]) or { panic('facets') }
	assert render_canonical(fi).replace('answered=index', 'answered=scan') == render_canonical(fp), 'facets spell values as the documents do:\n  ${render_canonical(fi)}\n  ${render_canonical(fp)}'
	// a numeral past i64 unpacks the index; the answers stay the scan's
	rix_put(ix, '[p id=99 v=123456789012345678901234]')
	rix_put(plain, '[p id=99 v=123456789012345678901234]')
	for q in qs {
		assert rix_query(ix, q) == rix_query(plain, q), '`${q}` unpacked ≡ scan'
	}
	ms2 := store_for_guard(ix) or { panic('no store') }
	x2 := ms2.range_ix.ixs[0]
	assert !x2.packed && x2.pnum.len == 0 && x2.num.len + x2.txt_len() == vals.len + 1, 'unpacked: ${x2.packed} ${x2.num.len}'
}

// store.md §6.5 resident cost, step 3 (cx-platform-store#58): while an index
// holds at most 65,536 distinct texts its text order is kept packed — a text
// number and a position, 8 bytes a value, each text held once — and seeks,
// counts and facets answer exactly as the string entries did, across folds
// (appends merged into an ordered prefix); unpacked, the answers are the same.
fn test_range_index_packs_its_texts() {
	assert sizeof(TxtEnt) == 8, 'a packed text entry is 8 bytes: ${sizeof(TxtEnt)}'
	ix := rix_open('mem://rix-tpack', '//doc/@k //doc/status')
	plain := rix_open('mem://rix-tpack-plain', '')
	words := ['pear', 'apple', 'fig', 'kiwi', 'apple', 'date', 'b', 'banana', 'fig', 'zz']
	states := ['held', 'open', 'closed', 'open']
	qs := ['//doc[= \$_@k "fig"]', '//doc[< \$_@k "date"]', '//doc[<= \$_@k "date"]', '//doc[> \$_@k "fig"]',
		'//doc[>= \$_@k "fig"]', '//doc[= \$_@k "none"]', '//doc[and [> \$_@k "b"] [< \$_@k "kiwi"]]',
		'//doc[= \$_/status "open"]', '//doc[and [= \$_/status "held"] [>= \$_@k "c"]]']
	check := fn [ix, plain, qs] (what string) {
		for q in qs {
			assert rix_query(ix, q) == rix_query(plain, q), '${what}: `${q}` ≡ scan'
			ci := store_stdlib_builtin_inner('store-query-count', [ix, store_str(q)]) or { panic('count') }
			cp := store_stdlib_builtin_inner('store-query-count', [plain, store_str(q)]) or { panic('count') }
			assert render_canonical(ci) == render_canonical(cp), '${what}: `${q}` counts alike'
		}
		// facets name an @attr spec (store.md §6.5b); a PATH/NAME spec's facets are not ruled
		for f in ['//doc/@k'] {
			fi := store_stdlib_builtin_inner('store-facets', [ix, store_str(f)]) or { panic('facets') }
			fp := store_stdlib_builtin_inner('store-facets', [plain, store_str(f)]) or { panic('facets') }
			assert render_canonical(fi).replace('answered=index', 'answered=scan') == render_canonical(fp), '${what}: facets of ${f}'
		}
	}
	// three folds: each batch appended after a query ordered the prefix
	mut n := 0
	for batch in 0 .. 3 {
		for i in 0 .. 40 {
			d := '[doc id=${n} k=${words[(i * 7 + batch) % words.len]} [status ${states[(i + batch) % states.len]}]]'
			rix_put(ix, d)
			rix_put(plain, d)
			n++
		}
		check('fold ${batch}')
	}
	ms := store_for_guard(ix) or { panic('no store') }
	for x in ms.range_ix.ixs {
		assert x.tpacked && x.txt_non.len == 0 && x.ptxt.len == n, '${x.spec}: ${n} values packed (${x.ptxt.len}, strings ${x.txt_non.len})'
		want := if x.spec == '//doc/status' { 3 } else { 8 }
		assert x.ptexts.len == want, '${x.spec}: ${want} distinct texts held once: ${x.ptexts.len}'
	}
	// unpacked (the 65,537th distinct text's path): the same answers
	for x in ms.range_ix.ixs {
		mut m := unsafe { x }
		m.txt_unpack()
		assert !m.tpacked && m.txt_non.len == n && m.ptxt.len == 0
	}
	check('unpacked')
}
