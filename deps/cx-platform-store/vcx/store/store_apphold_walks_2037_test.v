module store

// cx-private#2037 P27X step 3 (CX_2037_APPHOLD; design-private2037x 09:30 RE-PLAN:
// P27X keeps the speculation take's LOAD and the hold's DECLARED-WRITER check).
// W2's step 1 READ: the load 10.5 us an append, the declared-writer 7.5 — both
// store-state reads that miss on W2 and walk the cold stacks under the lock:
// the load reads the stream's keep alias, the declared-writer the stream's
// adapter declaration alias AND that alias's lineage head, which
// jrn_read_adapter_decl throws away (live_alias_pos). With the switch on, the
// declared-writer reads the alias alone, and both aliases' cold answers are read
// before the take on the stack they belong to (the first touch: the keep alias;
// the speculation: the declaration alias) and only checked under it (ColdMemo:
// an answer stands while its stack is the store's; what the store holds above
// the stack is asked first). Counted: cold walks inside the two steps under the
// lock, first touches after a reopen — 0 on (> 0 off); the answers identical: a
// declared stream still refuses another writer, every stream continues its chain.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os

fn apw_append(j cx.Node, stream string, i int, actor string) string {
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

fn apw_open(root string, opts ?cx.Node) cx.Node {
	mut args := [cx.mk_string('file://${root}'), cx.mk_string('t')]
	if o := opts {
		args << o
	}
	return journal_stdlib_builtin('journal-open', args) or { panic('open') }
}

fn apw_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

struct ApwSide {
	load_walks f64 // cold walks under the lock in the load, a first touch
	decl_walks f64 // … in the declared-writer check
	refusal    string
}

// apw_side — 400 streams (agg-3 declared with writer did:key:adapter), past the
// checkpoint floor so their heads and aliases are in the cold stacks after a
// reopen; then the first touches of 16 streams, counted
fn apw_side(on bool) ApwSide {
	root := os.join_path(os.temp_dir(), 'cx_apphold_walks_${on}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_onetake = 2
	g_2037_ulmemo = 2
	g_2037_apphold = if on { 1 } else { 2 }
	n := 400
	j := apw_open(root, live_adapter_jopts('agg-3', ':complete-ordered', 'did:key:adapter'))
	mut ms0 := apw_store(j)
	ms0.refs_floor = 40
	ms0.obj_pack.set_active_seal(64)
	for k in 0 .. n {
		actor := if k == 3 { 'did:key:adapter' } else { 'did:key:w' }
		assert apw_append(j, 'agg-${k}', 0, actor) == ''
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	j2 := apw_open(root, none)
	ms := apw_store(j2)
	assert ms.cold != unsafe { nil } && ms.cold.levels.len >= 1, 'the reopened store maps no cold stack'
	// warm-up: other streams' first touches
	for k in 200 .. 216 {
		assert apw_append(j2, 'agg-${k}', 1, 'did:key:w') == ''
	}
	ap_reset()
	streams := []int{len: 16, init: 11 + 7 * index}
	for k in streams {
		assert apw_append(j2, 'agg-${k}', 1, 'did:key:w') == ''
	}
	out := ApwSide{
		load_walks: f64(ap_step_walks(1)) / f64(streams.len)
		decl_walks: f64(ap_step_walks(2)) / f64(streams.len)
		// the declared stream's first touch: another writer refused, as ever
		refusal: apw_append(j2, 'agg-3', 1, 'did:key:w')
	}
	assert apw_append(j2, 'agg-3', 1, 'did:key:adapter') == '', 'the declared writer appends'
	for k in [11, 18, 200] {
		h := journal_stdlib_builtin('journal-head', [j2, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		assert h.is_element() && jrn_entry_attr(h.element(), 'seq') == '2', 'stream agg-${k} (switch ${on}): ${render_canonical(h)}'
	}
	journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	g_2037_onetake = 0
	g_2037_ulmemo = 0
	g_2037_apphold = 0
	return out
}

fn test_apphold_load_and_declared_writer_walk_no_cold_stack_under_the_lock_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	off := apw_side(false)
	on := apw_side(true)
	println('APHOLD walks off: load ${off.load_walks:.2f} decl ${off.decl_walks:.2f} a first touch | on: load ${on.load_walks:.2f} decl ${on.decl_walks:.2f}')
	assert off.refusal.contains('E_LIVE_EXCLUSIVE_WRITER'), 'off: the declared stream took another writer: ${off.refusal}'
	assert on.refusal == off.refusal, 'the declared-writer answer differs on/off: ${on.refusal} | ${off.refusal}'
	assert off.load_walks > 0.0 && off.decl_walks > 0.0, 'off: the two steps walk no cold stack (the count reads nothing): ${off}'
	assert on.load_walks == 0.0, 'switch on: the load walks ${on.load_walks:.2f} cold levels under the lock a first touch'
	assert on.decl_walks == 0.0, 'switch on: the declared-writer check walks ${on.decl_walks:.2f} under the lock a first touch'
}
