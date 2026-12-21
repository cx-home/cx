@[has_globals]
module fabric

import cx
import code { BusPattern, bus_attr, bus_attr_int, bus_str, is_err_value, render_canonical }
import store

// https://github.com/cx-home/cx-platform-fabric/issues/33 slice B1: which rows the pump sends as
// the text the journal holds. A row read from its text alone (file://: no kept event) is taken
// by the text's class, and every text of the class renders as itself; a subscription with a
// §9.1 policy is never spliced (its pump gates and re-renders the entry node).

fn test_every_shape_is_sent_as_the_rendering_writes_it_from_its_text() {
	// the text's own class, with no kept event beside it (a file:// row)
	mut taken := 0
	for n in ps_shapes() {
		line := (cx.codec_emit_node('cx', n, false) or { continue }).trim_right('\n') + '\n'
		if line.count('\n') != 1 || !line.starts_with('[') || !fs_line_is_rendering(line) {
			continue
		}
		taken++
		back := cx.parse(line) or { panic(err) }
		assert render_canonical(back.elements[0]) + '\n' == line
	}
	eprintln('shapes text: ${taken} of ${ps_shapes().len} taken')
	assert taken > 10
	assert fs_line_is_rendering("[do :cx.orders [order k=17 note='a b' ${'x'.repeat(1024)}]]\n")
}

fn test_a_text_outside_the_class_is_rendered() {
	for t in ['[a b=x.y]', '[a b=1-doc]', '[a b=2026-01-02]', '[a\n  [b 1]\n]', '[a {b: 1}]', '[a (1, 2)]', '[a [1, 2]]', '[a #id x]', '[a @r]', '[?a b]', '[:a b]', '(a)', 'a', '[a b', '[a b]]', '[a::int 5]', "[a b='c'd]", "[a 'it\\'s']"] {
		assert !fs_line_is_rendering(t + '\n'), t
	}
}

fn test_a_gated_subscription_reads_the_entries_it_gates() {
	mut evs := []cx.Node{}
	for k in 0 .. 20 {
		evs << ps_doc('[order k=${k} body]')
	}
	jn := ps_journal('mem://ps-gated', 'w', evs)
	g_fs_pump_renders = 0
	gated, _ := fs_pump_rows(jn, 1, 'w', BusPattern{ kind: .all }, 1, 100, false)
	assert gated.len == 20 && g_fs_pump_renders == 20
	assert gated[19].entry.items.len == 1
	assert gated[19].entry.attr('bytes') == '18'
	plain, _ := fs_pump_rows(jn, 1, 'w', BusPattern{ kind: .all }, 1, 100, true)
	assert plain.len == 20 && g_fs_pump_renders == 20
	for i in 0 .. 20 {
		assert plain[i].frame == gated[i].frame
	}
}

fn ps_doc(text string) cx.Node {
	doc := cx.parse(text) or { panic('${text}: ${err}') }
	return doc.elements[0]
}

fn ps_journal(url string, stream string, events []cx.Node) cx.Node {
	jn := store.journal_stdlib_builtin('journal-open', [bus_str(url), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	for i, ev in events {
		r := fabric_publish([fb, bus_str(stream), ev, cx.mk_map([
			cx.mk_entry('actor', bus_str(if i % 7 == 3 { 'a b/c.d' } else { 'did:key:pub' })),
			cx.mk_entry('authority', bus_str('fabric:publish')),
		])])
		assert !is_err_value(r), render_canonical(r)
	}
	return jn
}

fn ps_shapes() []cx.Node {
	mut out := []cx.Node{}
	for t in ['[a 1]', '[a]', '[a b=1]', "[a b='1']", '[a b=x.y]', "[a b='x/y']", '[a b=x:y]',
		"[a b='two words' c=:atom]", '[a b=true]', "[a b='true']", '[a b=1.50]', '[a b=2026-01-02]',
		"[a at='2026-01-02T03:04:05.120Z']", "[a at='2026-01-02T03:04:05.000Z' x]", '[a [b 1] [c 2]]',
		'[a [b [c [d deep]]]]', "[a 'x' [b 1] 'y']", "[do :t.u [b k='1' 'one two']]", '[a hello, world]',
		'[a {b: 1, a: 2}]', '[a (1, 2)]', '[a [1, 2]]', '[a 1 2 3]', "[a 'it''s']", '[a "it\'s"]',
		"[a 'line\\nfeed']", '[a naïve café]', "[a b='naïve']", '[a a=b c]', '[a x-1 y_2 3/4 5%]',
		'[a 12:30:00]', '[a 2026-01-02]', '[a null]', '[a b=null]', '[a b=1-doc]', "[a '']", "[a b='']",
		'[a.b c]', '[a 007]', "[a '007']", '[a 1e3]', '[a -5]', '[a b=-5]', '[a 12345678901234567890]',
		"[a b='P1D']", '[a b=P1D]', "[a ' lead']", '[a::int 5]', '[a b::decimal=1.10]'] {
		doc := cx.parse(t) or { continue }
		if doc.elements.len == 1 {
			out << doc.elements[0]
		}
	}
	// built nodes: untyped values, an instant with a trailing zero, inner spaces, a string item
	for n in [
		cx.Element{ name: 'b', attrs: [bus_attr('n', '7')], items: [bus_str('a  b')] },
		cx.Element{ name: 'b', attrs: [bus_attr_int('n', 7)], items: [bus_str('7')] },
		cx.Element{ name: 'b', attrs: [cx.Attribute{ name: 'n', value: cx.sv_of(i64(7)) }] },
		cx.Element{ name: 'b', attrs: [cx.Attribute{ name: 'n', value: cx.sv_of(true) }] },
		cx.Element{ name: 'b', attrs: [bus_attr('at', '2026-01-02T03:04:05.100Z')] },
		cx.Element{ name: 'b', items: [bus_str('one'), bus_str('two')] },
		cx.Element{ name: 'b', items: [bus_str('a  b')] },
		cx.Element{ name: 'b', items: [bus_str('trail ')] },
		cx.Element{ name: 'b', items: [bus_str("it's \"both\" \\ here")] },
	] {
		out << cx.mk_element(n)
	}
	return out
}
