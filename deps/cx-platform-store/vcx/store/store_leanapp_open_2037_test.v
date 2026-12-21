module store

// cx-private#2037 P22X step 3 (switch CX_2037_LEANAPP): the open set out of the collector's
// count. W2's open marks 14 MB and holds it (pp2037-p22xa's open READ on the 10 M kit,
// 12-05); 4.4 MB of it are the active log's refs and lineage records the open replays and
// keeps as strings until a seal or a checkpoint persists them. With the switch on they are
// kept in malloc'd arenas: a reopen of the same log leaves the collector's live bytes lower
// by most of their size, and the arenas hold them.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn lop_append(j cx.Node, stream string, i int) {
	ev := (cx.parse('[put i="${i}" who="agg"]') or { panic('parse') }).elements[0]
	at := cx.mk_map([
		cx.mk_entry('actor', cx.mk_string('did:key:w')),
		cx.mk_entry('authority', cx.mk_string('test:suite')),
		cx.mk_entry('stream', cx.mk_string(stream)),
		cx.mk_entry('durability', cx.mk_string('full')),
	])
	r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
}

fn lop_open(root string) cx.Node {
	return journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t')]) or { panic('open') }
}

fn lop_store(j cx.Node) &MemStore {
	id := jrn_handle_of(j) or { panic('handle') }
	jj := journal_lookup(id) or { panic('journal') }
	return store_lookup(jj.store_id) or { panic('store') }
}

// lop_reopen — the live bytes a reopen of `root` adds (printed only: a closed store's
// memory lingers, so the two readings of one process are not comparable), the bytes of the
// records its active log keeps, and the bytes of records the arenas keep after it
fn lop_reopen(root string) (i64, int, u64) {
	gc_collect()
	gc_collect()
	base := i64(gc_heap_usage().total_bytes)
	j := lop_open(root)
	mut ms := lop_store(j)
	store_lock_enter(mut ms)
	refs, _, _ := ms.obj_pack.active_refs_state()
	lin, _, _ := ms.obj_pack.active_lin_state()
	store_lock_exit(mut ms)
	rec := refs.len + lin.len
	held := cxstore.rec_arena_kept()
	gc_collect()
	gc_collect()
	live := i64(gc_heap_usage().total_bytes) - base
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	return live, rec, held
}

fn test_the_active_log_s_records_are_kept_outside_the_collector_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	$if !vgc ? {
		eprintln('store_leanapp_open_2037_test: no vgc collector (-gc e): live bytes are not read; skipped')
		return
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_o_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		os.rmdir_all(root + '_off') or {}
		os.rmdir_all(root + '_on') or {}
		cxstore.rec_arena_set(0)
	}
	j := lop_open(root)
	mut ms := lop_store(j)
	ms.obj_pack.set_active_seal(1 << 30)
	ms.refs_floor = 1 << 30
	for k in 0 .. 3000 {
		lop_append(j, 'agg-${k % 300}', k)
	}
	// the root as a kill leaves it: the active log holds every record, none persisted
	store_ckpt_sweep_wait(ms) // cx-private#2037 P32X: an adopt's file sweep runs on its own thread
	os.cp_all(root, root + '_off', true) or { panic('copy') }
	os.cp_all(root, root + '_on', true) or { panic('copy') }
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	cxstore.rec_arena_set(-1)
	live_off, rec_off, _ := lop_reopen(root + '_off')
	cxstore.rec_arena_set(1)
	live_on, rec_on, held_on := lop_reopen(root + '_on')
	println('P22X open: records kept ${rec_off} B (on ${rec_on} B); records in the arenas ${held_on} B (arena memory ${cxstore.rec_arena_bytes()} B before its close); live added by the reopen off ${live_off} B, on ${live_on} B (not comparable)')
	assert rec_off > 1_000_000, 'the active log keeps ${rec_off} B of records: too few for the test'
	assert rec_on == rec_off, 'the reopen with the switch keeps ${rec_on} B of records, without ${rec_off} B'
	// the records the reopen keeps are in the arenas, not in the collector's heap: what the
	// collector still holds of them is at most 1 %
	in_gc := i64(rec_on) - i64(held_on)
	assert in_gc <= i64(rec_on) / 100, '${in_gc} B of the ${rec_on} B of kept records are in the collector (arenas keep ${held_on} B)'
}

// the guard: a record whose log was sealed, or whose refs a checkpoint persisted, is read
// from the store afterwards — from the manifest and the packs, never from a freed arena.
// Five rounds, the collector forced between, each round's heads read back after a seal,
// after a checkpoint + seal, and after a reopen.
fn lop_heads(j cx.Node, n int) []string {
	mut out := []string{}
	for k in 0 .. n {
		h := journal_stdlib_builtin('journal-head', [j, cx.mk_string('agg-${k}')]) or {
			panic('head')
		}
		out << render_canonical(h)
	}
	return out
}

fn test_records_read_after_their_seal_or_checkpoint_come_from_the_store_2037() {
	// the classic journal form (documents, aliases, refs) is this case's subject:
	// it runs with the run lane off, the form CX_JRN_RUN=0 keeps (store#151 P10,
	// RULED: JRNRUN-1); the lane's own cases are journal_run_*_151_test.v
	jrn_was_lane := g_jrn_run_lane
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = jrn_was_lane
	}
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_g_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
		cxstore.rec_arena_set(0)
	}
	cxstore.rec_arena_set(1)
	n := 40
	mut j := lop_open(root)
	for round in 0 .. 5 {
		mut ms := lop_store(j)
		for k in 0 .. n {
			lop_append(j, 'agg-${k}', round * n + k)
		}
		want := lop_heads(j, n)
		assert cxstore.rec_arena_bytes() > 0, 'round ${round}: no record kept in an arena'
		store_lock_enter(mut ms)
		store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
		store_lock_exit(mut ms)
		gc_collect()
		assert lop_heads(j, n) == want, 'round ${round}: the heads after the seal differ'
		for k in 0 .. n {
			lop_append(j, 'agg-${k}', 1000 + round * n + k)
		}
		want2 := lop_heads(j, n)
		store_lock_enter(mut ms)
		store_cxpack_checkpoint(mut ms) or { panic('checkpoint: ${err.msg()}') }
		store_cxpack_seal_log(mut ms) or { panic('seal: ${err.msg()}') }
		store_lock_exit(mut ms)
		gc_collect()
		assert lop_heads(j, n) == want2, 'round ${round}: the heads after the checkpoint differ'
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
		gc_collect()
		j = lop_open(root)
		assert lop_heads(j, n) == want2, 'round ${round}: the heads after the reopen differ'
	}
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
}
