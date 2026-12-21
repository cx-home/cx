module cx

import crypto.sha256
import os

// hash_parse_alloc_422_test.v — https://github.com/cx-home/cx-core-code/issues/422: the node and
// text hashes and the parse of a large element allocate at most 2x its canonical bytes, linear in
// its children, with the same answers. The element is cx-platform-store#174's: an
// [index source= count= from=] of n [at identity= address= at=] children (connector#75's sync
// index). Every row is printed (and appended to $CX_T422_OUT: a passing test's stdout is not
// shown); allocation is gc_total_allocated's delta (vgc only; elsewhere the test skips).

const h422_bar = 2.0

// slice S1 of DESIGN-422 (https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7691702999):
// the datetime question asked in place leaves each hash lane its buffer — 0.96x / 0.92x and
// 3.71x on data main 1a80256b, 0.04x / 0.04x / 2.79x expected
const h422_s1_hash_bar = 0.10
const h422_s1_doc_bar = 2.85

// slices S2 + S3 (DESIGN-422 (2), https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7691813820):
// cx.parse_view at most 2x (1.94x on S2), and cx_text_hash_doc, answering parse_view's tree + the
// stream, at most 2x (3.71x on data main 1a80256b, 2.78x after S1; 1.93x expected)
const h422_view_bar = 2.0

// the addresses on store main 97b05a8a (cx-platform-store#174 M1): a fix keeps them
const h422_golden = {
	2400:  'sha2-256:cf22a17dff7343f1447cdcbb29e6aa9f41dfb86ed68d1dd5a218fb35e37a3969'
	12000: 'sha2-256:210f002685ce61e05f22d42b7a99b734af59fe940f77929c6dc79dc0d643ab4c'
}

fn h422_say(line string) {
	println(line)
	out := os.getenv('CX_T422_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

// h422_text is the index of n children as cx-platform-store#174's sda_index writes it
fn h422_text(n int) string {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

struct H422Row {
	canon int
	parse u64
	nhash u64
	thash u64
	tdoc  u64
	pview u64
}

fn h422_x(b u64, c int) f64 {
	return f64(b) / f64(c)
}

fn h422_run(n int) H422Row {
	text := h422_text(n)
	node := (parse(text) or { panic(err) }).elements[0]
	canon := cx_text_canonical(text) or { panic(err) }
	c := canon.len
	// the answers: the golden address, by every lane, and the old text lane's bytes
	old := cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
	assert old == h422_golden[n], 'n=${n}: the canonical text hashes to ${old}'
	nh := cx_node_hash(node) or { panic(err) }
	th := cx_text_hash(text) or { panic(err) }
	tc := cx_text_hash(canon) or { panic(err) }
	td, d := cx_text_hash_doc(text) or { panic(err) }
	assert nh == old && th == old && tc == old && td == old, 'n=${n}: node ${nh} text ${th} canon ${tc} doc ${td}'
	assert emit_cx(d) == emit_cx(parse(text) or { panic(err) })
	gc_collect()
	mut a0 := gc_total_allocated()
	_ := parse(canon) or { panic(err) }
	a_parse := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	_ := cx_node_hash(node) or { panic(err) }
	a_nhash := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	_ := cx_text_hash(canon) or { panic(err) }
	a_thash := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	_, _ := cx_text_hash_doc(canon) or { panic(err) }
	a_tdoc := gc_total_allocated() - a0
	gc_collect()
	a0 = gc_total_allocated()
	_ := parse_view(canon) or { panic(err) }
	a_pview := gc_total_allocated() - a0
	h422_say('T422 n=${n} canonical=${c} B cx.parse_view ${h422_x(a_pview, c):.2f}x | cx_text_hash_doc ${h422_x(a_tdoc,
		c):.2f}x (bar ${h422_view_bar}x each)')
	h422_say('T422 n=${n} canonical=${c} B parse ${h422_x(a_parse, c):.2f}x | cx_node_hash ${h422_x(a_nhash,
		c):.2f}x | cx_text_hash ${h422_x(a_thash, c):.2f}x | cx_text_hash_doc ${h422_x(a_tdoc,
		c):.2f}x (bar ${h422_bar}x) address ${old}')
	return H422Row{
		canon: c
		parse: a_parse
		nhash: a_nhash
		thash: a_thash
		tdoc:  a_tdoc
		pview: a_pview
	}
}

fn h422_linear(name string, small u64, big u64) {
	r := f64(big) / (5.0 * f64(small))
	h422_say('T422 linear ${name} 12000/(5 x 2400) = ${r:.3f} (bar 0.90..1.10)')
	assert r >= 0.9 && r <= 1.1, '${name}: 12,000 row is ${r:.3f} x five 2,400 rows'
}

// a hash's linearity row asserts the upper side only (JUDGE-422 (1)): a fixed buffer, bar 1's own
// sentence, reads under 0.90 once the rest of the cost is gone
fn h422_linear_upper(name string, small u64, big u64) {
	r := f64(big) / (5.0 * f64(small))
	h422_say('T422 linear ${name} 12000/(5 x 2400) = ${r:.3f} (bar <= 1.10)')
	assert r <= 1.1, '${name}: 12,000 row is ${r:.3f} x five 2,400 rows'
}

// The bar of each row (cx-core-code#422). Asserted: the node hash, whose stream needs no text.
// Printed, not asserted, until the parse's piece lands: the text hashes (a parse + the stream:
// the tree is their floor) and the parse itself, with the linearity of each.
fn test_hashes_and_parse_of_a_large_index_against_twice_its_canonical_bytes_422() {
	$if !vgc ? {
		eprintln('hash alloc 422: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	s := h422_run(2400)
	b := h422_run(12000)
	assert h422_x(b.nhash, b.canon) <= h422_bar, 'cx_node_hash ${h422_x(b.nhash, b.canon):.2f}x'
	assert h422_x(s.nhash, s.canon) <= h422_bar, 'cx_node_hash ${h422_x(s.nhash, s.canon):.2f}x'
	// slice S1 (JUDGE-422 (1), https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7693185938):
	// at 12,000 each hash lane allocates its buffer, the doc its tree and its buffer; at 2,400 the
	// same three numbers bound the cost a child, (bytes at 12,000 - bytes at 2,400) / (canonical at
	// 12,000 - canonical at 2,400) — the node lane's fixed 64 KiB buffer is 0.19x of the 2,400 text
	for row in [['cx_node_hash', '${b.nhash}', '${s.nhash}', '${h422_s1_hash_bar}'],
		['cx_text_hash', '${b.thash}', '${s.thash}', '${h422_s1_hash_bar}'],
		['cx_text_hash_doc', '${b.tdoc}', '${s.tdoc}', '${h422_s1_doc_bar}']] {
		big := row[1].u64()
		small := row[2].u64()
		bar := row[3].f64()
		x := h422_x(big, b.canon)
		slope := (f64(big) - f64(small)) / f64(b.canon - s.canon)
		h422_say('T422 S1 ${row[0]} at 12,000 ${x:.2f}x, a child (12,000 - 2,400) ${slope:.3f}x (bar ${bar}x)')
		assert x <= bar, 'S1 ${row[0]} ${x:.2f}x at 12,000 (bar ${bar}x)'
		assert slope <= bar, 'S1 ${row[0]} ${slope:.3f}x a child, 12,000 against 2,400 (bar ${bar}x)'
	}
	// slices S2 + S3 (DESIGN-422 (2), JUDGE-422 (1)'s rule): the view parse at both sizes; the doc
	// lane answering its tree at 12,000, and at 2,400 by the cost a child (the node lane's fixed
	// 64 KiB buffer is 0.19x of the 2,400 text)
	for r in [s, b] {
		assert h422_x(r.pview, r.canon) <= h422_view_bar, 'S2 cx.parse_view ${h422_x(r.pview,
			r.canon):.2f}x at ${r.canon} B (bar ${h422_view_bar}x)'
	}
	doc_slope := (f64(b.tdoc) - f64(s.tdoc)) / f64(b.canon - s.canon)
	h422_say('T422 S3 cx_text_hash_doc at 12,000 ${h422_x(b.tdoc, b.canon):.2f}x, a child (12,000 - 2,400) ${doc_slope:.3f}x (bar ${h422_view_bar}x)')
	assert h422_x(b.tdoc, b.canon) <= h422_view_bar, 'S3 cx_text_hash_doc ${h422_x(b.tdoc,
		b.canon):.2f}x at 12,000 (bar ${h422_view_bar}x)'
	assert doc_slope <= h422_view_bar, 'S3 cx_text_hash_doc ${doc_slope:.3f}x a child, 12,000 against 2,400 (bar ${h422_view_bar}x)'
	h422_linear('cx.parse_view', s.pview, b.pview)
	h422_linear_upper('cx_text_hash', s.thash, b.thash)
	h422_linear_upper('cx_text_hash_doc', s.tdoc, b.tdoc)
	h422_linear('cx.parse', s.parse, b.parse)
	// the parse's step 1 (its attribute array made at the head's count, not grown from two):
	// 5.40x on data main 7063520, 4.25x after it; step 2 (a bare value made once, the item stack
	// sized for a large input) 3.73x; step 3 (a typed-list body gathered on the item stack, the
	// outermost one keeping its buffer) 3.30x; step 4 (no empty-array block per element: vgc
	// gives `[]T{}` a block, ~45 B an element) — held at the step bar 3.0x. The issue's bar 2 stays
	// cx.parse <= 2x (dispatcher RULING 11:59 ET 12-12): this is a step, not the bar
	assert h422_x(b.parse, b.canon) <= 3.0, 'cx.parse ${h422_x(b.parse, b.canon):.2f}x (step bar 3.0x)'
	assert h422_x(s.parse, s.canon) <= 3.0, 'cx.parse at 2,400 ${h422_x(s.parse, s.canon):.2f}x (step bar 3.0x)'
}

// h422_kids is a top element `name` of n [c i= s=] children, its text
fn h422_kids(name string, n int) string {
	mut sb := []u8{cap: n * 40 + 32}
	sb << '[${name}'.bytes()
	for i in 0 .. n {
		sb << ' [c i=${i} s="${name}-${i}" [d]]'.bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

// The outermost body's items may be the item stack's own buffer (step 3): what follows it — a
// second top element of thousands of children, a nested body, a second parse — must not write
// into them. Each child is read back by its position.
fn test_a_large_body_keeps_its_items_while_the_parse_goes_on_422() {
	text := h422_kids('a', 3000) + '\n' + h422_kids('b', 2500) + '\n[e [f [g]]]'
	assert text.len > 65536
	d := parse(text) or { panic(err) }
	assert d.elements.len == 3
	for k, want in {
		'a': 3000
		'b': 2500
	} {
		top := d.elements[if k == 'a' { 0 } else { 1 }].element()
		assert top.name == k
		assert top.items.len == want
		for i, it in top.items {
			c := it.element()
			assert c.name == 'c', '${k}[${i}]'
			assert c.attrs.len == 2
			assert int(c.attrs[0].value.int_value()) == i, '${k}[${i}] i='
			assert c.attrs[1].value.string_value() == '${k}-${i}', '${k}[${i}] s='
			assert c.items.len == 1 && c.items[0].element().name == 'd'
		}
	}
	_ := parse(h422_kids('z', 4000)) or { panic(err) }
	assert d.elements[0].element().items[2999].element().attrs[1].value.string_value() == 'a-2999'
	assert emit_cx(d) == emit_cx(parse(text) or { panic(err) })
}

// h422_walk collects every element under `n`, `n` included
fn h422_walk(n Node, mut out []Node) {
	if n.kind() != .element {
		return
	}
	out << n
	for it in n.element().items {
		h422_walk(it, mut out)
	}
}

// the streamed address is the old one — sha256 of the strict-canonical text — for every
// element of the conformance corpus, by the node lane and by the text lane over its emission,
// and for every case file's whole text
fn test_the_streamed_address_is_the_canonical_texts_over_the_corpus_422() {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut nodes := 0
	mut streamed := 0
	mut texts := 0
	for f in files {
		src := os.read_file(f) or { continue }
		if canon := cx_text_canonical(src) {
			want := cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
			assert (cx_text_hash(src) or { panic(err) }) == want, f
			th, _ := cx_text_hash_doc(src) or { panic(err) }
			assert th == want, f
			texts++
		}
		d := parse(src) or { continue }
		mut els := []Node{}
		for top in d.elements {
			h422_walk(top, mut els)
		}
		for n in els {
			nodes++
			canon := cx_node_canonical(n) or { continue }
			want := cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
			assert (cx_node_hash(n) or { panic(err) }) == want, emit_cx(Document{ elements: [n] })
			if _ := nh_stream_node_address(n) {
				streamed++
			}
			text := emit_cx(Document{ elements: [n] })
			if tcanon := cx_text_canonical(text) {
				twant := cx_tag_address(cx_default_hash_algo, sha256.sum256(tcanon.bytes()).hex())
				assert (cx_text_hash(text) or { panic(err) }) == twant, text
			}
		}
	}
	h422_say('T422 corpus: ${texts} case texts, ${nodes} elements, ${streamed} streamed by the node lane')
	assert texts > 20 && nodes > 1000 && streamed > 100, '${texts} texts ${nodes} nodes ${streamed} streamed'
}

// ── slice S1's answers (DESIGN-422): the datetime and time question asked in place ─────────────
// A datetime or a time already in its canonical spelling stays in both hash lanes; one in another
// spelling leaves them (the canonical pass moves it) and answers the tree lane's address. Each
// spelling is read as an attribute value of the issue's child, alone and 2,400 times under the
// index, by the node lane, the text lane and the doc lane.
const h422_dt_canonical = [
	'2026-12-09T22:00:01Z',
	'2026-12-09T22:00:01.5Z',
	'2026-12-09T22:00:01.123456789Z',
	'2026-12-09T22:00:01',
	'2026-12-09T22:00:01.25',
	'2000-02-29T23:59:59Z',
	'12:30:00',
	'12:30:00.5',
	'23:59:59.000001',
]

const h422_dt_moves = [
	'2026-12-09T22:00:01.000Z',
	'2026-12-09T22:00:01.50Z',
	'2026-12-09T22:00:01.0',
	'2026-12-09T22:00:01+00:00',
	'2026-12-09T22:00:01-00:00',
	'2026-12-09T23:00:01+01:00',
	'2026-12-31T23:30:00-01:00',
	'2026-12-09T22:00:01.10+05:30',
	'12:30:00.50',
	'12:30:00.000',
]

fn h422_want(text string) string {
	canon := cx_text_canonical(text) or { panic('${err}: ${text}') }
	return cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
}

fn h422_dt_child(v string, i int) string {
	return '[at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a291" at="${v}"]'
}

fn h422_dt_index(v string, n int) string {
	mut sb := []u8{cap: n * 120 + 64}
	sb << '[index source="vendor/records" count=${n}'.bytes()
	for i in 1 .. n + 1 {
		sb << ' '.bytes()
		sb << h422_dt_child(v, i).bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

// every lane answers the tree lane's address; the text lane takes a canonical spelling and
// leaves another one to the parse; the node lane streams a canonical one and not another
fn h422_dt_check(v string, canonical bool) {
	for text in [h422_dt_child(v, 1), h422_dt_index(v, 3), '[r a="${v}"]', "[r a='${v}' b=1]"] {
		want := h422_want(text)
		assert (cx_text_hash(text) or { panic(err) }) == want, text
		th, d := cx_text_hash_doc(text) or { panic(err) }
		assert th == want, text
		assert emit_cx(d) == emit_cx(parse(text) or { panic(err) }), text
		node := (parse(text) or { panic(err) }).elements[0]
		assert (cx_node_hash(node) or { panic(err) }) == want, text
		lane := text_stream_address(text)
		streamed := nh_stream_node_address(node)
		if canonical {
			assert (lane or { '' }) == want, 'the text lane leaves canonical ${v}: ${text}'
			assert (streamed or { '' }) == want, 'the node lane leaves canonical ${v}: ${text}'
		} else {
			if got := lane {
				assert false, 'the text lane took ${v} (${got}), which the canonical pass moves: ${text}'
			}
			if got := streamed {
				assert false, 'the node lane streamed ${v} (${got}), which the canonical pass moves: ${text}'
			}
		}
	}
}

fn test_a_datetime_or_time_keeps_its_lane_only_in_its_canonical_spelling_422() {
	for v in h422_dt_canonical {
		h422_dt_check(v, true)
	}
	for v in h422_dt_moves {
		h422_dt_check(v, false)
	}
	h422_say('T422 S1 spellings: ${h422_dt_canonical.len} canonical keep both lanes, ${h422_dt_moves.len} in another spelling leave them — every one the tree lane\'s address')
}

// the alloc row of each canonical spelling: 12,000 children (the 64 KiB node-lane buffer is 0.05x of them) of the issue's shape carrying it
fn test_a_canonical_datetime_or_time_costs_each_hash_lane_only_its_buffer_422() {
	$if !vgc ? {
		eprintln('hash alloc 422 S1: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	for v in h422_dt_canonical {
		text := h422_dt_index(v, 12000)
		canon := cx_text_canonical(text) or { panic(err) }
		node := (parse(text) or { panic(err) }).elements[0]
		_ := cx_text_hash(canon) or { panic(err) }
		gc_collect()
		mut a0 := gc_total_allocated()
		_ := cx_node_hash(node) or { panic(err) }
		a_n := gc_total_allocated() - a0
		gc_collect()
		a0 = gc_total_allocated()
		_ := cx_text_hash(canon) or { panic(err) }
		a_t := gc_total_allocated() - a0
		xn := h422_x(a_n, canon.len)
		xt := h422_x(a_t, canon.len)
		h422_say('T422 S1 at="${v}" n=12000 canonical=${canon.len} B cx_node_hash ${xn:.2f}x | cx_text_hash ${xt:.2f}x (bar ${h422_s1_hash_bar}x)')
		assert xn <= h422_s1_hash_bar, 'cx_node_hash ${xn:.2f}x with at="${v}"'
		assert xt <= h422_s1_hash_bar, 'cx_text_hash ${xt:.2f}x with at="${v}"'
	}
}

// the in-place answers are canonical_dt_text's and canonical_time_text's own, over the grammar's
// spellings and its near-misses (a field out of range, another separator, a bare dot, a glued tail)
fn test_the_in_place_spelling_answers_are_the_canonical_texts_answers_422() {
	dates := ['2026-12-09', '2024-02-29', '2023-02-29', '2026-13-01', '2026-00-10', '2026-04-31',
		'0000-01-01', '9999-12-31', '2026-1-09x', '2026/12/09']
	seps := ['T', 't', ' ', '_']
	clocks := ['22:00:01', '00:00:00', '23:59:59', '24:00:00', '23:60:00', '23:59:60', '2:00:01x',
		'22-00-01']
	fracs := ['', '.', '.0', '.5', '.50', '.000', '.123456789', '.1230', '.x']
	tails := ['', 'Z', 'z', '+00:00', '-00:00', '+05:30', '-23:59', '+24:00', '+0530', '+05:30x',
		'+5:30', 'X', 'Zx', ' ']
	mut n := 0
	mut moved := 0
	for d in dates {
		for sp in seps {
			for c in clocks {
				for f in fracs {
					for t in tails {
						s := d + sp + c + f + t
						want := canonical_dt_text(s) != s
						assert dt_spelling_moves(s) == want, '${s}: canonical_dt_text gives ${canonical_dt_text(s)}'
						n++
						if want {
							moved++
						}
					}
				}
			}
		}
	}
	for c in clocks {
		for f in fracs {
			for t in ['', 'Z', '0', ' '] {
				s := c + f + t
				assert time_spelling_moves(s) == (canonical_time_text(s) != s), '${s}: canonical_time_text gives ${canonical_time_text(s)}'
				n++
			}
		}
	}
	h422_say('T422 S1 in-place answers: ${n} spellings, ${moved} datetimes moved — each the canonical text\'s answer')
	assert moved > 100
}

// ── slice S5 of DESIGN-422
// (https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7691702999): the five rows the
// judge of 12-12 left owed (https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7657523085),
// one named test each —
//   1. the fallback of a text the node lane refuses costs no more than the tree lane alone
//      (its hash read +33 % on 12-12): test_a_text_the_lanes_refuse_costs_the_tree_lane_alone_422
//   2. the text lane's miss contract: test_a_text_lane_miss_answers_none_costs_its_buffer_and_leaves_the_tree_lane_422
//   3. a deep narrow document: test_a_deep_narrow_document_parses_every_level_422
//   4. `=` in body text: test_an_equals_sign_in_body_text_is_text_422
//   5. the shared empty arrays: test_an_element_without_attributes_or_items_takes_appends_alone_422

// the tree lane alone: the parse, the passes, the canonical text, its digest
fn hg422_tree_address(text string) string {
	docs := parse_stream(text) or { panic(err) }
	mut parts := []string{cap: docs.len}
	for d in docs {
		parts << cx_canonical_doc_text(d) or { panic(err) }
	}
	canonical := parts.join('\n---\n') + '\n'
	return cx_tag_address(cx_default_hash_algo, sha256.sum256(canonical.bytes()).hex())
}

// the issue's index of n children, child `odd` (1-based; 0 none) carrying `odd_at` as its at=
fn hg422_index(n int, odd int, odd_at string) string {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		at := if i == odd { odd_at } else { '2026-12-09T22:00:01Z' }
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="${at}"]'.bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

// owed row 1: a text neither lane takes (a datetime the canonical pass moves, an anchor the
// passes resolve, a second document) is hashed by the tree lane, and the lanes' tries before it
// cost no more than 5 % over the tree lane alone
fn test_a_text_the_lanes_refuse_costs_the_tree_lane_alone_422() {
	texts := {
		'a moved datetime first': hg422_index(2400, 1, '2026-12-09T22:00:01+00:00')
		'a moved datetime last':  hg422_index(2400, 2400, '2026-12-09T23:00:01+01:00')
		'an anchor':              hg422_index(2400, 0, '').replace_once('[at identity=', '[at &a1 identity=')
		'two documents':          hg422_index(1200, 0, '') + '\n---\n' + hg422_index(1200, 0, '')
	}
	for name, text in texts {
		want := hg422_tree_address(text)
		assert (cx_text_hash(text) or { panic(err) }) == want, name
		// a stream of documents is not cx_text_hash_doc's: its multi-document path re-reads the
		// text with parse, which refuses one (on data main 1a80256b too)
		if name != 'two documents' {
			th, _ := cx_text_hash_doc(text) or { panic(err) }
			assert th == want, name
		}
		if _ := text_stream_address(text) {
			assert false, '${name}: the text lane took it'
		}
		$if vgc ? {
			_ := hg422_tree_address(text)
			gc_collect()
			mut a0 := gc_total_allocated()
			_ := hg422_tree_address(text)
			a_tree := gc_total_allocated() - a0
			gc_collect()
			a0 = gc_total_allocated()
			_ := cx_text_hash(text) or { panic(err) }
			a_hash := gc_total_allocated() - a0
			r := f64(a_hash) / f64(a_tree)
			h422_say('T422 S5 fallback ${name}: cx_text_hash ${a_hash} B, the tree lane alone ${a_tree} B = ${r:.3f} (bar 1.05)')
			assert r <= 1.05, '${name}: cx_text_hash ${a_hash} B against the tree lane\'s ${a_tree} B'
		}
	}
}

// owed row 2: the text lane's miss contract — wherever in the text the lane meets what it does not
// take (the first child, the middle one, the last, the closing bracket), it answers none, its
// cost is its own buffer and hash state whatever it read before (under 8 KiB at 2,400 children),
// and cx_text_hash then answers the tree lane's address
fn test_a_text_lane_miss_answers_none_costs_its_buffer_and_leaves_the_tree_lane_422() {
	n := 2400
	texts := {
		'first child':   hg422_index(n, 1, '2026-12-09T22:00:01.000Z')
		'middle child':  hg422_index(n, n / 2, '12:30:00.50')
		'last child':    hg422_index(n, n, '2026-12-09T22:00:01+00:00')
		'after the end': hg422_index(n, 0, '') + ' junk'
		'unclosed':      hg422_index(n, 0, '').trim_right(']')
	}
	for name, text in texts {
		if got := text_stream_address(text) {
			assert false, '${name}: the text lane answered ${got}'
		}
		if canon := cx_text_canonical(text) {
			want := cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
			assert (cx_text_hash(text) or { panic(err) }) == want, name
		} else {
			if got := cx_text_hash(text) {
				assert false, '${name}: cx_text_hash answered ${got}; the tree lane refuses'
			}
		}
		$if vgc ? {
			gc_collect()
			a0 := gc_total_allocated()
			_ := text_stream_address(text)
			a := gc_total_allocated() - a0
			h422_say('T422 S5 miss ${name}: the text lane read ${text.len} B and allocated ${a} B (bar 8192)')
			assert a <= 8192, '${name}: a miss cost ${a} B'
		}
	}
	// and a text it takes, read to the end, answers the tree lane's address
	whole := hg422_index(n, 0, '')
	assert (text_stream_address(whole) or { '' }) == hg422_tree_address(whole)
}

// owed row 3: a deep narrow document — chains one child a level down to the parser's depth
// limit, enough of them that the input passes 64 KiB (the item stack on the heap, made at the
// count of `[`, the outermost body's hand-over judged against it) — parses every level back, and
// a second parse after it leaves the first tree as it was; one level more is refused
fn hg422_chain(depth int, tag int) string {
	mut sb := []u8{}
	for k in 0 .. depth {
		sb << '[l${k} t=${tag} '.bytes()
	}
	sb << '"leaf ${tag}"'.bytes()
	for _ in 0 .. depth {
		sb << ']'.bytes()
	}
	return sb.bytestr()
}

fn hg422_check_chain(top Node, depth int, tag int) {
	mut n := top
	for k in 0 .. depth {
		e := n.element()
		assert e.name == 'l${k}', 'chain ${tag} level ${k}: ${e.name}'
		assert e.attrs.len == 1 && int(e.attrs[0].value.int_value()) == tag, 'chain ${tag} level ${k} t='
		assert e.items.len == 1, 'chain ${tag} level ${k}: ${e.items.len} items'
		n = e.items[0]
	}
	assert emit_cx(Document{ elements: [n] }).contains('leaf ${tag}'), 'chain ${tag} leaf'
}

fn test_a_deep_narrow_document_parses_every_level_422() {
	depth := max_recursion_depth - 1
	one := hg422_chain(depth, 0)
	k := 65536 / one.len + 2
	mut chains := []string{}
	for t in 0 .. k {
		chains << hg422_chain(depth, t)
	}
	// one top element holding k chains, and k top elements
	nested := '[top ' + chains.join(' ') + ']'
	flat := chains.join('\n')
	assert nested.len > 65536 && flat.len > 65536
	d1 := parse(nested) or { panic(err) }
	d2 := parse(flat) or { panic(err) }
	_ := parse(hg422_chain(depth, 999) + ' ' + nested) or { panic(err) }
	assert d1.elements.len == 1 && d1.elements[0].element().items.len == k
	assert d2.elements.len == k
	for t in 0 .. k {
		hg422_check_chain(d1.elements[0].element().items[t], depth, t)
		hg422_check_chain(d2.elements[t], depth, t)
	}
	assert emit_cx(d1) == emit_cx(parse(nested) or { panic(err) })
	assert emit_cx(d2) == emit_cx(parse(flat) or { panic(err) })
	if _ := parse(hg422_chain(max_recursion_depth + 1, 0)) {
		assert false, 'a chain past the depth limit parsed'
	}
	h422_say('T422 S5 deep narrow: ${k} chains of depth ${depth} (${nested.len} B) read back at every level, nested and flat')
}

// owed row 4: an `=` in body text — the attribute-count look-ahead counts each `=` outside a
// quoted value up to the head's end, so body text with `=` signs, quotes or 40 `=` over-counts
// it: a hint only; the attributes and the text read as written
fn test_an_equals_sign_in_body_text_is_text_422() {
	mut many := []string{}
	mut many_names := []string{}
	for i in 0 .. 40 {
		many << 'k${i}=${i}'
		many_names << 'k${i}'
	}
	cases := {
		'[r a=1 x = y]':                                     ['a']
		'[r a=1 b="v" text = more = stuff]':                 ['a', 'b']
		'[r a=1 x = y [c d=2] = z]':                         ['a']
		'[r a="q=r" b=\'s=t\' one = "two" = 3]':           ['a', 'b']
		'[r a=1 ' + '= x '.repeat(40) + ']':                 ['a']
		'[r ' + many.join(' ') + ' tail = x]':               many_names
	}
	for text, names in cases {
		d := parse(text) or { panic('${err}: ${text}') }
		e := d.elements[0].element()
		assert e.attrs.map(it.name) == names, text
		assert e.items.len > 0, '${text}: no body'
		// the text as written reads back the same tree
		again := parse(emit_cx(d)) or { panic('${err}: ${emit_cx(d)}') }
		assert emit_cx(again) == emit_cx(d), text
	}
	// the same with a large input (the heap item stack) and 2,000 such elements
	big := '[top ' + '[r a=1 b="x=y" one = two "q" = 3]\n'.repeat(2000) + ']'
	d := parse(big) or { panic(err) }
	items := d.elements[0].element().items
	assert items.len == 2000
	for it in items {
		e := it.element()
		assert e.attrs.len == 2 && e.attrs[1].value.string_value() == 'x=y'
		assert emit_cx(Document{ elements: [it] }).contains('one = two')
	}
	h422_say('T422 S5 body text "=": ${cases.len} heads and 2,000 elements read their attributes and text as written')
}

// owed row 5: the shared empty arrays — every element without attributes or items starts from the
// one shared empty array (parser_no_attrs / parser_no_nodes); one appended to after the parse
// takes the append alone: no other element, of this parse or the next, sees it
fn test_an_element_without_attributes_or_items_takes_appends_alone_422() {
	text := '[a] [b] [c [d] [e]] [f x=1]'
	d := parse(text) or { panic(err) }
	other := parse(text) or { panic(err) }
	want := emit_cx(other)
	mut a := d.elements[0].element()
	a.attrs << new_attribute('y', sv_of('v'), AttributeMeta{})
	a.items << (parse('[added]') or { panic(err) }).elements[0]
	mut dd := d.elements[2].element().items[0].element()
	dd.items << (parse('[deep]') or { panic(err) }).elements[0]
	dd.attrs << new_attribute('z', sv_of('w'), AttributeMeta{})
	assert d.elements[1].element().attrs.len == 0 && d.elements[1].element().items.len == 0
	assert d.elements[2].element().items[1].element().attrs.len == 0
	assert d.elements[2].element().items[1].element().items.len == 0
	assert d.elements[3].element().items.len == 0
	assert emit_cx(other) == want, 'a second parse saw the appends'
	third := parse(text) or { panic(err) }
	assert emit_cx(third) == want, 'a later parse saw the appends'
	assert parser_no_attrs.len == 0 && parser_no_nodes.len == 0
	got := emit_cx(d)
	assert got.contains('[a y=v') || got.contains("[a y='v'") || got.contains('[a y="v"'), got
	assert got.contains('[added]') && got.contains('[deep]'), got
	h422_say('T422 S5 shared empty arrays: appends to [a] and [d] reach no other element, nor the next parse')
}
