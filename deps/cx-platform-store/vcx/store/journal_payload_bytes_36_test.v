module store

// journal_payload_bytes_36_test.v — https://github.com/cx-home/cx-platform-fabric/issues/36 slice L1
// (DESIGN-36 addendum 1, issuecomment-7871183413). Every entry fabric delivers carries bytes=, the
// byte count of `$cx:serialize` of its event. An event over the run lane's 64 KiB bound has no run
// frame, so fabric's on-process receive wrote the whole event again only to count it
// (fab_event_bytes: ~4.7 ms a 4 MB message). The append already wrote it once: the node lane's
// address is the hash of cx_emit_node's text plus one LF, the very bytes codec_emit_node('cx', …)
// writes. The store keeps that count by payload address (outside every hash), and
// jrn_payload_bytes answers it with no write. An event the node lane does not take keeps no count
// (0), and fabric counts it as before.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import strings

fn jpb_open(url string) cx.Node {
	caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

// jpb_append_read appends `src` and reads it back: the entry's payload address and its event
fn jpb_append_read(j cx.Node, seq int, src string) (string, cx.Node) {
	ev := (cx.parse(src) or { panic('parse') }).elements[0]
	at := [cx.mk_entry('stream', cx.mk_string('t/x')), cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('fabric:publish'))]
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(at)]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
	e := journal_stdlib_builtin('journal-read', [j, cx.mk_int(seq), cx.mk_string('t/x')]) or {
		panic('read')
	}
	assert e.is_element() && e.element().name == 'entry', render_canonical(e).limit(200)
	mut addr := ''
	for a in e.element().attrs {
		if a.name == 'payload' {
			addr = cx.scalar_value_str_public(a.value)
		}
	}
	mut event := cx.mk_string('')
	for ch in e.element().items {
		if ch.is_element() && ch.element().name == 'event' && ch.element().items.len > 0 {
			event = ch.element().items[0]
		}
	}
	return addr, event
}

// jpb_serialized is $cx:serialize's byte count of `event` (fabric's fab_event_bytes)
fn jpb_serialized(event cx.Node) i64 {
	text := cx.codec_emit_node('cx', event, false) or { panic('emit') }
	return if text.ends_with('\n') { i64(text.len) } else { i64(text.len) + 1 }
}

fn test_an_event_over_the_lane_bound_keeps_its_serialized_byte_count_36() {
	g_jrn_run_lane = true
	j := jpb_open('mem://jpb36')
	jj, _, _ := jrn_get_open(j)
	body := strings.repeat(`x`, 105 * 1024)
	big := strings.repeat(`y`, 4 * 1024 * 1024)
	shapes := ["[do :cx.orders [order k='1' '${body}']]", "[do :cx.orders [order k='1' '${big}']]",
		'[order k=2 ${body}]']
	for i, src in shapes {
		addr, event := jpb_append_read(j, i + 1, src)
		assert addr != ''
		want := jpb_serialized(event)
		got := jrn_payload_bytes(jj.store_id, addr)
		println('L1 shape ${i}: kept ${got}, serialized ${want}')
		assert got == want, 'shape ${i}: the store kept ${got} bytes for an event that serializes to ${want}'
	}
}

fn test_an_event_the_node_lane_does_not_take_keeps_no_count_36() {
	g_jrn_run_lane = true
	j := jpb_open('mem://jpb36n')
	jj, _, _ := jrn_get_open(j)
	body := strings.repeat(`x`, 70 * 1024)
	// a map literal and an instant with an offset: strict-canonical rewrites them, so its text is
	// not the serialized one; a 1 KB event: its run frame counts it
	shapes := ["[e [m {b: 1, a: 2}] '${body}']", "[e at=2026-12-19T10:00:00+05:00 '${body}']",
		'[order k=3 small]']
	for i, src in shapes {
		addr, event := jpb_append_read(j, i + 1, src)
		got := jrn_payload_bytes(jj.store_id, addr)
		println('L1 excluded shape ${i}: kept ${got}, serialized ${jpb_serialized(event)}')
		assert got == 0 || got == jpb_serialized(event), 'shape ${i}: kept ${got} != serialized ${jpb_serialized(event)}'
		if i == 2 {
			assert got == 0, 'a run-lane event kept a count (${got}): its frame holds one'
		}
	}
}
