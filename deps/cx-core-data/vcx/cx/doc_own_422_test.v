module cx

import os

// doc_own_422_test.v — https://github.com/cx-home/cx-core-code/issues/422 S2b (JUDGE-422 (1),
// https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7693185938): cx.doc_own(mut d)
// replaces every string of a cx.parse_view tree that is a view of its source by its own copy, in
// place. After it no string of the tree points into the source — read by address range, and by
// overwriting the source: the tree emits and hashes as before — over the conformance corpus, every
// escape and body spelling, 24,000 generated texts and the 12,000- and 2,400-child index of
// cx-platform-store#174; emit_cx is unchanged; the cost is at most 1.0x the canonical bytes on the
// index; and a tree that holds no source (cx.parse's, or one already owned) is left alone at no
// cost. Rows are printed and appended to $CX_T422_OUT; allocation is gc_total_allocated's delta
// (vgc only; elsewhere the alloc row skips).

const do422_bar = 1.0

fn do422_say(line string) {
	println(line)
	out := os.getenv('CX_T422_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn do422_index(n int) string {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

// ── the test's own walk: every string a reader reads off the parse's node kinds ───────────────

struct Do422Range {
	lo u64
	hi u64
mut:
	strings int
	inside  int
}

fn (mut r Do422Range) see(s string) {
	if s.len == 0 {
		return
	}
	r.strings++
	a := u64(voidptr(s.str))
	if a >= r.lo && a < r.hi {
		r.inside++
	}
}

fn (mut r Do422Range) see_opt(s ?string) {
	if v := s {
		r.see(v)
	}
}

fn (mut r Do422Range) see_sv(v ScalarValue) {
	if v.vkind == .string_kind && !v.big && !v.dec && !v.parts {
		r.see(unsafe { v.u.s })
	}
}

fn (mut r Do422Range) walk(n Node) {
	match n.kind() {
		.text_node, .raw_text_node, .alias_node, .hole_node, .entity_ref_node, .pe_reference_node,
		.interpolation_node {
			r.see(unsafe { n.u.s })
		}
		.scalar_node {
			r.see_sv(n.scalar_value())
		}
		.element {
			e := n.element()
			r.see(e.name)
			for a in e.attrs {
				r.see(a.name)
				r.see_sv(a.value)
			}
			if e.meta != unsafe { nil } {
				m := e.meta
				r.see_opt(m.anchor)
				r.see_opt(m.merge)
				r.see_opt(m.data_type)
				r.see_opt(m.id)
				r.see_opt(m.body_ref)
				r.see_opt(m.lang_resolved)
				r.see(m.local)
				r.see_opt(m.ns_uri)
			}
			for it in e.items {
				r.walk(it)
			}
		}
		.comment_node {
			r.see(n.comment_node().value)
		}
		.pi_node {
			p := n.pi_node()
			r.see(p.target)
			r.see_opt(p.data)
		}
		.sequence_node {
			for it in n.sequence_node().items {
				r.walk(it)
			}
		}
		.array_node {
			for it in n.array_node().items {
				r.walk(it)
			}
		}
		.map_node {
			for e in n.map_node().entries() {
				r.see_sv(e.key_value)
				r.walk(e.value)
			}
		}
		else {}
	}
}

fn do422_range(src string, d Document) Do422Range {
	mut r := Do422Range{
		lo: u64(voidptr(src.str))
		hi: u64(voidptr(src.str)) + u64(src.len)
	}
	for n in d.prolog {
		r.walk(n)
	}
	for n in d.elements {
		r.walk(n)
	}
	return r
}

// do422_check: parse `text` by view from a source of its own, own the tree, and read that nothing
// in it is the source's — by range, and by overwriting the source (a view left behind would emit
// the filler). Answers the strings the walk saw inside the source before doc_own.
fn do422_check(text string) int {
	src := text.clone()
	mut d := parse_view(src) or { return -1 }
	before := emit_cx(d)
	seen := do422_range(src, d).inside
	doc_own(mut d)
	after := do422_range(src, d)
	assert after.inside == 0, '${after.inside} of ${after.strings} strings still in the source after doc_own: ${text}'
	assert emit_cx(d) == before, 'doc_own changed the emission: ${text}'
	if src.len > 0 {
		unsafe { vmemset(src.str, int(`~`), src.len) }
	}
	assert emit_cx(d) == before, 'the owned tree reads its overwritten source: ${text}'
	return seen
}

const do422_texts = [
	'[r a="plain" b=bare c=1 d=2026-12-09T22:00:01Z e="2026-12-09" f=:atom g=0x1f h=007]',
	'[r a="x\\ny" b=\'q\' [c "t"] tail text]',
	'[p hello world [b bold] more text]',
	'[p "quoted body" tail]',
	"[p 'single body' tail]",
	'[p [# raw #] x]',
	'[p 2026-12-09T22:00:01Z]',
	'[p a (1, "two", three) b]',
	'[p a {k: "v", n: 1} b]',
	'[r::string[] a b c]',
	'[r [] a "b" c]',
	'[r xmlns="urn:x" xml:lang="en" a="1"]',
	'[?pi data here] [r a="v"]',
	'hello top text',
	'top [a k="v"] text',
	'[r a=1] # comment\n',
]

fn test_doc_own_leaves_no_string_in_the_source_422() {
	mut texts := 0
	mut seen := 0
	for t in do422_texts {
		k := do422_check(t)
		assert k >= 0, 'parse_view refused ${t}'
		seen += k
		texts++
		seen += do422_check('[top ' + t + ']')
		texts++
	}
	dir := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'conformance'))
	files := os.walk_ext(dir, '.cxd')
	assert files.len > 0, 'no corpus under ${dir}'
	mut corpus := 0
	for f in files {
		src := os.read_file(f) or { continue }
		k := do422_check(src)
		if k >= 0 {
			seen += k
			corpus++
		}
	}
	// the generator of text_hash_lane_422_test.v / parse_view_422_test.v, every 4th of its texts
	mut r := Do422Rng{
		s: 0x9e3779b97f4a7c15
	}
	mut gen := 0
	for i in 0 .. 24000 {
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
		if i % 4 == 0 {
			k := do422_check(b.bytestr())
			if k >= 0 {
				seen += k
				gen++
			}
		}
	}
	for n in [2400, 12000] {
		seen += do422_check(do422_index(n))
	}
	do422_say('T422 S2b doc_own: ${texts} spellings, corpus ${corpus} of ${files.len}, ${gen} generated texts, the index at 2,400 and 12,000 — ${seen} view strings before, 0 after, every emission unchanged with the source overwritten')
	assert seen > 30000, 'only ${seen} views were read: the row does not read doc_own'
	assert corpus > 20
}

// the cost row: doc_own of the index's view tree at most 1.0x its canonical bytes
fn test_doc_own_of_the_index_costs_at_most_its_canonical_bytes_422() {
	$if !vgc ? {
		eprintln('doc_own 422: alloc row SKIP — gc_total_allocated counts only under vgc')
		return
	}
	for n in [2400, 12000] {
		text := do422_index(n)
		canon := cx_text_canonical(text) or { panic(err) }
		src := canon.clone()
		mut d := parse_view(src) or { panic(err) }
		gc_collect()
		a0 := gc_total_allocated()
		doc_own(mut d)
		a := gc_total_allocated() - a0
		x := f64(a) / f64(canon.len)
		assert do422_range(src, d).inside == 0
		do422_say('T422 S2b n=${n} canonical=${canon.len} B cx.doc_own ${x:.2f}x (${a} B) (bar ${do422_bar}x)')
		assert x <= do422_bar, 'n=${n}: doc_own ${x:.2f}x (${a} B)'
	}
}

// a tree that holds no source is left alone: cx.parse's, and one doc_own already owned
fn test_doc_own_leaves_a_tree_without_a_source_alone_422() {
	text := do422_index(300)
	mut d := parse(text) or { panic(err) }
	first := d.elements[0].element().items[0].element().attrs[0].value.string_value()
	before := emit_cx(d)
	mut a := u64(0)
	$if vgc ? {
		gc_collect()
		a0 := gc_total_allocated()
		doc_own(mut d)
		a = gc_total_allocated() - a0
	} $else {
		doc_own(mut d)
	}
	assert a == 0, 'doc_own of a cx.parse tree allocated ${a} B'
	assert voidptr(d.elements[0].element().items[0].element().attrs[0].value.string_value().str) == voidptr(first.str)
	assert emit_cx(d) == before
	src := text.clone()
	mut v := parse_view(src) or { panic(err) }
	doc_own(mut v)
	owned := v.elements[0].element().items[0].element().attrs[0].value.string_value()
	doc_own(mut v)
	assert voidptr(v.elements[0].element().items[0].element().attrs[0].value.string_value().str) == voidptr(owned.str), 'a second doc_own copied again'
	do422_say('T422 S2b doc_own of a tree without a source: ${a} B, its strings untouched; a second doc_own copies nothing')
}

// ── the generator of parse_view_422_test.v (each _test.v compiles alone) ──

struct Do422Rng {
mut:
	s u64
}

fn (mut r Do422Rng) next() u64 {
	r.s ^= r.s << 13
	r.s ^= r.s >> 7
	r.s ^= r.s << 17
	return r.s
}

fn (mut r Do422Rng) n(k int) int {
	return int(r.next() % u64(k))
}

fn (mut r Do422Rng) pick(s string) u8 {
	return s[r.n(s.len)]
}

const do422_name_start = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_'
const do422_name_cont = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789-.'
const do422_bare = 'abcdefXYZ_0123456789.:/+-'
const do422_quoted = 'abc XYZ 019:-./+_\'"\\&\${}`\t#;[]=@'

fn (mut r Do422Rng) ws(mut b []u8) {
	b << [u8(` `), `\t`, `\n`, ` `, ` `, `\r`][r.n(if r.n(40) == 0 { 6 } else { 5 })]
	if r.n(6) == 0 {
		b << u8(` `)
	}
}

fn (mut r Do422Rng) name(mut b []u8) {
	match r.n(30) {
		0 { b << r.pick('0123456789-:') }
		1 { b << 'xmlns'.bytes() return }
		else { b << r.pick(do422_name_start) }
	}
	for _ in 0 .. r.n(8) {
		b << r.pick(do422_name_cont)
	}
}

fn (mut r Do422Rng) value(mut b []u8) {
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
				b << r.pick(do422_bare)
			}
		}
		else {
			q := if r.n(2) == 0 { u8(`"`) } else { u8(`'`) }
			b << q
			for _ in 0 .. r.n(14) {
				c := r.pick(do422_quoted)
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

fn (mut r Do422Rng) element(mut b []u8, depth int, maxd int) {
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

