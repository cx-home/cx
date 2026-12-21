module store

// cx-private#2037 P27X step 4 (CX_2037_APPHOLD; design-private2037x 09:51 GO).
// Step 3's W2 read left the speculation take's LOAD at 7.20 us an append (bar
// <= 2.73): what stays under the take is the load's state work — the head
// entry's parse, the StreamState, the handle's named / head_seen entries —
// because the load's own 'parse with the lock let go' runs inside the
// speculation take around it (store_lock_enter is reentrant). With the switch
// on, the take only answers the load's reads (the head alias, its doc's text
// when the first touch did not decode it, the keep alias) and the state is
// built after the take lets the lock go. Counted on first touches after a
// reopen: states built under the lock (> 0 off, 0 on) and the load's time under
// the take (<= 2.7 us a first touch on). And the answer is the same: a sibling
// handle's append to the stream between the take's answer and the build (off:
// before the take) leaves the same chain — the hold's refresh moves the head
// the build installed (re-check counted on).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic

struct ApLSide {
	states_ul f64 // states built under the store lock, a first touch
	load_us   f64 // the speculation take's load step (sp-load), a first touch
	state_us  f64 // … of it, the state's build (ap_sub load-state) under the take
	gap_seq   string
	gap_same  bool // both handles answer the same head after the gap append
	gap_ok    bool // the stream's chain verifies on the outer handle
	moved     u64
}

fn apl_append(j cx.Node, stream string, i int, actor string) string {
	ev := (cx.parse('[put i="${i}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string(actor)),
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

fn apl_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open')
	}
}

fn apl_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

fn apl_head(j cx.Node, stream string) cx.Element {
	h := journal_stdlib_builtin('journal-head', [j, cx.mk_string(stream)]) or { panic('head') }
	assert h.is_element(), '${stream}: ${render_canonical(h)}'
	return *h.element()
}

fn apl_side(on bool) ApLSide {
	root := os.join_path(os.temp_dir(), 'cx_apphold_load_${on}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_onetake = 2
	g_2037_ulmemo = 2
	g_2037_apphold = if on { 1 } else { 2 }
	n := 400
	j := apl_open(root)
	mut ms0 := apl_store(j)
	ms0.refs_floor = 40
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. n {
		assert apl_append(j, 'agg-${k}', 0, 'did:key:w') == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := apl_open(root)
	ms := apl_store(j2)
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 1, 'the reopened store maps no cold stack'
	for k in 200 .. 216 {
		assert apl_append(j2, 'agg-${k}', 1, 'did:key:w') == ''
	}
	streams := []int{len: 48, init: 3 + 4 * index}
	was := g_wl_stat
	g_wl_stat = true
	ap_reset()
	for k in streams {
		assert apl_append(j2, 'agg-${k}', 1, 'did:key:w') == ''
	}
	g_wl_stat = was
	states_ul := f64(stdatomic.load_u64(&g_ap_ul_states)) / f64(streams.len)
	load_us := f64(ap_step_ns(7)) / 1000.0 / f64(streams.len)
	state_us := f64(stdatomic.load_u64(&g_ap_sub_ns[3])) / 1000.0 / f64(streams.len)
	mut subs := []string{}
	for i in 0 .. 4 {
		subs << '${ap_sub_names[i]}=${f64(stdatomic.load_u64(&g_ap_sub_ns[i])) / 1000.0 / f64(streams.len):.2f}'
	}
	println('APHOLD load ${on}: ${subs.join(' ')} load-walks ${ap_step_walks(1)} pre-heads ${stdatomic.load_u64(&g_jrn_pre_heads)} sp-take ${f64(ap_take_read(2).hold_ns) / 1000.0 / f64(streams.len):.2f}')
	// the gap: a sibling handle appends to agg-301 between the outer first
	// touch's answer and its build
	j3 := apl_open(root)
	ap_reset()
	g_ap_gap = ApGapHook{
		stream: 'agg-301'
		f:      fn [j3] () {
			assert apl_append(j3, 'agg-301', 7, 'did:key:w') == '', 'the sibling append'
		}
	}
	assert apl_append(j2, 'agg-301', 1, 'did:key:w') == ''
	assert g_ap_gap.stream == '', 'the gap hook did not run'
	moved := stdatomic.load_u64(&g_ap_load_moved)
	h2 := apl_head(j2, 'agg-301')
	h3 := apl_head(j3, 'agg-301')
	v := journal_stdlib_builtin('journal-verify', [j2, cx.mk_map([
		cx.mk_entry('stream', cx.mk_string('agg-301')),
	])]) or { panic('verify') }
	out := ApLSide{
		states_ul: states_ul
		load_us:   load_us
		state_us:  state_us
		gap_seq:   jrn_entry_attr(h2, 'seq')
		gap_same:  jrn_entry_attr(h2, 'hash') == jrn_entry_attr(h3, 'hash')
		gap_ok:    !is_err_value(v) && render_canonical(v).contains('valid')
			&& !render_canonical(v).contains('valid="false"') && !render_canonical(v).contains('valid=false')
		moved:     moved
	}
	journal_stdlib_builtin('journal-close', [j3]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	g_2037_onetake = 0
	g_2037_ulmemo = 0
	g_2037_apphold = 0
	return out
}

fn test_apphold_load_builds_its_state_with_the_lock_let_go_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	// cx-platform-store#198: three rounds, off and on in turn, every assert below on each round;
	// the timing compares each side's least load a first touch. The load is a mean of 48
	// first touches of a few us each, and one stall of the thread inside one take (beside the
	// test-v pool on box-p: on 24.96 us, its keep-meta read 23.89 us, against off 4.09) read
	// as the switch holding the take longer
	mut off_min := f64(-1)
	mut on_min := f64(-1)
	for round in 0 .. 3 {
		off, on := apl_round(round)
		if off_min < 0 || off.load_us < off_min {
			off_min = off.load_us
		}
		if on_min < 0 || on.load_us < on_min {
			on_min = on.load_us
		}
	}
	assert on_min < off_min, 'switch on: the load holds the take ${on_min:.2f} us a first touch (least of 3 rounds), off ${off_min:.2f}'
}

// apl_round — one off / on pair and every assert on it but the load's timing (the caller
// compares the rounds' least)
fn apl_round(round int) (ApLSide, ApLSide) {
	off := apl_side(false)
	on := apl_side(true)
	print('round ${round} ')
	println('APHOLD load off: states under the lock ${off.states_ul:.2f} load ${off.load_us:.2f} us a first touch, gap seq ${off.gap_seq} same ${off.gap_same} ok ${off.gap_ok} moved ${off.moved} | on: states ${on.states_ul:.2f} load ${on.load_us:.2f} us, gap seq ${on.gap_seq} same ${on.gap_same} ok ${on.gap_ok} moved ${on.moved}')
	assert off.states_ul > 0.0, 'off: no state built under the lock (the count reads nothing): ${off}'
	assert off.gap_seq == '3' && off.gap_same && off.gap_ok, 'off: the gap append left ${off}'
	assert on.gap_seq == off.gap_seq && on.gap_same && on.gap_ok, 'on: the gap append left a chain unlike off: ${on} | ${off}'
	assert on.moved == 1, 'on: the hold did not re-check the head the build installed from the take answer (moved ${on.moved})'
	assert on.states_ul == 0.0, 'switch on: ${on.states_ul:.2f} states built under the lock a first touch'
	// the timing: the state's build leaves the take (W2 step 3: 2.6-2.8 us an
	// append); what stays under it is the load's reads (the head alias, the doc
	// text on a first touch that did not decode it, the keep alias) — on this
	// harness ~11 us a first touch, so the design's 2.7 us is read on W2
	assert off.state_us > 0.5, 'off: the state build reads ${off.state_us:.2f} us under the take'
	assert on.state_us == 0.0, 'switch on: the state build holds the take ${on.state_us:.2f} us a first touch'
	return off, on
}
