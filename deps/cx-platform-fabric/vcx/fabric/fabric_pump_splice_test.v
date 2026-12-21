@[has_globals]
module fabric

import os
import cx
import code { BusPattern, bus_attr, bus_attr_int, bus_str, caps_set_all, is_err_value, render_canonical }
import store

// https://github.com/cx-home/cx-platform-fabric/issues/33 slice B1: the served pump read each
// entry as a node, hydrated its event and rendered the whole entry again for its frame (~5.6 us
// a 1 KB row), while the journal holds the payload's canonical text. Over 100 one-line rows the
// pump renders nothing, and every frame is the bytes the rendering path writes.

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

// ps_rendered — the frames of the stream's entries as the pump wrote them before: the entry
// node the journal answers, with bytes= the byte count of its event's serialized text
fn ps_rendered(jn cx.Node, stream string, sub i64) [][]u8 {
	r := store.journal_stdlib_builtin('journal-since', [jn, cx.mk_int(1), bus_str(stream)]) or {
		panic('journal-since unavailable')
	}
	mut out := [][]u8{}
	for it in r.element().items {
		e := it.element()
		event := e.items[0].element().items[0]
		mut attrs := e.attrs.clone()
		text := cx.codec_emit_node('cx', event, false) or { panic(err) }
		attrs << bus_attr_int('bytes', if text.ends_with('\n') { text.len } else { text.len + 1 })
		out << fs_text_frame_bytes('event', sub, cx.mk_element(cx.Element{
			name:  'entry'
			attrs: attrs
			items: e.items
		})) or { panic('frame') }
	}
	return out
}

fn ps_pumped(jn cx.Node, stream string, sub int) [][]u8 {
	mut out := [][]u8{}
	mut cursor := i64(1)
	for {
		records, more := fs_pump_render(jn, cursor, stream, BusPattern{ kind: .all }, sub, 100)
		for rec in records {
			assert rec.matched
			assert rec.seq == cursor
			out << rec.frame
			cursor = rec.seq + 1
		}
		if !more {
			return out
		}
	}
	return out
}

fn ps_same(url string, events []cx.Node, what string) i64 {
	jn := ps_journal(url, 'w', events)
	g_fs_pump_renders = 0
	got := ps_pumped(jn, 'w', 7)
	renders := g_fs_pump_renders
	want := ps_rendered(jn, 'w', 7)
	assert got.len == events.len && want.len == events.len, what
	for i in 0 .. want.len {
		assert got[i].bytestr() == want[i].bytestr(), '${what} row ${i}'
	}
	return renders
}

fn test_a_window_of_one_line_rows_renders_nothing_and_its_frames_are_the_rendered_bytes() {
	body := 'x'.repeat(1024)
	mut plain := []cx.Node{}
	mut bus := []cx.Node{}
	for k in 0 .. 100 {
		plain << ps_doc('[order k=${k} ${body}]')
		bus << ps_doc('[do :cx.orders [order k=${k} ${body}]]')
	}
	assert ps_same('mem://ps-plain', plain, 'plain') == 0
	assert ps_same('mem://ps-bus', bus, 'bus') == 0
}

// the shapes the stored text and the rendering spell apart, and the ones they spell alike:
// whatever path a row takes, its frame is the rendering's bytes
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

fn test_every_shape_is_sent_as_the_rendering_writes_it_mem() {
	renders := ps_same('mem://ps-shapes', ps_shapes(), 'mem')
	eprintln('shapes mem: ${renders} of ${ps_shapes().len} rendered')
}

// file://: a row's event is parsed from its stored text, no kept event beside it
fn test_every_shape_is_sent_as_the_rendering_writes_it_file() {
	caps_set_all()
	dir := os.join_path(os.temp_dir(), 'cx_ps_file_${os.getpid()}')
	os.rmdir_all(dir) or {}
	defer {
		os.rmdir_all(dir) or {}
	}
	mut evs := ps_shapes()
	for k in 0 .. 40 {
		evs << ps_doc('[order k=${k} plain]')
	}
	renders := ps_same('file://${dir}/shapes', evs, 'file')
	eprintln('shapes file: ${renders} of ${evs.len} rendered')
}

fn test_each_shape_behind_a_window_of_plain_rows_keeps_the_stream_whole() {
	mut evs := []cx.Node{}
	for i, n in ps_shapes() {
		for k in 0 .. 5 {
			evs << ps_doc('[order k=${i * 10 + k} plain]')
		}
		evs << n
	}
	assert ps_same('mem://ps-mixed', evs, 'mixed') < i64(evs.len)
}

// https://github.com/cx-home/cx-platform-fabric/issues/33 slice B1 (re-plan 1): a spliced row's
// payload= is the address its append already made; the pump hashed every row's text again
// (store.jrn_run_payload_addr, ~0.35 us a 1 KB row: 10-16 of ~110 pump samples, pf33-p2b s7).
// 100 spliced rows hash no payload, and their frames are still the rendered bytes.
fn test_a_spliced_window_hashes_no_payload_for_its_addresses() {
	body := 'x'.repeat(1024)
	mut evs := []cx.Node{}
	for k in 0 .. 100 {
		evs << ps_doc('[order k=${k} ${body}]')
	}
	jn := ps_journal('mem://ps-addr', 'w', evs)
	g_fs_pump_renders = 0
	h0 := g_jrn_run_addr_hash_n
	got := ps_pumped(jn, 'w', 7)
	hashed := g_jrn_run_addr_hash_n - h0
	assert g_fs_pump_renders == 0, 'the window was not spliced (${g_fs_pump_renders} renders)'
	assert got.len == 100
	assert hashed == 0, '100 spliced rows hashed ${hashed} payloads for payload= (want 0)'
	want := ps_rendered(jn, 'w', 7)
	for i in 0 .. want.len {
		assert got[i].bytestr() == want[i].bytestr(), 'row ${i}'
	}
}
