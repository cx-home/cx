module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import time

// cx-platform-store#176 (design-store151n early read of S2, statement 2): the cost of S2's
// alias-prefix probe on a windowed verify — a store holding 12,000 classic entry aliases under
// another stream, a laned default stream of 200 entries, journal-verify-slice of its last 10.
// Printed as VWIN-176 (bytes allocated and us a call, median of 21); read on the fix and on
// store main before S2 by the same file.

fn vw_append(j cx.Node, i int, stream string) {
	mut kv := [cx.mk_entry('actor', cx.mk_string('u')), cx.mk_entry('authority', cx.mk_string('g')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	if stream != '' {
		kv << cx.mk_entry('stream', cx.mk_string(stream))
	}
	ev := (cx.parse('[fact n=${i}]') or { panic('parse') }).elements[0]
	r := journal_stdlib_builtin('journal-append', [j, ev, cx.mk_map(kv)]) or { panic('append') }
	assert !is_err_value(r), render_canonical(r)
}

fn test_the_windowed_verify_cost_beside_12000_classic_aliases() {
	caps_set_all()
	was := g_jrn_run_lane
	defer {
		g_jrn_run_lane = was
	}
	g_jrn_run_lane = false
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('mem://vw176'), cx.mk_string('acme')]) or {
		panic('open')
	}
	for i in 1 .. 12001 {
		vw_append(j, i, 'old')
	}
	g_jrn_run_lane = true
	for i in 1 .. 201 {
		vw_append(j, i, '')
	}
	mut bs := []u64{}
	mut us := []i64{}
	for _ in 0 .. 21 {
		a0 := gc_thread_allocated()
		sw := time.new_stopwatch()
		r := journal_stdlib_builtin('journal-verify-slice', [j, cx.mk_int(191), cx.mk_int(200)]) or {
			panic('verify')
		}
		us << sw.elapsed().microseconds()
		bs << gc_thread_allocated() - a0
		assert render_canonical(r).contains('valid=true'), render_canonical(r)
	}
	bs.sort()
	us.sort()
	println('VWIN-176: verify-slice 191..200 of a laned stream beside 12,000 classic entry aliases: ${bs[10]} B, ${us[10]} us a call (median of 21; min ${bs[0]} B ${us[0]} us)')
}
