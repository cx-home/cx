module fabric

import os
import cx
import code { BusPattern, MatchEnv, bus_int, bus_pattern_all, bus_str, el_attr_str, is_err_value, new_env, render_canonical, caps_set_all }
import store

// https://github.com/cx-home/cx-platform-fabric/issues/33 slice B3: every received `[entry]`
// carries `bytes=`, its stored payload's byte count — `$cx:serialize` of the event, counted —
// on both tiers, so a consumer that reports an event's size does not write the event again.

fn eb_env() MatchEnv {
	return new_env()
}

fn eb_serialized(event cx.Node) int {
	// cx_mod_serialize: the codec's text, its final LF written
	text := cx.codec_emit_node('cx', event, false) or { panic(err) }
	return if text.ends_with('\n') { text.len } else { text.len + 1 }
}

fn eb_events() []cx.Node {
	mut out := []cx.Node{}
	for t in ['[order k=1 hello]', '[do :cx.orders [order k=2 ${'x'.repeat(1024)}]]',
		"[order at='2026-01-02T03:04:05.120Z' [line 1] [line 2]]", "[note b='naïve café' 'two words']",
		'[m {b: 1, a: 2}]', '[a::int 5]', '[a b::decimal=1.10]', '[a b=1-doc [c x.y]]'] {
		doc := cx.parse(t) or { panic(err) }
		out << doc.elements[0]
	}
	return out
}

fn eb_fabric(url string) (cx.Node, cx.Node) {
	jn := store.journal_stdlib_builtin('journal-open', [bus_str(url), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	for ev in eb_events() {
		r := fabric_publish([fb, bus_str('w'), ev, cx.mk_map([
			cx.mk_entry('actor', bus_str('did:key:pub')),
			cx.mk_entry('authority', bus_str('fabric:publish')),
		])])
		assert !is_err_value(r), render_canonical(r)
	}
	return fb, jn
}

fn eb_check(e cx.Element, what string) {
	event := e.items[0].element().items[0]
	assert el_attr_str(e, 'bytes') == eb_serialized(event).str(), '${what}: ${render_canonical(event)}'
}

fn eb_dir(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx_eb_${name}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	return dir
}

fn test_an_entry_received_in_process_carries_its_payloads_byte_count() {
	caps_set_all()
	dir := eb_dir('local')
	defer {
		os.rmdir_all(dir) or {}
	}
	eb_local('mem://eb-local')
	eb_local('file://${dir}/j')
}

fn eb_local(url string) {
	fb, _ := eb_fabric(url)
	mut env := eb_env()
	sub := fabric_subscribe([fb, bus_str('w'), bus_pattern_all(), cx.mk_map([
		cx.mk_entry('from', bus_int(1)),
	])], mut env)
	assert !is_err_value(sub), render_canonical(sub)
	r := fabric_receive([sub, cx.mk_map([cx.mk_entry('max', bus_int(50))])], mut env) or { panic('receive') }
	assert !is_err_value(r), render_canonical(r)
	assert r.element().items.len == eb_events().len
	for i, it in r.element().items {
		eb_check(*it.element(), '${url} local ${i}')
	}
}

fn test_a_pushed_entry_carries_its_payloads_byte_count_spliced_or_rendered() {
	caps_set_all()
	dir := eb_dir('served')
	defer {
		os.rmdir_all(dir) or {}
	}
	eb_served('mem://eb-served')
	eb_served('file://${dir}/j')
}

fn eb_served(url string) {
	_, jn := eb_fabric(url)
	for pat in [BusPattern{ kind: .all }, BusPattern{ kind: .head, text: 'order' }] {
		records, _ := fs_pump_render(jn, 1, 'w', pat, 3, 100)
		mut n := 0
		for rec in records {
			if !rec.matched {
				continue
			}
			doc := cx.parse(rec.frame[17..].bytestr()) or { panic(err) }
			eb_check(*doc.elements[0].element(), '${url} served ${rec.seq}')
			n++
		}
		assert n > 0
	}
}
