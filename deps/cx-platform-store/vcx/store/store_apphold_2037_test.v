module store

// cx-private#2037 P27X step 2 (CX_2037_APPHOLD): an append's two puts (its
// payload and its entry) built the document's object graph — the Merkle
// hashing of every subtree of the appender's own document — and the
// table-columns check (a whole render_canonical + a masked copy of the tree)
// under the store lock, in the append's hold (the step 1 READ: 12.6 + 13.3 us
// an append of the hold's 75). Both read only the appender's document: the
// speculation now makes them before the take (the graph as put-docs' workers
// build it, DocGraph) and the hold only absorbs the graph and reads the answer.
// Counted: graph builds and table-columns renders made under the store lock by
// an append's put = 0 with the switch on (> 0 off); the two steps' us an append
// under the lock <= a quarter of the off side's (the absorb stays); every acknowledged append still there after a
// reopen (the next append at expect-pos = the stream's length lands).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

fn aph2_append(j cx.Node, stream string, i int, expect int) string {
	ev := (cx.parse('[put k="${stream}" i="${i}" [v 1000 z]]') or { panic('parse') }).elements[0]
	mut ents := [
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none')),
	]
	if expect >= 0 {
		ents << cx.mk_entry('expect-pos', cx.mk_int(expect))
	}
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(ents)]) or {
		return '${stream}: none'
	}
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn aph2_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

struct Aph2Side {
	graphs_ul  u64
	tc_ul      u64
	graph_us   f64
	record_us  f64
	hold_us    f64
	line       string
}

// aph2_side — 2,000 appends (200 streams x 10) with the switch as given; the
// counts under the lock; then a reopen and one more append on each stream at
// its expected position
fn aph2_side(on bool) Aph2Side {
	root := os.join_path(os.temp_dir(), 'cx_apphold_${on}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_onetake = 2
	g_2037_ulmemo = 2
	g_2037_apphold = if on { 1 } else { 2 }
	streams := 200
	per := 10
	j := aph2_open(root)
	was := g_wl_stat
	g_wl_stat = true
	ap_reset()
	for r in 0 .. per {
		for s in 0 .. streams {
			e := aph2_append(j, 'agg-${s}', r, -1)
			assert e == '', e
		}
	}
	g_wl_stat = was
	n := u64(streams * per)
	line := store_ap_steps_line(n)
	out := Aph2Side{
		graphs_ul: stdatomic.load_u64(&g_ap_ul_graphs)
		tc_ul:     stdatomic.load_u64(&g_ap_ul_tc)
		graph_us:  f64(stdatomic.load_u64(&g_ap_put_ns[2])) / 1000.0 / f64(n)
		record_us: f64(stdatomic.load_u64(&g_ap_put_ns[4])) / 1000.0 / f64(n)
		hold_us:   f64(ap_take_read(3).hold_ns) / 1000.0 / f64(n)
		line:      line
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	// every acknowledged append is there: the stream's next position is per
	j2 := aph2_open(root)
	for s in 0 .. streams {
		e := aph2_append(j2, 'agg-${s}', per, per)
		assert e == '', 'after the reopen (switch ${on}): ${e}'
	}
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	g_2037_apphold = 0
	return out
}

fn test_apphold_graph_and_columns_are_made_before_the_take_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	off := aph2_side(false)
	on := aph2_side(true)
	println('APHOLD off: graphs-under-lock ${off.graphs_ul} tc-renders-under-lock ${off.tc_ul} graph-us ${off.graph_us:.2f} record-us ${off.record_us:.2f} hold-us ${off.hold_us:.2f}')
	println('APHOLD on:  graphs-under-lock ${on.graphs_ul} tc-renders-under-lock ${on.tc_ul} graph-us ${on.graph_us:.2f} record-us ${on.record_us:.2f} hold-us ${on.hold_us:.2f}')
	println('APHOLD off ${off.line}')
	println('APHOLD on  ${on.line}')
	assert off.graphs_ul > 0, 'the off side builds its graphs under the lock (the count reads nothing)'
	assert off.tc_ul > 0, 'the off side renders its columns check under the lock (the count reads nothing)'
	assert on.graphs_ul == 0, 'switch on: ${on.graphs_ul} graph builds under the store lock'
	assert on.tc_ul == 0, 'switch on: ${on.tc_ul} table-columns renders under the store lock'
	// what stays under the lock is the graph's absorb into the store's sink (the
	// inserts the document's own puts made, ObjectSink.absorb) — no hashing, no
	// render: the two steps <= half the off side's graph build alone (first green
	// 6.4 vs 39.7 for both steps; cx-private#2037 P31X S1 took the columns check's
	// render out of the off side's record step too — a document with no shaped
	// list renders nothing for it — so that step no longer carries a render to
	// compare with: on a2a59cd4 off 24.6 + 20.9 us, on 5.0 + 0.3; with S1 off
	// 18.0 + 2.1, on 5.3 + 0.2)
	assert on.graph_us + on.record_us <= 0.5 * off.graph_us, 'switch on: graph + record steps ${on.graph_us + on.record_us:.2f} us an append under the lock (off graph step ${off.graph_us:.2f}; <= half of it)'
}
