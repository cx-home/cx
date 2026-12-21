module cx

import crypto.sha256
import os

// text_hash_lane_422_test.v — https://github.com/cx-home/cx-core-code/issues/422 bar 1: cx_text_hash
// "needs no tree and no text beyond a streaming buffer". The text of cx-platform-store#174's
// index (n [at identity= address= at=] children) — as the store writes it and as its canonical
// text — is hashed at most 2x its canonical bytes, linear in n, to the golden addresses; and a
// spread of spellings answers what the tree lane answers (the address of cx_text_canonical's
// text, or a refusal where that refuses). Each inert spelling, repeated 2,000 times under one
// parent, is hashed within the bar too — a spelling the lane does not take costs a tree (3x+).
// Rows are printed and appended to $CX_T422_OUT (a passing test's stdout is not shown);
// allocation is gc_total_allocated's delta (vgc only; elsewhere the alloc rows skip).

const tl422_bar = 2.0

const tl422_golden = {
	2400:  'sha2-256:cf22a17dff7343f1447cdcbb29e6aa9f41dfb86ed68d1dd5a218fb35e37a3969'
	12000: 'sha2-256:210f002685ce61e05f22d42b7a99b734af59fe940f77929c6dc79dc0d643ab4c'
}

fn tl422_say(line string) {
	println(line)
	out := os.getenv('CX_T422_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn tl422_index(n int) string {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return sb.bytestr()
}

// the tree lane's answer: the address of the canonical text, or none where that refuses
fn tl422_want(text string) ?string {
	canon := cx_text_canonical(text) or { return none }
	return cx_tag_address(cx_default_hash_algo, sha256.sum256(canon.bytes()).hex())
}

fn tl422_alloc(text string) u64 {
	_ := cx_text_hash(text) or { panic(err) }
	gc_collect()
	a0 := gc_total_allocated()
	_ := cx_text_hash(text) or { panic(err) }
	return gc_total_allocated() - a0
}

fn test_the_text_hash_of_a_large_index_needs_no_tree_422() {
	mut rows := map[int]u64{}
	for n in [2400, 12000] {
		text := tl422_index(n)
		canon := cx_text_canonical(text) or { panic(err) }
		assert (cx_text_hash(text) or { panic(err) }) == tl422_golden[n], 'n=${n} text'
		assert (cx_text_hash(canon) or { panic(err) }) == tl422_golden[n], 'n=${n} canonical'
		$if vgc ? {
			a_text := tl422_alloc(text)
			a_canon := tl422_alloc(canon)
			x_text := f64(a_text) / f64(canon.len)
			x_canon := f64(a_canon) / f64(canon.len)
			tl422_say('T422 lane n=${n} canonical=${canon.len} B cx_text_hash of the text ${x_text:.2f}x, of the canonical text ${x_canon:.2f}x (bar ${tl422_bar}x)')
			assert x_text <= tl422_bar, 'n=${n}: cx_text_hash of the text ${x_text:.2f}x'
			assert x_canon <= tl422_bar, 'n=${n}: cx_text_hash of the canonical text ${x_canon:.2f}x'
			rows[n] = a_canon
		}
	}
	$if vgc ? {
		r := f64(rows[12000]) / (5.0 * f64(rows[2400]))
		// the upper side only (JUDGE-422 (1), https://github.com/cx-home/cx-core-code/issues/422#issuecomment-7693185938):
		// the lane's cost is its fixed buffer, bar 1's own sentence
		tl422_say('T422 lane linear cx_text_hash 12000/(5 x 2400) = ${r:.3f} (bar <= 1.10)')
		assert r <= 1.1, 'cx_text_hash: the 12,000 row is ${r:.3f} x five 2,400 rows'
	}
}

// spellings the lane takes: each answers the tree lane's address, and 2,000 of them under one
// parent hash within the bar
const tl422_inert = [
	'[at identity="vendor/records/1" address="sha256:0f3a9c1b7e1d2c4" at="2026-12-09T22:00:01Z"]',
	"[at identity=vendor/records/1 address=sha256:0f3a9c1b7e1d2c4 at='2026-12-09T22:00:01Z']",
	'[r n=12 z=0 big=123456789012345678 name=\'a b\' q="it\'s" e="" s=\'say "hi"\']',
	'[r v="true" w="12" x="-5" y="1.5" u="0x1f" t=\'12:30:00\' d="2026-12-09"]',
	'[r p=a/b.c_d-e k=x:y h=0f3a l=Abc+1]',
	'[g\n\t[r a=1]\n\t[r b=x]\n\t[r]\n]',
	'[g [h [i [j k=1]]] [h]]',
	'[r]',
]

// spellings the lane leaves to the tree (or that the tree refuses): the same answers
const tl422_other = [
	'[r v=true]',
	'[r v=1.5]',
	'[r v=-3]',
	'[r v=007]',
	'[r v=1234567890123456789]',
	'[r v=2026-12-09T22:00:01Z]',
	"[r v='2026-12-09T22:00:01.000Z']",
	'[r v="2026-12-09T22:00:01+00:00"]',
	'[r v="a\\"b"]',
	'[r v="x&amp;y"]',
	'[r a=1 a=2]',
	'[r "text"]',
	'[r text]',
	'[r a=1 [s] b=2]',
	'[r #id a=1]',
	'[r &anc a=1]',
	'[r::int 5]',
	'[?pi x] [r]',
	'[r [; c] a=1]',
	'[r xmlns="u" a=1]',
	'[a:b c=1]',
	'[r a:b=1]',
	'[r a=@x]',
	'[r a=:atom]',
	'[r a = 1]',
	'[r a="x"b=1]',
	'[a] [b]',
	'[a]\n---\n[b]',
	'[r a=1] junk',
	'[r a=1',
	'',
	'   ',
	'[r a="café"]',
	'[r a="tab\there"]',
	'[r a=x(y)]',
	'[r a={y}]',
	'[r a=x,y]',
]

fn tl422_nest(k int) string {
	return '[n '.repeat(k) + '[leaf a=1]' + ']'.repeat(k)
}

fn tl422_check(text string) {
	got := cx_text_hash(text) or {
		if w := tl422_want(text) {
			assert false, 'cx_text_hash refused ${text}: ${err.msg()}; the tree lane answers ${w}'
		}
		return
	}
	w := tl422_want(text) or {
		assert false, 'cx_text_hash answered ${got} for ${text}; the tree lane refuses it'
		return
	}
	assert got == w, text
}

fn test_every_spelling_answers_the_tree_lanes_address_422() {
	for t in tl422_inert {
		tl422_check(t)
		tl422_check('[top ' + t + ']')
		big := '[top ' + (t + '\n').repeat(2000) + ']'
		tl422_check(big)
		$if vgc ? {
			canon := cx_text_canonical(big) or { panic(err) }
			x := f64(tl422_alloc(big)) / f64(canon.len)
			assert x <= tl422_bar, 'cx_text_hash ${x:.2f}x on 2,000 of ${t}'
		}
	}
	for t in tl422_other {
		tl422_check(t)
		tl422_check('[top ' + t + ']')
	}
	for k in [1, 20, 31, 32, 33, 40, 63, 64, 65, 80] {
		tl422_check(tl422_nest(k))
	}
	tl422_say('T422 lane spellings: ${tl422_inert.len} inert, ${tl422_other.len} other, nesting 1..80 — the tree lane\'s answers')
}

// ── the differential row (design-core422a JUDGED 11:27 (1)) ──────────────────────────────────
// text_stream_address writes content ADDRESSES from a hand scanner, so it is compared where it
// may be wrong: 24,000 texts drawn, from a fixed seed, over the scanner's own alphabet and its
// near-misses — names of letters, digits, `-` `.` `_` (and a leading digit, `-` or `:`); bare
// runs over [a-zA-Z0-9_.:/+-] with a leading `-` `.` `:` `+`, and pure digits of 1..20 with
// leading zeros; both quote kinds holding the other kind, spaces and each excluded byte; space,
// tab, newline or CR between tokens; nesting 0..40; repeated and `xmlns` names; a token after
// the close. Each: where the text lane answers, the answer is the parse-then-tree-lane address;
// where the parse refuses the text, the lane answers none. It must take some and not all.

struct Tl422Rng {
mut:
	s u64
}

fn (mut r Tl422Rng) next() u64 {
	r.s ^= r.s << 13
	r.s ^= r.s >> 7
	r.s ^= r.s << 17
	return r.s
}

fn (mut r Tl422Rng) n(k int) int {
	return int(r.next() % u64(k))
}

fn (mut r Tl422Rng) pick(s string) u8 {
	return s[r.n(s.len)]
}

const tl422_name_start = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_'
const tl422_name_cont = 'abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ_0123456789-.'
const tl422_bare = 'abcdefXYZ_0123456789.:/+-'
const tl422_quoted = 'abc XYZ 019:-./+_\'"\\&\${}`\t#;[]=@'

// whole quoted values the datetime and time question reads: canonical, and in another spelling
const tl422_temporal = ['2026-12-09T22:00:01Z', '2026-12-09T22:00:01.5Z', '2026-12-09T22:00:01',
	'2026-12-09T22:00:01.000Z', '2026-12-09T22:00:01.50Z', '2026-12-09T22:00:01+00:00',
	'2026-12-09T23:00:01+01:00', '2026-12-09T22:00:01.0', '12:30:00', '12:30:00.5', '12:30:00.50',
	'12:30:00.000']

fn (mut r Tl422Rng) ws(mut b []u8) {
	b << [u8(` `), `\t`, `\n`, ` `, ` `, `\r`][r.n(if r.n(40) == 0 { 6 } else { 5 })]
	if r.n(6) == 0 {
		b << u8(` `)
	}
}

fn (mut r Tl422Rng) name(mut b []u8) {
	match r.n(30) {
		0 { b << r.pick('0123456789-:') }
		1 { b << 'xmlns'.bytes() return }
		else { b << r.pick(tl422_name_start) }
	}
	for _ in 0 .. r.n(8) {
		b << r.pick(tl422_name_cont)
	}
}

fn (mut r Tl422Rng) value(mut b []u8) {
	match r.n(6) {
		0 {
			// pure digits, 1..20, leading zeros allowed
			k := 1 + r.n(20)
			for _ in 0 .. k {
				b << r.pick('0123456789')
			}
		}
		1, 2 {
			k := 1 + r.n(16)
			b << r.pick('-.:+0123456789abcXYZ_/')
			for _ in 1 .. k {
				b << r.pick(tl422_bare)
			}
		}
		else {
			q := if r.n(2) == 0 { u8(`"`) } else { u8(`'`) }
			b << q
			// slice S1 of DESIGN-422: a whole datetime or time, in its canonical spelling or another
			if r.n(8) == 0 {
				b << tl422_temporal[r.n(tl422_temporal.len)].bytes()
				b << q
				return
			}
			for _ in 0 .. r.n(14) {
				c := r.pick(tl422_quoted)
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

fn (mut r Tl422Rng) element(mut b []u8, depth int, maxd int) {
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
		// a deep text is a chain (one child a level, two at its last); a shallow one branches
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

fn test_the_text_lane_answers_the_tree_lane_over_generated_texts_422() {
	mut r := Tl422Rng{
		s: 0x9e3779b97f4a7c15
	}
	mut taken := 0
	mut refused := 0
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
		text := b.bytestr()
		lane := text_stream_address(text) or {
			refused++
			continue
		}
		taken++
		_ := parse_stream(text) or {
			assert false, 'the text lane answered ${lane} for a text the parse refuses (${err.msg()}): ${text}'
			continue
		}
		want := tl422_want(text) or {
			assert false, 'the text lane answered ${lane}; the tree lane refuses: ${text}'
			continue
		}
		assert lane == want, text
	}
	tl422_say('T422 lane differential: ${total} generated texts (seed 0x9e3779b97f4a7c15), ${taken} taken by the text lane, ${refused} left to the parse — every one taken answers the tree lane\'s address')
	assert taken > 0 && refused > 0, 'taken ${taken} refused ${refused}'
	assert taken >= total / 10, 'the lane took only ${taken} of ${total}: the row does not read it'
}
