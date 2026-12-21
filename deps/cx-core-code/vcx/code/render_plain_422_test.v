module code

import cx
import os

// render_plain_422_test.v — https://github.com/cx-home/cx-core-code/issues/422: render_canonical
// of cx-platform-store#174's index (an [index source= count= from=] of n
// [at identity= address= at=] children) allocates at most 2x the text it answers, linear in n,
// and answers render_node's text byte for byte — for that element and for every element of a
// spread of attribute spellings (quotes, escapes, typed, ref, atom, decimal, date-time, nested,
// marker-free and not). The row is printed and appended to $CX_T422_OUT (a passing test's
// stdout is not shown); allocation is gc_total_allocated's delta (vgc only).

const rp422_bar = 2.0

fn rp422_say(line string) {
	println(line)
	out := os.getenv('CX_T422_OUT')
	if out != '' {
		mut f := os.open_append(out) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

fn rp422_index(n int) cx.Node {
	mut sb := []u8{cap: n * 160 + 128}
	sb << '[index source="vendor/records" count=${n} from="2026-12-09T22:00:00Z"'.bytes()
	for i in 1 .. n + 1 {
		sb << ' [at identity="vendor/records/${100000 + i}" address="sha256:0f3a9c${1000000000 + i}b7e1d2c4a5968f7e6d5c4b3a2918f7e6d5c4b3a2918f7e6d5c4b3a291" at="2026-12-09T22:00:01Z"]'.bytes()
	}
	sb << ']'.bytes()
	return (cx.parse(sb.bytestr()) or { panic(err) }).elements[0]
}

fn rp422_bytes(n cx.Node) (u64, int) {
	_ := render_canonical(n)
	gc_collect()
	a0 := gc_total_allocated()
	t := render_canonical(n)
	return gc_total_allocated() - a0, t.len
}

fn test_render_canonical_of_a_large_index_allocates_at_most_twice_its_text_422() {
	small := rp422_index(2400)
	big := rp422_index(12000)
	assert render_canonical(small) == render_node(small)
	assert render_canonical(big) == render_node(big)
	$if !vgc ? {
		eprintln('render alloc 422: SKIP — gc_total_allocated counts only under vgc')
		return
	}
	sa, sl := rp422_bytes(small)
	ba, bl := rp422_bytes(big)
	sx := f64(sa) / f64(sl)
	bx := f64(ba) / f64(bl)
	lin := f64(ba) / (5.0 * f64(sa))
	rp422_say('T422 render_canonical n=2400 ${sl} B ${sx:.2f}x | n=12000 ${bl} B ${bx:.2f}x (bar ${rp422_bar}x) | linear ${lin:.3f} (bar 0.90..1.10)')
	assert bx <= rp422_bar, 'render_canonical ${bx:.2f}x at 12,000'
	assert sx <= rp422_bar, 'render_canonical ${sx:.2f}x at 2,400'
	assert lin >= 0.9 && lin <= 1.1, 'render_canonical 12,000 row is ${lin:.3f} x five 2,400 rows'
}

fn rp422_walk(n cx.Node, mut out []cx.Node) {
	out << n
	if n.kind() == .element {
		for it in n.element().items {
			rp422_walk(it, mut out)
		}
	}
}

const rp422_spellings = [
	'[a]',
	'[a b=x]',
	'[a b="x y" c=\'it\'\'s\' d="say \\"hi\\"" e="both \' and \\""]',
	'[a b="tab\\there" c="nl\\nhere" d="back\\\\slash" e=""]',
	'[a n=1 f=1.5 t=true z=null s="1" u="true" v="2026-12-09T22:00:00Z" w=2026-12-09T22:00:00Z]',
	'[a d=1.50 big=123456789012345678901234567890 at=:atom r=@ref1]',
	'[a x::string=1 y::i32=7 [b c=dotted.name [c d=1-doc] [e f="—"]]]',
	'[a #id1 b=1 [c]]',
	'[a &an b=1] [c *an]',
	'[a [b x] [c 1] [d]]',
	'[a [b [c [d e=f]]] [g h=i]]',
	'[cx:quote [b]]',
	'[a b=\'q\' [b c=1 [c]] [d e="f g"]]',
]

fn test_render_canonical_is_render_node_for_every_spelling_422() {
	mut plain := 0
	mut all := 0
	for src in rp422_spellings {
		d := cx.parse(src) or { continue }
		mut nodes := []cx.Node{}
		for top in d.elements {
			rp422_walk(top, mut nodes)
		}
		for n in nodes {
			all++
			if n.kind() == .element && render_plain_ok(n.element()) {
				plain++
			}
			assert render_canonical(n) == render_node(n), '${src}: ${render_canonical(n)} vs ${render_node(n)}'
		}
	}
	rp422_say('T422 render spellings: ${all} nodes, ${plain} plain')
	assert plain > 10 && all > plain, '${plain} plain of ${all}'
}
