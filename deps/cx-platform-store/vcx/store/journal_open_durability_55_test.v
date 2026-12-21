module store

// cx-platform-connector#55, RULED: AUDIT-FLUSH (a) — the journal half. A
// connector run's audit records may be flushed in GROUPS rather than one
// device flush a record. The store already has the group: its `background`
// level (store.md §10.1, DUR-1) acknowledges a commit from the page cache and
// its flusher makes one `full` device flush of the logs at most every
// `flush-interval-ms`; a `full` commit makes its own flush, which covers
// every byte before it; a close makes a last flush. What the journal lacked:
// journal:open forwarded only the at-rest and identity keys (journal.md
// §3.1), so a journal's store could take its level only from a store opened
// on the same root first. Now journal:open (and its store) take
// `durability` and `flush-interval-ms`, refused CXER1100 as the store refuses
// them; a journal opened without them is at `full`, as before.
//
// Counted by the store's device-flush counters (cxstore.sync_count_*).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn jod_syncs() u64 {
	return cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
}

fn jod_opts(kv map[string]string) cx.Node {
	mut es := []cx.MapEntry{}
	for k, v in kv {
		es << cx.mk_entry(k, cx.mk_string(v))
	}
	return cx.mk_map(es)
}

fn jod_open(url string, kv map[string]string) cx.Node {
	mut args := [cx.mk_string(url), cx.mk_string('tenant-1')]
	if kv.len > 0 {
		args << jod_opts(kv)
	}
	return journal_stdlib_builtin('journal-open', args) or { panic('open ${url}') }
}

fn jod_append(j cx.Node, i int, level string) string {
	ev := (cx.parse('[audit kind=:publish run="r-1" n=${i} [detail [outbound bus="b"]]]') or {
		panic('parse')
	}).elements[0]
	mut es := [
		cx.mk_entry('actor', cx.mk_string('connector:c')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('audit/c')),
	]
	if level != '' {
		es << cx.mk_entry('durability', cx.mk_string(level))
	}
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(es)]) or { return 'none' }
	if is_err_value(r) {
		return render_canonical(r)
	}
	return ''
}

fn jod_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

fn jod_head(j cx.Node) string {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('audit/c')]) or { panic('head') }
	return if h.is_element() { jrn_entry_attr(h.element(), 'seq') } else { render_canonical(h) }
}

fn jod_root(tag string) string {
	r := os.join_path(os.temp_dir(), 'cx_jod_55_${tag}_${os.getpid()}')
	os.rmdir_all(r) or {}
	return r
}

// a journal opened at `background` makes no device flush an append: its
// store's flusher flushes the group, and a `full` append covers the group
fn test_journal_open_takes_the_group_flush_level_55() {
	caps_set_all()
	root := jod_root('bg')
	defer {
		os.rmdir_all(root) or {}
	}
	j := jod_open('file://${root}/a', {
		'durability':        'background'
		'flush-interval-ms': '10'
	})
	assert !is_err_value(j), 'journal:open {durability: "background"}: ${render_canonical(j)}'
	s0 := jod_syncs()
	for i in 0 .. 200 {
		assert jod_append(j, i, '') == '', 'append ${i}'
	}
	n := jod_syncs() - s0
	println('AUDIT-FLUSH background: ${n} device flushes over 200 appends')
	assert n < 100, '${n} device flushes over 200 appends of a journal opened at background (one an append: the level was not taken)'
	// the run's last record at `full`: its own flush, covering the group
	s1 := jod_syncs()
	assert jod_append(j, 200, 'full') == ''
	assert jod_syncs() > s1, 'a full append on a background journal made no device flush'
	jod_close(j)
	// a clean close loses nothing
	j2 := jod_open('file://${root}/a', map[string]string{})
	assert jod_head(j2) == '201', 'reopened head: ${jod_head(j2)}'
	jod_close(j2)
}

// `full` stays the default: a journal opened with no level flushes every
// append, as before
fn test_journal_open_without_a_level_stays_full_55() {
	caps_set_all()
	root := jod_root('full')
	defer {
		os.rmdir_all(root) or {}
	}
	j := jod_open('file://${root}/a', map[string]string{})
	s0 := jod_syncs()
	for i in 0 .. 20 {
		assert jod_append(j, i, '') == ''
	}
	n := jod_syncs() - s0
	assert n >= 20, '${n} device flushes over 20 appends at the default level (full: one each)'
	jod_close(j)
}

// a level or interval the store does not know refuses the open CXER1100 —
// never a silently weaker journal
fn test_journal_open_refuses_an_unknown_level_55() {
	caps_set_all()
	root := jod_root('bad')
	defer {
		os.rmdir_all(root) or {}
	}
	for kv in [{
		'durability': 'fast'
	}, {
		'durability':        'background'
		'flush-interval-ms': '0'
	}] {
		j := jod_open('file://${root}/a', kv)
		assert is_err_value(j) && render_canonical(j).contains('CXER1100'), 'journal:open ${kv}: ${render_canonical(j)}'
	}
}
