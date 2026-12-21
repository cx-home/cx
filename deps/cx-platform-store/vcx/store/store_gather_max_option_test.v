module store

// store.md §10.1 "A leader gathers before it stages" (RULING GATHER-2037 (b)):
// the most a commit leader's gather lasts is the store's `gather-max-ms` open
// option — 8 ms by default, a whole number 0 to 1000, `0` never gathers.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

fn gmo_open(root string, v string) cx.Node {
	return store_stdlib_builtin('store-open-opts', [cx.mk_string('file://${root}'),
		cx.mk_map([cx.mk_entry('gather-max-ms', cx.mk_string(v))])]) or { panic('open') }
}

fn gmo_writer(root string, w int, rounds int) int {
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'), cx.mk_string('t')]) or {
		panic('open ${w}')
	}
	mut ok := 0
	for i in 0 .. rounds {
		ev := (cx.parse('[turn w="${w}" i="${i}"]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('did:key:writer-${w}')),
			cx.mk_entry('authority', cx.mk_string('test:suite')),
			cx.mk_entry('stream', cx.mk_string('s${w}')),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { continue }
		if !is_err_value(r) {
			ok++
		}
	}
	return ok
}

fn test_the_gathers_ceiling_is_the_stores_open_option() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_gmo_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	// the default: 8 ms
	h0 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	assert !is_err_value(h0), render_canonical(h0)
	ms0 := store_for_guard(h0) or { panic('store') }
	assert ms0.gather_max_ns == i64(8 * time.millisecond)
	store_stdlib_builtin('store-close', [h0]) or { panic('close') }
	// a level that is none refuses the open
	for bad in ['-1', '1001', '8ms', '', '2.5'] {
		r := gmo_open(root, bad)
		assert is_err_value(r) && render_canonical(r).contains('CXER1100'), 'gather-max-ms `${bad}` opened: ${render_canonical(r)}'
	}
	// a number of milliseconds
	h1 := gmo_open(root, '25')
	assert !is_err_value(h1), render_canonical(h1)
	ms1 := store_for_guard(h1) or { panic('store') }
	assert ms1.gather_max_ns == i64(25 * time.millisecond)
	store_stdlib_builtin('store-close', [h1]) or { panic('close') }
}

fn test_a_store_opened_at_zero_never_gathers() {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_store_gmo0_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	h := gmo_open(root, '0')
	assert !is_err_value(h), render_canonical(h)
	mut ms := store_for_guard(h) or { panic('store') }
	assert ms.gather_max_ns == 0
	// four journal writers on the store's root commit in turns: flushes that
	// answered several of them arm a gather, and no leader waits in one
	writers := 4
	rounds := 12
	mut ts := []thread int{}
	for w in 0 .. writers {
		ts << spawn gmo_writer(root, w, rounds)
	}
	mut ok := 0
	for t in ts {
		ok += t.wait()
	}
	assert ok == writers * rounds
	assert ms.gc_state != unsafe { nil }, 'the writers did not commit through this store'
	assert ms.gc_state.gather_naps == 0, 'a leader waited ${ms.gc_state.gather_naps} times on a store opened with gather-max-ms=0'
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
}
