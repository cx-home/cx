module fabric

import cx
import code { BusPattern, bus_str, is_err_value, render_canonical }
import store

// cx-platform-fabric#5 (box-p-f5imem2, 11-29: one 3x1 load pass of 120,000
// publishes on the native kit — cross-node delivery fell 139 s behind at p50,
// store-serve grew to 370 MB, 16 events were still undelivered when the
// observers' wait ran out): the served pump read `journal-since cursor`, the
// stream's WHOLE tail above the cursor, to frame at most `room` events of it
// (the pending window), and read it all again for the next window — draining
// a backlog of n entries read about n * n / (2 * room) of them, and every
// read's reply sat in the store daemon's heap. The embedded tier read the
// tail a window at a time since cx-platform-fabric#8 (stdlib_fabric.v); the
// pump now does too: [cursor, cursor + room) up to fs_pump_window entries.

fn pw_journal(name string, stream string, n int) cx.Node {
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://${name}'), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	for i in 0 .. n {
		doc := cx.parse('[m i="${i}"]') or { panic(err) }
		r := fabric_publish([fb, bus_str(stream), doc.elements[0], cx.mk_map([cx.mk_entry('actor', bus_str('did:key:pub')),
			cx.mk_entry('authority', bus_str('fabric:publish'))])])
		assert !is_err_value(r), render_canonical(r)
	}
	return jn
}

fn test_a_pump_behind_by_a_backlog_reads_one_window_not_the_tail() {
	jn := pw_journal('pw-one', 'w', 1000)
	g_fs_pump_read = 0
	records, more := fs_pump_render(jn, 1, 'w', BusPattern{ kind: .all }, 1, 10)
	assert records.len == 10
	assert records[0].seq == 1 && records[9].seq == 10
	assert more, 'entries remain behind the window'
	assert g_fs_pump_read <= 10, 'one window of 10 framed events read ${g_fs_pump_read} entries'
}

fn test_draining_a_backlog_reads_each_entry_about_once_and_delivers_each_once_in_order() {
	n := 1000
	jn := pw_journal('pw-drain', 'w', n)
	g_fs_pump_read = 0
	mut cursor := i64(1)
	mut got := []i64{}
	for {
		records, more := fs_pump_render(jn, cursor, 'w', BusPattern{ kind: .all }, 1, 7)
		for rec in records {
			assert rec.matched
			got << rec.seq
			cursor = rec.seq + 1
		}
		if !more {
			break
		}
	}
	assert got.len == n, 'delivered ${got.len} of ${n}'
	for i, seq in got {
		assert seq == i64(i + 1)
	}
	// linear, not n * n / (2 * room) (~71,000 here)
	assert g_fs_pump_read <= 2 * n, 'draining ${n} entries in windows of 7 read ${g_fs_pump_read}'
}

fn test_an_unwindowed_subscriber_reads_at_most_fs_pump_window_a_round() {
	jn := pw_journal('pw-big', 'w', 600)
	g_fs_pump_read = 0
	records, more := fs_pump_render(jn, 1, 'w', BusPattern{ kind: .all }, 1, 2147483647)
	assert more
	assert records.len == 256 && records[255].seq == 256
	assert g_fs_pump_read <= 256
}

fn test_a_pump_at_the_head_reads_nothing_and_says_nothing_remains() {
	jn := pw_journal('pw-head', 'w', 5)
	records, more := fs_pump_render(jn, 6, 'w', BusPattern{ kind: .all }, 1, 10)
	assert records.len == 0
	assert !more
	tail, more2 := fs_pump_render(jn, 4, 'w', BusPattern{ kind: .all }, 1, 10)
	assert tail.len == 2 && tail[1].seq == 5
	assert !more2, 'a window that reached the head leaves nothing behind'
}
