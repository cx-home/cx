module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import strings

// store_cklean_2037_test.v — cx-private#2037 P23X (CX_2037_CKLEAN, pp2037-p23xa): the
// allocation burst of one refs checkpoint on W1's shape (one writer appending 1 KB
// events at durability full to one stream of a fresh journal, CX_2037_W1LEAN=1 as
// the kept lean floor). The census (store_cklean_2037.v) charges every byte of
// collected memory a checkpoint allocates to its phase, on the thread that ran it.

const ckl_appends = 2400

fn ckl_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t2037')]) or { panic('open') }
}

fn ckl_append(j cx.Node, i int, pad string) {
	ev := (cx.parse('[put k="${i}" v="${pad}"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('w1')),
		cx.mk_entry('authority', cx.mk_string('bench')),
		cx.mk_entry('stream', cx.mk_string('w1')),
		cx.mk_entry('durability', cx.mk_string('full')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append ${i}') }
	assert !is_err_value(r), 'append ${i}: ${render_canonical(r)}'
}

fn ckl_close(j cx.Node) {
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}

// ckl_run — appends n events; answers the census's deltas and the line it prints
fn ckl_run(tag string, n int) ([]u64, u64, u64, u64, string) {
	root := os.join_path(os.temp_dir(), 'cx_cklean_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	pad := strings.repeat(`x`, 1000)
	j := ckl_open(root)
	b0 := store_ck_snapshot()
	jobs0 := store_ck_jobs
	fulls0 := store_ck_fulls
	syncs0 := store_ck_syncs
	store_ck_reset_max()
	a0 := gc_total_allocated()
	for i in 1 .. n + 1 {
		ckl_append(j, i, pad)
	}
	ckl_close(j)
	a1 := gc_total_allocated()
	b1 := store_ck_snapshot()
	mut d := []u64{len: ck_phases}
	mut tot := u64(0)
	mut parts := []string{}
	for i in 0 .. ck_phases {
		d[i] = b1[i] - b0[i]
		tot += d[i]
		parts << '${ck_name(i)}=${d[i] / 1024}'
	}
	jobs := store_ck_jobs - jobs0
	fulls := store_ck_fulls - fulls0
	syncs := store_ck_syncs - syncs0
	nck := jobs + syncs
	per := if nck > 0 { tot / nck } else { u64(0) }
	mut mx := []string{}
	for i in 0 .. ck_phases {
		mx << '${ck_name(i)}=${store_ck_max_by[i] / 1024}'
	}
	line := 'store_cklean_2037_test ${tag}: ${n} appends, checkpoints ${nck} (jobs ${jobs}, fulls ${fulls}, sync ${syncs}); allocated by checkpoints ${tot / 1024} KB of the run ${(a1 - a0) / 1024} KB; per checkpoint mean ${per / 1024} KB, max ${store_ck_max / 1024} KB (top phase ${ck_name(store_ck_max_phase)} ${store_ck_max_pb / 1024} KB), max of a full ${store_ck_max_full / 1024} KB; by phase KB: ${parts.join(' ')}; the most of one checkpoint by phase KB: ${mx.join(' ')}'
	return d, nck, store_ck_max, fulls, line
}

// the bar of P23X step 2: the full rebase's phase of one checkpoint
const ckl_full_cap = u64(1024 * 1024)

// step 1's read: every phase of the checkpoints of a W1 run, switch off
fn test_one_checkpoint_allocation_by_phase_on_w1_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	old := w1lean_set(true)
	oc := cklean_set(false)
	defer {
		w1lean_set(old)
		cklean_set(oc)
	}
	_, nck, _, _, line := ckl_run('w1-off', ckl_appends)
	eprintln(line)
	assert nck >= 2, 'the run checkpointed: ${line}'
}

// step 2 (counted): with CX_2037_CKLEAN=1 no full rebase of a W1 run allocates
// more than ckl_full_cap (off: 4.6 MB at 2,400 appends, growing with the live refs)
fn test_a_full_rebase_allocates_under_a_megabyte_with_cklean_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !vgc ? {
		eprintln('store_cklean_2037_test: gc_thread_allocated is a census only under vgc; skipped')
		return
	}
	caps_set_all()
	old := w1lean_set(true)
	oc := cklean_set(true)
	defer {
		w1lean_set(old)
		cklean_set(oc)
	}
	_, nck, _, fulls, line := ckl_run('w1-on', ckl_appends)
	eprintln(line)
	assert nck >= 2 && fulls >= 2, 'the run took full rebases: ${line}'
	assert store_ck_max_by[ck_work_full] <= ckl_full_cap, 'a full rebase allocated ${store_ck_max_by[ck_work_full]} B (cap ${ckl_full_cap}): ${line}'
}

// the slice's number (P23X, design-private2037u 02:29 ET 12-05): with
// CX_2037_CKLEAN=1 no one checkpoint of a W1 run allocates over ckl_one_cap —
// the freeze and the adoption under the lock included (off: 9.6 MB at most)
const ckl_one_cap = u64(1024 * 1024)

fn test_one_checkpoint_allocates_under_a_megabyte_with_cklean_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !vgc ? {
		eprintln('store_cklean_2037_test: gc_thread_allocated is a census only under vgc; skipped')
		return
	}
	caps_set_all()
	old := w1lean_set(true)
	oc := cklean_set(true)
	defer {
		w1lean_set(old)
		cklean_set(oc)
	}
	_, nck, _, _, line := ckl_run('w1-one', ckl_appends)
	eprintln(line)
	assert nck >= 2, 'the run checkpointed: ${line}'
	assert store_ck_max <= ckl_one_cap, 'one checkpoint allocated ${store_ck_max} B (cap ${ckl_one_cap}): ${line}'
}

// step 2: the folded base is today's rebase image byte for byte (every fold of a
// W1 run compared, CX_2037_CKLEAN_VERIFY=1), and the journal reads back whole
fn test_the_folded_base_is_the_rebase_image_byte_for_byte_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	old := w1lean_set(true)
	oc := cklean_set(true)
	os.setenv('CX_2037_CKLEAN_VERIFY', '1', true)
	defer {
		w1lean_set(old)
		cklean_set(oc)
		os.unsetenv('CX_2037_CKLEAN_VERIFY')
	}
	v0 := store_ck_verify_n
	b0 := store_ck_verify_bad
	root := os.join_path(os.temp_dir(), 'cx_cklean_v_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	pad := strings.repeat(`y`, 300)
	n := 1800
	j := ckl_open(root)
	for i in 1 .. n + 1 {
		ckl_append(j, i, pad)
	}
	ckl_close(j)
	nv := store_ck_verify_n - v0
	bad := store_ck_verify_bad - b0
	eprintln('store_cklean_2037_test verify: ${n} appends, ${nv} folds compared, ${bad} differed')
	assert nv >= 2, 'the run folded: ${nv}'
	assert bad == 0, '${bad} of ${nv} folded bases differ from the rebase image'
	j2 := ckl_open(root)
	h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('w1')]) or { panic('head') }
	assert h.is_element(), 'head of w1: ${render_canonical(h)}'
	assert jrn_entry_attr(h.element(), 'seq') == '${n}', 'head of w1 after ${n} appends and a reopen: ${render_canonical(h)}'
	ckl_close(j2)
}
