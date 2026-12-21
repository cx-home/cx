@[has_globals]
module fabric

import cx
import code { BusPattern, bus_attr_int, bus_int, bus_pattern_all, bus_str, caps_set_all, el_attr_str, is_err_value, new_env, render_canonical }
import store

// https://github.com/cx-home/cx-platform-fabric/issues/36: a delivered entry the pump does not
// splice (an event over the run lane's 64 KiB bound) wrote its event whole for bytes= alone
// (fab_event_bytes) and the served pump then rendered the whole entry again for its frame: two
// whole-event writes a delivery where the release wrote one. A served delivery writes the event
// at most once, its frame the bytes the rendering writes; bytes= is $cx:serialize's count.

fn bc_event() cx.Node {
	doc := cx.parse("[do :cx.orders [order k='1' '${'ab '.repeat(35000)}end']]") or { panic(err) }
	return doc.elements[0]
}

fn bc_journal(url string) (cx.Node, cx.Node) {
	jn := store.journal_stdlib_builtin('journal-open', [bus_str(url), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	r := fabric_publish([fb, bus_str('w'), bc_event(), cx.mk_map([
		cx.mk_entry('actor', bus_str('did:key:pub')),
		cx.mk_entry('authority', bus_str('fabric:publish')),
	])])
	assert !is_err_value(r), render_canonical(r)
	return fb, jn
}

fn bc_serialized(event cx.Node) i64 {
	text := cx.codec_emit_node('cx', event, false) or { panic(err) }
	return if text.ends_with('\n') { i64(text.len) } else { i64(text.len) + 1 }
}

fn test_a_served_delivery_of_an_event_over_the_lane_bound_writes_it_once() {
	caps_set_all()
	_, jn := bc_journal('mem://bc-served')
	g_fab_event_emits = 0
	g_fs_pump_renders = 0
	records, _ := fs_pump_rows(jn, 1, 'w', BusPattern{ kind: .all }, 3, 100, true)
	writes := g_fab_event_emits + g_fs_pump_renders
	assert records.len == 1 && records[0].matched
	// the frame the rendering path writes, bytes= the serialized count
	r := store.journal_stdlib_builtin('journal-since', [jn, cx.mk_int(1), bus_str('w')]) or {
		panic('journal-since unavailable')
	}
	e := r.element().items[0].element()
	mut attrs := e.attrs.clone()
	n := bc_serialized(bc_event())
	attrs << bus_attr_int('bytes', n)
	want := fs_text_frame_bytes('event', 3, cx.mk_element(cx.Element{
		name:  'entry'
		attrs: attrs
		items: e.items
	})) or { panic('frame') }
	assert records[0].frame.bytestr() == want.bytestr()
	assert el_attr_str(records[0].entry, 'bytes') == n.str()
	eprintln('served: ${writes} whole-event writes for one ${n}-byte event')
	assert writes <= 1, 'a served delivery wrote the event ${writes} times'
}

fn test_a_local_receive_of_an_event_over_the_lane_bound_does_not_write_it() {
	caps_set_all()
	fb, _ := bc_journal('mem://bc-local')
	mut env := new_env()
	sub := fabric_subscribe([fb, bus_str('w'), bus_pattern_all(), cx.mk_map([
		cx.mk_entry('from', bus_int(1)),
	])], mut env)
	assert !is_err_value(sub), render_canonical(sub)
	g_fab_event_emits = 0
	got := fabric_receive([sub, cx.mk_map([cx.mk_entry('max', bus_int(5))])], mut env) or {
		panic('receive')
	}
	writes := g_fab_event_emits
	assert !is_err_value(got), render_canonical(got)
	assert got.element().items.len == 1
	assert el_attr_str(*got.element().items[0].element(), 'bytes') == bc_serialized(bc_event()).str()
	eprintln('local: ${writes} whole-event writes')
	// the issue's bar: 0 — the append kept the count (store jrn_payload_bytes, DESIGN-36 L1)
	assert writes == 0, 'a local receive wrote the event ${writes} times'
}
