module store

// cx-platform-store#190: an append to a stream not touched since the open, with
// the run lane off (the classic journal form) and CX_2037_ONETAKE on, takes the
// store's write lock at most twice besides its group commit's leader (P7X S-B:
// the packs named under one take, the append's one hold). The run lane's
// speculation call site (#151 P3b, de340a15) evaluated jrn_keeps_newest — a
// take of the lock to read the stream's kind on a first touch — before it
// asked whether the lane is on at all, so a first touch took it three times.
// Read at 400 / 1,600 / 6,400 streams (RULING QUAL-1): the count is a property of the
// append, not of the store's size.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

fn ft190_append(j cx.Node, stream string, i int) string {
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

fn ft190_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn ft190_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{
		name: 'x'
	}) }
}

fn ft190_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn ft190_bg_wait(j cx.Node) {
	sfilt_bg_wait()
	jrun_seal_bg_wait(ft190_store(j))
}

fn ft190_takes() u64 {
	return store_wl_takes() - stdatomic.load_u64(&g_store_wl_gc_takes)
}

// ft190_first_touch_takes — a store of n streams reopened; the write-lock takes
// of one first-touch append, averaged over eight streams, and of a loaded one
fn ft190_first_touch_takes(n int) (f64, f64) {
	root := os.join_path(os.temp_dir(), 'cx_wl_ft190_${n}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := ft190_open(root)
	mut ms0 := ft190_store(j)
	ms0.refs_floor = 40
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. n {
		assert ft190_append(j, 'agg-${k}', 0) == ''
	}
	ft190_close(j)
	j2 := ft190_open(root)
	// warm-up: other streams' first touches
	for k in 0 .. 8 {
		assert ft190_append(j2, 'agg-${n - 1 - 2 * k}', 1) == ''
	}
	// the open's background work (the stack filter's build, a background seal)
	// adopts under the write lock from its own thread, and the counter is the
	// process's: it is let finish before the appends are counted
	ft190_bg_wait(j2)
	t0 := ft190_takes()
	for k in 0 .. 8 {
		assert ft190_append(j2, 'agg-${2 * k}', 1) == ''
	}
	t1 := ft190_takes()
	ft190_bg_wait(j2)
	t1b := ft190_takes()
	for k in 0 .. 8 {
		assert ft190_append(j2, 'agg-${2 * k}', 2) == ''
	}
	t2 := ft190_takes()
	ft190_close(j2)
	return f64(t1 - t0) / 8.0, f64(t2 - t1b) / 8.0
}

fn test_a_first_touch_with_the_lane_off_takes_the_write_lock_at_most_twice_190() {
	was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	g_2037_onetake = 1
	g_2037_ulmemo = 2
	g_2037_preans = 2
	g_2037_apphold = 2
	defer {
		g_jrn_run_lane = was_lane
		g_2037_onetake = 0
		g_2037_ulmemo = 0
		g_2037_preans = 0
		g_2037_apphold = 0
	}
	caps_set_all()
	mut fails := []string{}
	mut rows := []string{}
	for n in [400, 1600, 6400] {
		first, loaded := ft190_first_touch_takes(n)
		rows << '${n} streams: first-touch takes=${first:.2f} loaded takes=${loaded:.2f}'
		if first > 2.0 {
			fails << '${n} streams: a first touch takes the write lock ${first:.2f} times (at most 2)'
		}
		if loaded != 1.0 {
			fails << '${n} streams: a loaded append takes it ${loaded:.2f} times (1)'
		}
	}
	println('FT-190 ONETAKE on, lane off: ${rows.join('; ')}')
	assert fails.len == 0, 'cx-platform-store#190: ${fails.join('; ')}'
}
