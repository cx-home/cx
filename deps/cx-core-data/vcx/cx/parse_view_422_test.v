module cx

import os

// parse_view_422_test.v — https://github.com/cx-home/cx-core-code/issues/422 bar 2, slice S2 of
// DESIGN-422 (https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7691702999):
// cx.parse_view(text) makes the tree of cx.parse with its string values and body text as views of
// the source (a value that needs unescaping is copied), so the large index of
// cx-platform-store#174 (n [at identity= address= at=] children) parses in at most 2x its
// canonical bytes, linear in n. The view tree answers what cx.parse's answers — emit_cx and
// cx_node_hash — over the conformance corpus, 24,000 generated texts and every escape; and a value
// kept after its Document and source are dropped reads the same after collections, for a large
// and for a small source. Rows are printed and appended to $CX_T422_OUT (a passing test's stdout
// is not shown); allocation is gc_total_allocated's delta (vgc only; elsewhere those rows skip).

const pv422_bar = 2.0

fn pv422_say(line string) {
	println(line)
	out := os.getenv('CX_T422_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

// pv422_index is the index of n children as cx-platform-store#174's sda_index writes it (the text
// of hash_parse_alloc_422_test.v)
fn pv422_index(n int) string {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

// pv422_same: parse_view answers what parse answers — the same refusal, or the same emission and
// the same address for every top element (where the node lane answers one)
fn pv422_same(text string) bool {
	want := parse(text) or {
		_ := parse_view(text) or { return false }
		assert false, 'parse_view took a text parse refuses (${err.msg()}): ${text}'
		return false
	}
	got := parse_view(text) or {
		assert false, 'parse_view refused a text parse takes (${err.msg()}): ${text}'
		return false
	}
	assert emit_cx(got) == emit_cx(want), text
	assert got.elements.len == want.elements.len, text
	for i, e in want.elements {
		if wh := cx_node_hash(e) {
			gh := cx_node_hash(got.elements[i]) or {
				assert false, 'cx_node_hash refused the view tree: ${text}'
				continue
			}
			assert gh == wh, text
		}
	}
	return true
}

fn pv422_alloc(text string) u64 {
	_ := parse_view(text) or { panic(err) }
	gc_collect()
	a0 := gc_total_allocated()
	_ := parse_view(text) or { panic(err) }
	return gc_total_allocated() - a0
}

fn pv422_alloc_parse(text string) u64 {
	gc_collect()
	a0 := gc_total_allocated()
	_ := parse(text) or { panic(err) }
	return gc_total_allocated() - a0
}

// Bar 2's row: cx.parse_view of the index at most 2x its canonical bytes at 2,400 and 12,000
// children, linear inside 0.90..1.10, its tree cx.parse's (emission, golden address).
fn test_parse_view_of_a_large_index_against_twice_its_canonical_bytes_422() {
	mut rows := map[int]u64{}
	for n in [2400, 12000] {
		text := pv422_index(n)
		canon := cx_text_canonical(text) or { panic(err) }
		assert pv422_same(text)
		assert pv422_same(canon)
		d := parse_view(canon) or { panic(err) }
		pd := parse(canon) or { panic(err) }
		assert (cx_node_hash(d.elements[0]) or { panic(err) }) == (cx_node_hash(pd.elements[0]) or {
			panic(err)
		})
		$if vgc ? {
			a_view := pv422_alloc(canon)
			a_parse := pv422_alloc_parse(canon)
			x := f64(a_view) / f64(canon.len)
			pv422_say('T422 n=${n} canonical=${canon.len} B cx.parse_view ${x:.2f}x (${a_view} B; cx.parse ${f64(a_parse) / f64(canon.len):.2f}x) (bar ${pv422_bar}x)')
			assert x <= pv422_bar, 'n=${n}: cx.parse_view ${x:.2f}x (${a_view} B)'
			rows[n] = a_view
		}
	}
	$if vgc ? {
		r := f64(rows[12000]) / (5.0 * f64(rows[2400]))
		pv422_say('T422 linear cx.parse_view 12000/(5 x 2400) = ${r:.3f} (bar 0.90..1.10)')
		assert r >= 0.9 && r <= 1.1, 'cx.parse_view: the 12,000 row is ${r:.3f} x five 2,400 rows'
	}
}

// the conformance corpus: every case file, parse's answer
fn test_parse_view_answers_parse_over_the_corpus_422() {
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut took := 0
	for f in files {
		src := os.read_file(f) or { continue }
		if pv422_same(src) {
			took++
		}
	}
	pv422_say('T422 view corpus: ${files.len} case files, ${took} parsed — every one parse_view\'s answer is parse\'s')
	assert took > 20, 'only ${took} corpus texts parsed'
}

// every escape, in both quote kinds, as an attribute value and as body text; and body text runs
// that are and are not a verbatim span of the source
const pv422_escapes = ['\\n', '\\t', '\\r', '\\\\', '\\"', "\\'", '\\0', '\\u00e9', '\\u20ac',
	'\\U0001F600', '\\x', '\\a', '\\/', '\\[', '\\]', '\\&', '\\$']

const pv422_bodies = [
	'[p hello world]',
	'[p hello   world]',
	'[p\n  hello\n  world\n]',
	'[p hello [b bold] world]',
	'[p hello [b bold]world]',
	'[p a &amp; b]',
	'[p x [; c] y]',
	'[p "quoted body" tail]',
	"[p 'single body' tail]",
	'[p "a\\"b" c]',
	'[p r\'\'\'raw\\n body\'\'\']',
	"[p '''\n  tri\n  quoted\n''']",
	'[p """\n  tri\n  dq\n"""]',
	'[p [# raw #] x]',
	'[p 7000]',
	'[p 2026-12-09T22:00:01Z]',
	'[p :atom]',
	'[p $hole x]',
	'[p a (1, 2) b]',
	'[p a {k: v} b]',
	'[r a=bare b=x:y c=0x1f d=007 e=1.5 f=2026-12-09 g=-3 h=a/b.c_d-e]',
	'[r a="" b=\'\' c="x" d="2026-12-09T22:00:01Z" e="café" f="tab\there"]',
	'[r::int 5]',
	'[r::string[] a b c]',
	'[r [] a b]',
	'hello top text',
	'top [a] text',
	'[a]',
	'',
]

// pv422_in: `s`'s bytes lie inside `src`'s block — a view, not a copy
fn pv422_in(src string, s string) bool {
	a := u64(voidptr(src.str))
	b := u64(voidptr(s.str))
	return s.len > 0 && b >= a && b + u64(s.len) <= a + u64(src.len)
}

fn test_parse_view_answers_parse_for_every_escape_and_body_422() {
	mut n := 0
	for e in pv422_escapes {
		for t in ['[r v="a${e}b"]', "[r v='a${e}b']", '[r "a${e}b"]', "[r 'a${e}b']",
			'[r v="${e}" w="${e}${e}" x="plain"]', '[r "${e}" tail]', '[r v="${e}"]'] {
			pv422_same(t)
			n++
		}
	}
	for t in pv422_bodies {
		pv422_same(t)
		pv422_same('[top ' + t + ']')
		n += 2
	}
	// a value with an escape is a copy, one without is the source's bytes: both read back
	src := '[r a="x\\ny" b="plain" c=bare-tok [c "q\\"q"] tail text]'.clone()
	d := parse_view(src) or { panic(err) }
	el := d.elements[0].element()
	assert el.attrs[0].value.string_value() == 'x\ny'
	assert el.attrs[1].value.string_value() == 'plain'
	assert el.attrs[2].value.string_value() == 'bare-tok'
	assert !pv422_in(src, el.attrs[0].value.string_value()), 'an escaped value is a copy'
	assert pv422_in(src, el.attrs[1].value.string_value()), 'a quoted value is a view'
	assert pv422_in(src, el.attrs[2].value.string_value()), 'a bare value is a view'
	last := el.items[el.items.len - 1]
	assert last.kind() == .text_node
	assert last.text_node().value.trim_space() == 'tail text'
	assert pv422_in(src, last.text_node().value), 'a verbatim body run is a view'
	pd := parse(src) or { panic(err) }
	assert !pv422_in(src, pd.elements[0].element().attrs[1].value.string_value()), 'parse copies'
	pv422_say('T422 view escapes: ${pv422_escapes.len} escapes x 7 spellings, ${pv422_bodies.len} bodies x 2 — ${n} texts, parse\'s answers')
}

// ── the differential row: 24,000 texts from text_hash_lane_422_test.v's generator ──────────────
// (the same seed and alphabet: names, bare runs, both quote kinds holding the other kind, spaces
// and each excluded byte, nesting 0..40, a token after the close)

struct Pv422Rng {
mut:
	s u64
}

fn (mut r Pv422Rng) next() u64 {
	r.s ^= r.s << 13
	r.s ^= r.s >> 7
	r.s ^= r.s << 17
	return r.s
}

fn (mut r Pv422Rng) n(k int) int {
	return int(r.next() % u64(k))
}

fn (mut r Pv422Rng) pick(s string) u8 {
	return s[r.n(s.len)]
}

const pv422_name_start = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_'
const pv422_name_cont = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789-.'
const pv422_bare = 'abcdefXYZ_0123456789.:/+-'
const pv422_quoted = 'abc XYZ 019:-./+_\'"\\&\${}`\t#;[]=@'

fn (mut r Pv422Rng) ws(mut b []u8) {
	b << [u8(` `), `\t`, `\n`, ` `, ` `, `\r`][r.n(if r.n(40) == 0 { 6 } else { 5 })]
	if r.n(6) == 0 {
		b << u8(` `)
	}
}

fn (mut r Pv422Rng) name(mut b []u8) {
	match r.n(30) {
		0 { b << r.pick('0123456789-:') }
		1 { b << 'xmlns'.bytes() return }
		else { b << r.pick(pv422_name_start) }
	}
	for _ in 0 .. r.n(8) {
		b << r.pick(pv422_name_cont)
	}
}

fn (mut r Pv422Rng) value(mut b []u8) {
	match r.n(6) {
		0 {
			k := 1 + r.n(20)
			for _ in 0 .. k {
				b << r.pick('0123456789')
			}
		}
		1, 2 {
			k := 1 + r.n(16)
			b << r.pick('-.:+0123456789abcXYZ_/')
			for _ in 1 .. k {
				b << r.pick(pv422_bare)
			}
		}
		else {
			q := if r.n(2) == 0 { u8(`"`) } else { u8(`'`) }
			b << q
			for _ in 0 .. r.n(14) {
				c := r.pick(pv422_quoted)
				if c == q && r.n(4) != 0 {
					continue
				}
				b << c
			}
			if r.n(5) == 0 {
				b << '2026-12-09T22:00:01Z'.bytes()
			}
			b << q
		}
	}
}

fn (mut r Pv422Rng) element(mut b []u8, depth int, maxd int) {
	b << u8(`[`)
	r.name(mut b)
	mut names := []string{}
	for _ in 0 .. r.n(5) {
		r.ws(mut b)
		mark := b.len
		if names.len > 0 && r.n(12) == 0 {
			b << names[r.n(names.len)].bytes()
		} else {
			r.name(mut b)
		}
		names << b[mark..].bytestr()
		if r.n(50) == 0 {
			b << ' = '.bytes()
		} else {
			b << u8(`=`)
		}
		r.value(mut b)
	}
	if depth < maxd {
		kids := if maxd > 4 { if depth + 1 == maxd { 2 } else { 1 } } else { r.n(4) }
		for _ in 0 .. kids {
			r.ws(mut b)
			r.element(mut b, depth + 1, maxd)
		}
	}
	if r.n(4) == 0 {
		r.ws(mut b)
	}
	b << u8(`]`)
}

fn test_parse_view_answers_parse_over_generated_texts_422() {
	mut r := Pv422Rng{
		s: 0x9e3779b97f4a7c15
	}
	mut took := 0
	total := 24000
	for i in 0 .. total {
		mut b := []u8{}
		if r.n(10) == 0 {
			r.ws(mut b)
		}
		maxd := if i % 600 == 0 { 25 + r.n(16) } else { r.n(4) }
		r.element(mut b, 0, maxd)
		match r.n(40) {
			0 { b << ' [x]'.bytes() }
			1 { b << ' tail'.bytes() }
			2 { b << '\n'.bytes() }
			else {}
		}
		if pv422_same(b.bytestr()) {
			took++
		}
	}
	pv422_say('T422 view differential: ${total} generated texts (seed 0x9e3779b97f4a7c15), ${took} parsed — every one parse_view\'s answer is parse\'s')
	assert took >= total / 10, 'only ${took} of ${total} parsed: the row does not read the view'
}

// ── survive-collection rows (DESIGN-422 S2; design-core422e 03:02 / 03:06 ET 12-14) ───────────
// A value kept after its Document and its source are dropped reads the same after collections:
// the view's pointer into the source keeps the source (vgc traces interior pointers).

@[noinline]
fn pv422_churn(n int) int {
	mut k := 0
	for i in 0 .. n {
		s := 'churn-${i}-xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'
		k += s.len
		a := []u8{len: 4096, init: u8(i)}
		k += int(a[17])
	}
	return k
}

// pv422_keep_large: one large source (a heap copy), parsed by view; one value of each child kept,
// the source and the Document dropped
@[noinline]
fn pv422_keep_large(n int) []string {
	src := pv422_index(n).clone()
	d := parse_view(src) or { panic(err) }
	mut out := []string{cap: n}
	for it in d.elements[0].element().items {
		out << it.element().attrs[0].value.string_value()
	}
	return out
}

// pv422_keep_small: n small sources (61 B each, under one size class), each parsed by view, one
// value kept from each, every source and Document dropped at once
@[noinline]
fn pv422_keep_small(n int, salt int) []string {
	mut out := []string{cap: n}
	for i in 0 .. n {
		mut sb := []u8{cap: 64}
		sb << '[rec id="${1000000 + i + salt}:abcdefghijklmnop" k=1 z="tail-bytes-012345"]'.bytes()
		src := sb.bytestr()
		d := parse_view(src) or { panic(err) }
		out << d.elements[0].element().attrs[0].value.string_value()
	}
	return out
}

fn test_a_kept_view_survives_collections_422() {
	$if !vgc ? {
		eprintln('parse_view 422: survive rows SKIP — gc_cycles counts only under vgc')
		return
	}
	n := 12000
	big := pv422_keep_large(n)
	small := pv422_keep_small(60000, 0)
	c0 := gc_cycles()
	for _ in 0 .. 6 {
		gc_collect()
		_ := pv422_churn(40000)
		_ := pv422_keep_small(20000, 7)
	}
	c1 := gc_cycles()
	mut bad := 0
	for i, v in big {
		if v != 'vendor/records/${100000 + i + 1}' {
			bad++
		}
	}
	mut bad_small := 0
	for i, v in small {
		if v != '${1000000 + i}:abcdefghijklmnop' {
			bad_small++
		}
	}
	pv422_say('T422 view survive: ${n} values of one dropped ${pv422_index(n).len} B source, ${small.len} of dropped 61 B sources, ${c1 - c0} collections, wrong ${bad} + ${bad_small}')
	assert c1 - c0 >= 3, '${c1 - c0} collections'
	assert bad == 0 && bad_small == 0, 'wrong ${bad} large, ${bad_small} small'
}

// ── slice S3 (DESIGN-422 (2)): cx_text_hash_doc answers parse_view's tree ──────────────────────
// The address is cx_text_hash's and the tree emits as cx.parse's, for a canonical text, texts the
// passes rewrite (a datetime in another spelling, a bare string strict canonical quotes, a
// comment) and the corpus; the tree's verbatim values are views of the input.
const pv422_doc_texts = [
	'[r a="plain" b=bare c=1]',
	'[r a="x\\ny" b=\'q\' [c "t"] tail text]',
	'[r at="2026-12-09T22:00:01.000Z" b="v"]',
	'[r at="2026-12-09T22:00:01+00:00"]',
	'[r body=\'x\' [s k=v]]',
	'[r a=1] # comment\n',
	'[r a="2026-12-09"]\n',
	'[index source="vendor/records" count=1 [at identity="vendor/records/1" address="sha256:0f" at="2026-12-09T22:00:01Z"]]',
]

fn test_the_doc_lane_answers_the_view_tree_422() {
	mut views := 0
	for t in pv422_doc_texts {
		src := t.clone()
		addr, d := cx_text_hash_doc(src) or { panic(err) }
		assert addr == (cx_text_hash(src) or { panic(err) }), src
		assert emit_cx(d) == emit_cx(parse(src) or { panic(err) }), src
		for a in d.elements[0].element().attrs {
			if a.value.vkind == .string_kind && pv422_in(src, a.value.string_value()) {
				views++
			}
		}
	}
	// the canonical text of the index: its tree's values are the input's own bytes
	src := pv422_index(30)
	canon := cx_text_canonical(src) or { panic(err) }
	_, d := cx_text_hash_doc(canon) or { panic(err) }
	for it in d.elements[0].element().items {
		assert pv422_in(canon, it.element().attrs[0].value.string_value()), 'S3: the doc lane hands back a copy'
	}
	pv422_say('T422 S3 doc lane: ${pv422_doc_texts.len} texts the address of cx_text_hash and the emission of cx.parse, ${views} attribute values views of the input')
	assert views > 0, 'S3: no value of the doc lane\'s trees is a view'
}
