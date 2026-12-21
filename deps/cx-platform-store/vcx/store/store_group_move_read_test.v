module store

import code { caps_set_all, is_err_value, render_canonical }
import cx

// store_group_move_read_test.v — an ownership move reads the source group's
// aggregate in windows of at most grp_move_read_window entries
// (distributed_store.md §5.4 Ownership move, step 1; cx-private#784 M2: a
// 100,000-entry pre-copy read as ONE since held the source leaseholder past
// the client's idle budget and the move refused "no voter served the read").

fn mvr_open(name string) cx.Node {
	caps_set_all()
	jh := jrn_open([cx.mk_string('mem://${name}'), cx.mk_string('t')]) or {
		panic('journal-open unclaimed')
	}
	assert !is_err_value(jh), 'journal-open refused: ${render_canonical(jh)}'
	return jh
}

fn mvr_append(jh cx.Node, stream string, i int) {
	ev := (cx.parse('[ev i="${i}"]') or { panic('parse event') }).elements[0]
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('did:key:test')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream))])
	r := journal_stdlib_builtin('journal-append', [jh, ev, at]) or { panic('append') }
	assert !is_err_value(r), 'append refused: ${render_canonical(r)}'
}

fn mvr_seqs(es []cx.Node) []int {
	return es.map(jrn_entry_attr(it.element(), 'seq').int())
}

// 2,500 entries of `agg` among 278 of another stream: every window size reads
// the same entries a since reads, in order, and asks for at most `window`
// entries a read — ceil(n / window) reads that answer, then one empty read
fn test_a_move_reads_the_aggregate_in_windows_and_misses_no_entry() {
	jh := mvr_open('mvr-windows')
	for i in 0 .. 2500 {
		mvr_append(jh, 'agg', i)
		if i % 9 == 0 {
			mvr_append(jh, 'other', i)
		}
	}
	since := journal_stdlib_builtin_op('journal-since', [jh, cx.mk_int(1), store_str('agg')]) or {
		panic('since')
	}
	want := grp_seq_items(since).filter(it.is_element() && it.element().name == 'entry')
	assert want.len == 2500
	for window in [1, 7, 1024, 4096] {
		got, reads := grp_move_read_windowed(jh, 'agg', 1, window) or { panic(err) }
		assert got.len == 2500, 'window ${window}: ${got.len} entries'
		assert mvr_seqs(got) == mvr_seqs(want), 'window ${window}: the entries differ from a since'
		assert got.map(jrn_entry_attr(it.element(), 'hash')) == want.map(jrn_entry_attr(it.element(),
			'hash'))
		assert reads == (2500 + window - 1) / window + 1, 'window ${window}: ${reads} reads'
	}
	// the move's tail read: from a position on, to the head
	tail, _ := grp_move_read_windowed(jh, 'agg', 1001, 1024) or { panic(err) }
	assert mvr_seqs(tail) == []int{len: 1500, init: index + 1001}
	none_left, reads := grp_move_read_windowed(jh, 'agg', 2501, 1024) or { panic(err) }
	// an empty first window is read again as a since (a stream above a retention
	// floor starts at its seam): at the head, nothing either way
	assert none_left.len == 0 && reads == 2
	// the move reads at the spec's window
	assert grp_move_read_window == 1024
	all := grp_move_read(jh, 'agg', 1) or { panic(err) }
	assert all.len == 2500
}
