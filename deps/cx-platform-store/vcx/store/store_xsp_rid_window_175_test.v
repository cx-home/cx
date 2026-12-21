module store

import code { caps_set_all, is_err_value, render_canonical, ring2_registry_seal }
import cx
import os
import sync.stdatomic
import time

// https://github.com/cx-home/cx-platform-store/issues/175, JUDGED 02:15 (3): the served
// append-all's request-id window is one alias a recorded id (sxj_rid_key: 131,072 slots a
// journal tenant, kept for the store's life). X175-WINDOW reads, on a file:// store whose
// journal took N served pages, against the same store with no id recorded (the base): the
// store's open, its bytes on disk, a cold lookup of an alias (the journal head; and a recorded
// id's slot) after the open, and a checkpoint — at N = 1,000 / 10,000 / 131,072. The design's
// rule: past 1.25x of the base, the window moves to the map + chunks of 128 form
// (cx-platform-store#185), never a smaller window. Runs only with X175_WINDOW=1 (box-p, three
// rounds); X175_WINDOW_SIZES overrides the sizes (a comma list).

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

const xw_page = 256

fn xw_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [v ${i}] [note \'page row ${i}\']]]') or {
		panic('parse')
	}).elements[0]
}

fn xw_attr() cx.Node {
	return cx.mk_map([cx.mk_entry('actor', cx.mk_string('sync:p')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('stream', cx.mk_string('s1'))])
}

fn xw_open(root string) cx.Node {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('acme')]) or { panic('open') }
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn xw_ms(j cx.Node) &MemStore {
	jj, _, ok := jrn_get_open(j)
	assert ok
	return store_lookup(jj.store_id) or { panic('store') }
}

// xw_quiet — JUDGE-175 (3): the row is read quiet. Join the store's background work (the seal and
// the checkpoint in flight, adopted; the segment folds, run and pending) so the bytes and the open
// read the store, not how far a worker got. Both arms take the same joins.
fn xw_quiet(mut ms MemStore) {
	for _ in 0 .. 6000 {
		store_lock_enter(mut ms)
		store_seal_join(mut ms) or {}
		store_ckpt_join(mut ms)
		done := stdatomic.load_u64(&ms.fold_running) == 0 && !ms.obj_pack.fold_pending()
		store_lock_exit(mut ms)
		if done {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	store_fold_quiesce_root(ms.root)
}

fn xw_close(j cx.Node) {
	mut ms := xw_ms(j)
	root := ms.root
	xw_quiet(mut ms)
	// journal-open owns its store: the close closes it
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	store_fold_quiesce_root(root)
}

fn xw_bytes(root string) i64 {
	mut n := i64(0)
	mut r := &n
	os.walk(root, fn [mut r] (p string) {
		unsafe {
			*r += os.file_size(p)
		}
	})
	return n
}

fn xw_rid(i int) string {
	return '${u64(i) * 0x9e3779b97f4a7c15:016x}${u64(i):016x}'
}

struct XwRow {
	open_ms   f64
	bytes     i64
	head_b    u64
	head_ms   f64
	rid_b     u64
	rid_ms    f64
	ckpt_ms   f64
	slots     int
	build_ms  f64
	// JUDGE-175 12:20: what the open reads — the aliases it replays into the hot map (written
	// after the last checkpoint), whether a checkpoint image is read in place, and the same open
	// again right after a checkpoint (nothing left to replay)
	hot_open  int
	cold_open bool
	open2_ms  f64
	hot_open2 int
}

// xw_build — n events in pages of 256, the documents form a served page takes; with `rids`
// every event is a page of its own id recorded as the daemon records it (the record's shape:
// '<rid> <digest> <first> <count> <stream hex>'), the page's ids in the page's commit
fn xw_build(root string, n int, rids bool) (XwRow, string) {
	g_jrn_run_lane = false
	defer {
		g_jrn_run_lane = true
	}
	sw := time.new_stopwatch()
	j := xw_open(root)
	mut ms := xw_ms(j)
	shex := 's1'.bytes().hex()
	dg := '0123456789abcdef0123456789abcdef'
	mut i := 0
	for i < n {
		k := if n - i < xw_page { n - i } else { xw_page }
		mut evs := []cx.Node{cap: k}
		for e in 0 .. k {
			evs << xw_ev(i + e)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, jrn_seq(evs), xw_attr()]) or {
			cx.mk_null()
		}
		assert !is_err_value(r), render_canonical(r)
		if rids {
			store_flush_hold(mut ms)
			for e in 0 .. k {
				rid := xw_rid(i + e)
				store_alias_set_local(mut ms, sxj_rid_key('acme', rid), '${rid} ${dg} ${i +
					e + 1} 1 ${shex}')
			}
			ms.flush_dirty = true
			store_flush_release(mut ms) or { panic(err) }
		}
		i += k
	}
	build_ms := f64(sw.elapsed().microseconds()) / 1000.0
	mut slots := 0
	if rids {
		mut seen := map[string]bool{}
		for x in 0 .. n {
			seen[sxj_rid_key('acme', xw_rid(x))] = true
		}
		slots = seen.len
	}
	xw_close(j)
	bytes := xw_bytes(root)
	// the open, then a cold lookup of the head alias and of a recorded id's slot
	sw1 := time.new_stopwatch()
	j2 := xw_open(root)
	open_ms := f64(sw1.elapsed().microseconds()) / 1000.0
	mut ms2 := xw_ms(j2)
	hot_open := ms2.aliases.len
	cold_open := ms2.cold != unsafe { nil }
	hkey := jrn_head_alias_s('acme', 's1')
	store_lock_enter(mut ms2)
	a0 := gc_thread_allocated()
	sw2 := time.new_stopwatch()
	hv := store_alias(ms2, hkey) or { '' }
	head_ms := f64(sw2.elapsed().microseconds()) / 1000.0
	head_b := gc_thread_allocated() - a0
	rkey := sxj_rid_key('acme', xw_rid(n / 2))
	a1 := gc_thread_allocated()
	sw3 := time.new_stopwatch()
	rv := store_alias(ms2, rkey) or { '' }
	rid_ms := f64(sw3.elapsed().microseconds()) / 1000.0
	rid_b := gc_thread_allocated() - a1
	store_lock_exit(mut ms2)
	assert hv != '', 'no head alias ${hkey}'
	if rids {
		assert rv != ''
	}
	// a checkpoint after one more page: the freeze and the worker, joined
	r := journal_stdlib_builtin('journal-append-all', [j2, jrn_seq([xw_ev(n)]), xw_attr()]) or {
		cx.mk_null()
	}
	assert !is_err_value(r), render_canonical(r)
	xw_quiet(mut ms2)
	store_lock_enter(mut ms2)
	sw4 := time.new_stopwatch()
	store_ckpt_begin(mut ms2) or { panic(err) }
	store_ckpt_join(mut ms2)
	ckpt_ms := f64(sw4.elapsed().microseconds()) / 1000.0
	store_lock_exit(mut ms2)
	xw_close(j2)
	// the open again after that checkpoint: what is left is the open's fixed cost and the image
	sw5 := time.new_stopwatch()
	j3 := xw_open(root)
	open2_ms := f64(sw5.elapsed().microseconds()) / 1000.0
	hot_open2 := xw_ms(j3).aliases.len
	xw_close(j3)
	return XwRow{open_ms, bytes, head_b, head_ms, rid_b, rid_ms, ckpt_ms, slots, build_ms, hot_open, cold_open, open2_ms, hot_open2}, hkey
}

fn test_the_request_id_window_against_a_store_with_none_175() {
	if os.getenv('X175_WINDOW') != '1' {
		return
	}
	caps_set_all()
	root0 := os.join_path(os.temp_dir(), 'cx_xw175_${os.getpid()}')
	os.rmdir_all(root0) or {}
	defer {
		os.rmdir_all(root0) or {}
	}
	mut sizes := [1000, 10000, 131072]
	if s := os.getenv_opt('X175_WINDOW_SIZES') {
		sizes = s.split(',').map(it.int())
	}
	for n in sizes {
		b, _ := xw_build(os.join_path(root0, 'b${n}'), n, false)
		w, hkey := xw_build(os.join_path(root0, 'w${n}'), n, true)
		println('X175-WINDOW n=${n} ids, ${w.slots} slots held (base | window | ratio): open ${b.open_ms:.2f} | ${w.open_ms:.2f} ms | ${w.open_ms / b.open_ms:.2f}x; on disk ${b.bytes} | ${w.bytes} B | ${f64(w.bytes) / f64(b.bytes):.3f}x; cold head lookup (${hkey}) ${b.head_b} | ${w.head_b} B, ${b.head_ms:.3f} | ${w.head_ms:.3f} ms; a recorded id lookup ${w.rid_b} B ${w.rid_ms:.3f} ms; checkpoint ${b.ckpt_ms:.2f} | ${w.ckpt_ms:.2f} ms | ${w.ckpt_ms / b.ckpt_ms:.2f}x; build ${b.build_ms:.0f} | ${w.build_ms:.0f} ms')
		println('X175-WINDOW-OPEN n=${n} (base | window): open ${b.open_ms:.2f} | ${w.open_ms:.2f} ms, hot aliases replayed ${b.hot_open} | ${w.hot_open}, checkpoint image ${b.cold_open} | ${w.cold_open}; open after a checkpoint ${b.open2_ms:.2f} | ${w.open2_ms:.2f} ms, hot aliases ${b.hot_open2} | ${w.hot_open2}')
		os.rmdir_all(os.join_path(root0, 'b${n}')) or {}
		os.rmdir_all(os.join_path(root0, 'w${n}')) or {}
	}
}
