module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os

// store_compact_seal_bound_test.v — cx-private#2059, found by cx-private#2033's 10 M row
// (box-p-p2m2a, 11-17): each read-back client of the ownership move (a
// read-only journal open of a daemon's store, then 100 k-entry slices) grew
// to 18-20 GB, the cell to 26 GB. The daemon's lineage had sealed at its refs
// checkpoints (segments on disk), but the sidecar held every act since the
// first one, flat, with no seal record: the open installs every act it reads
// from the sidecar (StoreAdvance + a head per stream, ~2 KB of a journal
// entry's three acts), so a reopen's memory grew with the chain. The flat
// sidecar is the compaction's (store_lineage_compact): it folded the sealed
// prefix back in (store_adv_all) and wrote the whole retained story with
// store_lineage_write_full, which writes no `G` / `C` records — a compaction
// after a seal un-sealed the lineage for every later open (and held every
// sealed act in memory while it ran). A churned alias (the group's request
// ids, a stream's head) is what fires a compaction on a journal store.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

fn csb_journal(root string, opts []cx.MapEntry) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t'), cx.mk_map(opts)]) or { panic('journal-open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn csb_store_of(j cx.Node) &MemStore {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return store_lookup(jj.store_id) or { panic('no store for the journal') }
}

fn csb_append(w cx.Node, from int, to int) {
	attr := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('a')), cx.mk_entry('stream', cx.mk_string('agg'))])
	for i in from .. to + 1 {
		e := cx.mk_element(cx.Element{
			name:  'like'
			attrs: [cx.Attribute{
				name:  'i'
				value: cx.sv_of('w${i}')
			}]
		})
		r := journal_stdlib_builtin('journal-append', [w, e, attr]) or { panic('append ${i}') }
		assert !is_err_value(r), render_canonical(r)
	}
}

// csb_reopen answers a read-only reopen's resident lineage: the acts it
// installed in memory, and whether it booted from a sealed lineage.
fn csb_reopen(root string) (int, bool) {
	j := csb_journal(root, [cx.mk_entry('create', cx.mk_string('false')),
		cx.mk_entry('read-only', cx.mk_string('true'))])
	s := journal_stdlib_builtin('journal-slice', [j, cx.mk_int(1), cx.mk_int(100),
		cx.mk_string('agg')]) or { panic('slice') }
	assert !is_err_value(s), render_canonical(s)
	ms := csb_store_of(j)
	n := ms.advances.len
	sealed := ms.lin_cold != unsafe { nil }
	journal_stdlib_builtin('journal-close', [j]) or {}
	return n, sealed
}

fn test_a_compaction_after_a_seal_keeps_the_reopen_bounded() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_compact_seal_bound_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 600
	// an n-entry journal whose refs checkpoints (floor 6) seal its lineage
	w := csb_journal(root, [cx.mk_entry('durability', cx.mk_string('none'))])
	mut ms := csb_store_of(w)
	ms.refs_floor = 6
	csb_append(w, 1, n)
	jj, _, _ := jrn_get_open(w)
	sid := jj.store_id
	assert ms.lin_cold != unsafe { nil }, 'the lineage sealed at its refs checkpoints'
	// churn one alias between two seals (a stream's head, a group's request
	// ids), then the compaction its act log's redundancy fires
	// (store_lineage_record: records > 2 x live + 64; driven directly here,
	// the store's seal cadence decides when a churn reaches it)
	t1 := jrn_store_get_alias(sid, jrn_entry_alias_s('t', 'agg', 1)) or { panic('alias 1') }
	t2 := jrn_store_get_alias(sid, jrn_entry_alias_s('t', 'agg', 2)) or { panic('alias 2') }
	for k in 0 .. 40 {
		r := store_stdlib_builtin('store-set-alias', [jrn_store_handle(sid), cx.mk_string('churn/x'),
			cx.mk_string(if k % 2 == 0 { t1 } else { t2 })]) or { panic('set-alias ${k}') }
		assert !is_err_value(r), render_canonical(r)
	}
	assert ms.lin_cold != unsafe { nil }, 'still sealed before the compaction'
	store_lock_enter(mut ms)
	store_lineage_compact(mut ms)
	store_lock_exit(mut ms)
	side := os.read_file(os.join_path(root, store_lineage_name)) or { '' }
	assert side.contains('\nC\t'), 'the compaction left a flat sidecar: no seal record, ${side.count('\nV\t')} act lines for ${n} entries (the sealed prefix written back whole)'
	journal_stdlib_builtin('journal-close', [w]) or {}
	acts, sealed := csb_reopen(root)
	assert sealed, 'a reopen after the compaction booted from a flat sidecar: the compaction un-sealed the lineage'
	assert acts < n, 'a read-only reopen of a ${n}-entry journal installed ${acts} lineage acts in memory (bounded by the tail since the seal, not the chain)'
}

// A replication group's own aliases (cx-group/: each voter's applied index,
// a request id and an hlc per append) are off the lineage — store_feed_append
// records no act for them — but they are hot aliases of the store until its
// next checkpoint. The sealed open's delta check asked every hot alias for
// an act (store_lineage_delta_matches), so every reopen of a daemon's store
// refused its sealed lineage and reseeded: an act per entity of the whole
// chain built in memory (a read-only open of a 100 k-entry daemon store at
// 215-270 MB; a writable one rewrote the sidecar flat, 48 MB).
fn test_a_sealed_reopen_with_group_aliases_stays_sealed() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_compact_seal_grp_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 600
	w := csb_journal(root, [cx.mk_entry('durability', cx.mk_string('none'))])
	mut ms := csb_store_of(w)
	ms.refs_floor = 6
	csb_append(w, 1, n)
	jj, _, _ := jrn_get_open(w)
	sid := jj.store_id
	assert ms.lin_cold != unsafe { nil }, 'the lineage sealed at its refs checkpoints'
	t1 := jrn_store_get_alias(sid, jrn_entry_alias_s('t', 'agg', 1)) or { panic('alias 1') }
	// the group's bookkeeping after the last seal: hot aliases with no act
	ms.refs_floor = 1 << 30
	for k in 0 .. 5 {
		r := store_stdlib_builtin('store-set-alias', [jrn_store_handle(sid), cx.mk_string('${grp_local_alias_prefix}hlcs/g1/agg/${k}'),
			cx.mk_string(t1)]) or { panic('set-alias ${k}') }
		assert !is_err_value(r), render_canonical(r)
	}
	// the store as a killed daemon leaves it (no close, no checkpoint), once
	// its background checkpoint and seal jobs have landed (a copy beside one
	// races its temp files)
	store_lock_enter(mut ms)
	store_ckpt_join(mut ms)
	store_seal_join(mut ms) or {}
	store_lock_exit(mut ms)
	kill := root + '-killed'
	os.rmdir_all(kill) or {}
	defer {
		os.rmdir_all(kill) or {}
	}
	store_ckpt_sweep_wait(ms) // cx-private#2037 P32X: an adopt's file sweep runs on its own thread
	os.cp_all(root, kill, true) or { panic(err) }
	os.rm(os.join_path(kill, '.cxstore-lock')) or {}
	journal_stdlib_builtin('journal-close', [w]) or {}
	acts, sealed := csb_reopen(kill)
	assert sealed, 'a reopen of a sealed store holding the group\'s own aliases refused its sealed lineage (reseeded from the whole store)'
	assert acts < n, 'a read-only reopen of a ${n}-entry journal installed ${acts} lineage acts in memory'
}

// The laned twin (store#151 P10, RULED: JRNRUN-1; NOTE design-store151c
// 15:29): bounded compaction is a guarantee the DEFAULT path keeps. With the
// run lane on, an n-entry journal's entries are run records sealed into run
// objects past their bound; a churned alias and the compaction it fires keep a
// read-only reopen bounded: it answers the slice, installs fewer lineage acts
// than entries, and the log keeps fewer run records than entries (the sealed
// ones live in run objects).
fn test_a_compaction_after_a_run_seal_keeps_the_reopen_bounded_laned_151() {
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = true
	g_jrun_seal_bytes = 6 * 1024
	defer {
		g_jrn_run_lane = jrn_was_lane
		g_jrun_seal_bytes = 0
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_compact_seal_lane_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	n := 600
	w := csb_journal(root, [cx.mk_entry('durability', cx.mk_string('none'))])
	mut ms := csb_store_of(w)
	ms.refs_floor = 6
	g_jrun_seals = 0
	g_jrun_bg_seals = 0
	csb_append(w, 1, n)
	jj, _, _ := jrn_get_open(w)
	sid := jj.store_id
	assert g_jrun_seals + g_jrun_bg_seals > 0, 'the log\'s run records sealed into run objects past their bound'
	assert ms.obj_pack.run_count() < n, 'the log holds ${ms.obj_pack.run_count()} run records for ${n} laned entries (sealed runs leave the log)'
	// two documents of the store for the churned alias to name in turn
	mut tg := []string{}
	for k in 0 .. 2 {
		d := (cx.parse('[churn k="${k}"]') or { panic('parse') }).elements[0]
		tg << jrn_store_put_doc(sid, d) or { panic('put ${k}') }
	}
	for k in 0 .. 40 {
		r := store_stdlib_builtin('store-set-alias', [jrn_store_handle(sid), cx.mk_string('churn/x'),
			cx.mk_string(tg[k % 2])]) or { panic('set-alias ${k}') }
		assert !is_err_value(r), render_canonical(r)
	}
	store_lock_enter(mut ms)
	store_lineage_compact(mut ms)
	store_lock_exit(mut ms)
	journal_stdlib_builtin('journal-close', [w]) or {}
	acts, _ := csb_reopen(root)
	assert acts < n, 'a read-only reopen of a ${n}-entry laned journal installed ${acts} lineage acts in memory (bounded by the tail since the seal, not the chain)'
}
