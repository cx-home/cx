module store

import code { is_err_value, render_canonical }
import cx
import os
import time

// journal.md §3.3 `since $from $stream {wait-ms: N}` — the waiting read
// (cx-platform-fabric#5): on a single-node handle the head is read again
// every 10 ms until the stream holds `from` or the wait ends; the empty
// sequence when it never came; a wait outside 1..10,000 refuses CXER4610.
// The appends it waits for come through another handle on the same store.

fn jsw_append(j cx.Node, i int) {
	ev := cx.parse('[like i="${i}"]') or { panic('parse') }.elements[0]
	attribution := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('a')),
		cx.mk_entry('stream', cx.mk_string('s')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, attribution]) or { panic(err.msg()) }
	assert !is_err_value(r), render_canonical(r)
}

fn jsw_since(j cx.Node, from int, wait string) cx.Node {
	return journal_stdlib_builtin('journal-since', [j, cx.mk_int(i64(from)), cx.mk_string('s'),
		cx.mk_map([cx.mk_entry('wait-ms', cx.mk_string(wait))])]) or { panic(err.msg()) }
}

// jsw_url: a file:// store of its own per test (mem:// stores are not shared
// between handles)
fn jsw_url(name string) string {
	dir := os.join_path(os.temp_dir(), 'cx_jsw_${name}_${os.getpid()}')
	os.rmdir_all(dir) or {}
	os.mkdir_all(dir) or { panic(err) }
	return 'file://${dir}'
}

fn jsw_count(r cx.Node) int {
	return render_canonical(r).count('[entry ')
}

fn test_a_waiting_since_answers_the_entry_appended_during_its_wait() {
	code.caps_set_all()
	url := jsw_url('a')
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic(err.msg())
	}
	assert !is_err_value(j), render_canonical(j)
	jsw_append(j, 1)
	// the entry at seq 2 comes 200 ms into a 3 s wait, through a handle of its
	// own (the wait holds the reader's handle)
	w := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('t')]) or {
		panic(err.msg())
	}
	assert !is_err_value(w), render_canonical(w)
	th := spawn fn (w cx.Node) {
		time.sleep(200 * time.millisecond)
		jsw_append(w, 2)
	}(w)
	t0 := time.now()
	r := jsw_since(j, 2, '3000')
	took := time.since(t0).milliseconds()
	th.wait()
	assert jsw_count(r) == 1, 'the entry appended during the wait: ${render_canonical(r)}'
	assert render_canonical(r).contains('i="2"') || render_canonical(r).contains("i='2'"), render_canonical(r)
	assert took >= 150 && took < 2000, 'answered once the entry came, not at the wait end: ${took} ms'
	// a stream already holding `from` answers at once, the tail from it
	t1 := time.now()
	r2 := jsw_since(j, 1, '3000')
	assert jsw_count(r2) == 2, render_canonical(r2)
	assert time.since(t1).milliseconds() < 500
}

fn test_a_waiting_since_that_nothing_reaches_answers_empty_at_its_wait_end() {
	code.caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(jsw_url('b')), cx.mk_string('t')]) or {
		panic(err.msg())
	}
	jsw_append(j, 1)
	t0 := time.now()
	r := jsw_since(j, 2, '300')
	took := time.since(t0).milliseconds()
	assert !is_err_value(r), render_canonical(r)
	assert jsw_count(r) == 0, render_canonical(r)
	assert took >= 280 && took < 2000, 'waited the whole 300 ms: ${took} ms'
}

fn test_a_since_wait_outside_one_to_ten_thousand_ms_refuses() {
	code.caps_set_all()
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(jsw_url('c')), cx.mk_string('t')]) or {
		panic(err.msg())
	}
	for w in ['0', '10001', 'soon', '-5'] {
		r := jsw_since(j, 1, w)
		assert is_err_value(r) && render_canonical(r).contains('CXER4610'), 'wait-ms=${w}: ${render_canonical(r)}'
	}
}
