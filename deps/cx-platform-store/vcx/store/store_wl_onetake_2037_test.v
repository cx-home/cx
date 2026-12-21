module store

// cx-private#2037 LEVERS P7X (S-B + C4), W2 (64 writers, 10 M aggregates, a
// store whose cold stack keeps 137 levels): every append wanted the store's
// write lock again and again — 53,111 of 315,392 append samples waited in
// store_lock_enter on base (27,243 from jrn_append_as, 25,760 from
// jrn_first_touch_warm's brief take), 81,963 of 255,135 on M1b. Counted here
// (single writer, so every count is exact), an append to a stream not touched
// since the open took the lock four times besides its group commit's leader —
// the first touch's peek, its naming of the packs, the speculation's head read
// and the hold that writes — and walked the cold stacks six times under it
// (the stream's keep alias at its load, the adapter declaration's alias and
// lineage head, the two new docs' and the new entry alias's presence probes);
// an append to a loaded stream took it twice and walked five times under it.
//
// S-B (CX_2037_ONETAKE): the peek reads the store's cold stack with no take,
// and the speculation reads the stream's head from the handle (a loaded
// stream) or from what the first touch decoded (pre), so the stream is loaded
// under the append's one hold; the packs are named under one take when the
// stream's head is read from them. C4 (CX_2037_ULMEMO): what the walks under
// the hold ask — present or absent — is read off the lock on the same stacks
// and kept in the store's cold memo (ColdMemo / LinMemo, dropped with the
// stack at an adopt), so the hold walks no level.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

fn wl1_append(j cx.Node, stream string, i int) string {
	ev := (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('none')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { return '${stream}: none' }
	if is_err_value(r) {
		return '${stream}: ${render_canonical(r)}'
	}
	return ''
}

fn wl1_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn wl1_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

struct Wl1Read {
	takes    f64 // write-lock takes an append, its group commit's leader take apart
	walks_ul f64 // cold walks under the write lock an append
	walks    f64 // cold walks an append
	hold_us  f64 // write-lock hold an append
}

fn (r Wl1Read) str() string {
	return 'takes=${r.takes:.2f} walks=${r.walks:.2f} walks-under-lock=${r.walks_ul:.2f} hold-us=${r.hold_us:.1f}'
}

fn wl1_read(j cx.Node, streams []string, i int) Wl1Read {
	t0 := store_wl_takes() - stdatomic.load_u64(&g_store_wl_gc_takes)
	u0 := cold_walks_under_lock()
	w0 := cold_stack_walks()
	h0 := stdatomic.load_u64(&g_store_wl_hold_us)
	for s in streams {
		e := wl1_append(j, s, i)
		assert e == '', e
	}
	n := f64(streams.len)
	t1 := store_wl_takes() - stdatomic.load_u64(&g_store_wl_gc_takes)
	return Wl1Read{
		takes:    f64(t1 - t0) / n
		walks_ul: f64(cold_walks_under_lock() - u0) / n
		walks:    f64(cold_stack_walks() - w0) / n
		hold_us:  f64(stdatomic.load_u64(&g_store_wl_hold_us) - h0) / n
	}
}

fn wl1_streams(from int) []string {
	return []string{len: 8, init: 'agg-${from + 2 * index}'}
}

// wl1_arm — a store of 400 streams whose heads are in its cold stack after a
// reopen; with the two switches as given, the first touches of eight streams
// and then an append to each again
fn wl1_arm(tag string, onetake bool, ulmemo bool) (Wl1Read, Wl1Read, int) {
	root := os.join_path(os.temp_dir(), 'cx_wl_onetake_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_onetake = if onetake { 1 } else { 2 }
	g_2037_ulmemo = if ulmemo { 1 } else { 2 }
	// P26X's CX_2037_PREANS takes the puts' has-root walk out of the hold:
	// these arms count P7X's own switches' walks, with it off
	g_2037_preans = 2
	// P27X: APPHOLD (step 3) reads the load's and the declared-writer's cold
	// answers before the take — the walks this test's base arm counts under it
	g_2037_apphold = 2
	n := 400
	j := wl1_open(root)
	mut ms0 := wl1_store(j)
	// a store past its checkpoint floor: the streams' heads are in the cold
	// stack's levels when it is opened again, as a loaded store's are
	ms0.refs_floor = 40
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. n {
		assert wl1_append(j, 'agg-${k}', 0) == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := wl1_open(root)
	ms := wl1_store(j2)
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 1, 'the reopened store maps no cold stack: the heads are not where W2 reads them'
	levels := ms.cold.levels.len
	// warm-up: the first touches of other streams
	wl1_read(j2, wl1_streams(101), 1)
	// a first touch of each stream after the reopen (W2's appends: 10 M
	// streams, nearly every append the stream's first since the open) …
	first := wl1_read(j2, wl1_streams(1), 1)
	// … and appends to streams already loaded
	loaded := wl1_read(j2, wl1_streams(1), 2)
	// every stream continued its own chain
	for k in [1, 15, 101] {
		h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		want := if k == 101 { '2' } else { '3' }
		assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == want, 'stream agg-${k}: ${render_canonical(h)}'
	}
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	g_2037_onetake = 0
	g_2037_ulmemo = 0
	g_2037_preans = 0
	g_2037_apphold = 0
	return first, loaded, levels
}

fn test_an_append_takes_the_write_lock_once_and_walks_no_cold_stack_under_it_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	b_first, b_loaded, lv := wl1_arm('off', false, false)
	eprintln('P7X both off (levels ${lv}): first-touch ${b_first} | loaded ${b_loaded}')
	s_first, s_loaded, _ := wl1_arm('onetake', true, false)
	eprintln('P7X ONETAKE on, ULMEMO off: first-touch ${s_first} | loaded ${s_loaded}')
	c_first, c_loaded, _ := wl1_arm('ulmemo', false, true)
	eprintln('P7X ONETAKE off, ULMEMO on: first-touch ${c_first} | loaded ${c_loaded}')
	a_first, a_loaded, _ := wl1_arm('on', true, true)
	eprintln('P7X both on: first-touch ${a_first} | loaded ${a_loaded}')
	// =0 is the base: a first touch takes the lock four times, a loaded
	// stream's append twice, and both walk the stacks under it
	assert b_first.takes >= 3.0 && b_loaded.takes == 2.0, 'base: ${b_first} | ${b_loaded}'
	assert b_first.walks_ul >= 4.0 && b_loaded.walks_ul >= 4.0, 'base: ${b_first} | ${b_loaded}'
	// S-B: one take an append, its group commit's leader apart — a first
	// touch whose head is read from the packs names them under one more
	assert s_loaded.takes == 1.0, 'ONETAKE, a loaded stream: ${s_loaded}'
	assert s_first.takes <= 2.0, 'ONETAKE, a first touch: ${s_first}'
	assert a_loaded.takes == 1.0 && a_first.takes <= 2.0, 'both on: ${a_first} | ${a_loaded}'
	// C4: no cold walk under the lock once warm, with either S-B arm
	assert c_first.walks_ul == 0.0 && c_loaded.walks_ul == 0.0, 'ULMEMO: ${c_first} | ${c_loaded}'
	assert a_first.walks_ul == 0.0 && a_loaded.walks_ul == 0.0, 'both on: ${a_first} | ${a_loaded}'
}
