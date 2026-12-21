@[has_globals]
module fabric

import cx
import code { BusPattern, bus_attr, bus_attr_int, bus_str, is_err_value, render_canonical }
import store

// https://github.com/cx-home/cx-platform-fabric/issues/33 slice B1: a program's subscription
// names a topic atom or a head (a subscription with no filter is only the engine's own), so a
// spliced window decides the pattern without the hydrated entry: on the frame's kept event, or
// on its text.

const sp_patterns = [BusPattern{ kind: .atom, text: 'order' }, BusPattern{ kind: .head, text: 'a' },
	BusPattern{ kind: .atom, text: 'a' }, BusPattern{ kind: .atom, text: 't', glob: true },
	BusPattern{ kind: .atom, text: 't.u' }, BusPattern{ kind: .head, text: 'do' }, BusPattern{ kind: .all }]

fn test_a_window_of_a_topic_or_a_head_renders_nothing() {
	body := 'x'.repeat(1024)
	mut evs := []cx.Node{}
	for k in 0 .. 100 {
		evs << ps_doc(if k % 4 == 1 { '[do :t.u [order k=${k} ${body}]]' } else { '[order k=${k} ${body}]' })
	}
	jn := ps_journal('mem://sp-topic', 'w', evs)
	for p in [BusPattern{ kind: .atom, text: 'order' }, BusPattern{ kind: .head, text: 'do' },
		BusPattern{ kind: .atom, text: 't', glob: true }] {
		g_fs_pump_renders = 0
		recs, _ := fs_pump_render(jn, 1, 'w', p, 1, 100)
		assert g_fs_pump_renders == 0
		sp_same(recs, fs_rendered(jn, p), p.text)
	}
}

fn fs_rendered(jn cx.Node, p BusPattern) []FsPumpRecord {
	recs, _ := fs_pump_rows(jn, 1, 'w', p, 1, 256, false)
	return recs
}

fn sp_same(got []FsPumpRecord, want []FsPumpRecord, what string) {
	assert got.len == want.len, what
	for i in 0 .. want.len {
		assert got[i].seq == want[i].seq && got[i].matched == want[i].matched, '${what} ${i}'
		assert got[i].frame.bytestr() == want[i].frame.bytestr(), '${what} ${i}'
	}
}

fn test_every_shape_is_matched_as_its_event_is() {
	jn := ps_journal('mem://sp-shapes', 'w', ps_shapes())
	for p in sp_patterns {
		recs, _ := fs_pump_rows(jn, 1, 'w', p, 1, 256, true)
		sp_same(recs, fs_rendered(jn, p), '${p.kind} ${p.text}')
	}
}

fn test_a_text_is_matched_as_its_parse_is() {
	mut told := 0
	for n in ps_shapes() {
		text := (cx.codec_emit_node('cx', n, false) or { continue }).trim_right('\n') + '\n'
		event := (cx.parse(text) or { continue }).elements[0]
		for p in sp_patterns {
			hit := fs_splice_matches(p, &store.JrnRunFrame{ payload: text }) or { continue }
			assert hit == fs_pattern_matches(p, event), '${p.kind} ${p.text} ${text}'
			told++
		}
	}
	assert told > 100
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
