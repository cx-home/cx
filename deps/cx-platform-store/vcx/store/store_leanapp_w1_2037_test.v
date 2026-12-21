module store

// cx-private#2037 P22X W1 READ (design-private2037v 04:24): on the merged arm the W1 row
// (1 writer, 3,200 appends of 1 KB values, durability full) reads ~4 MB more max RSS with
// CX_2037_LEANAPP=1, held outside the collector. This read names the switch's holders in
// the same shape (fewer appends): the record arenas' malloc'd bytes and the records they
// keep (sampled through the run), and the scratch pool's slots a single writer touches.
// Prints one line a side; asserts only that the appends ran.
import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

fn lw1_side(on bool, n int) string {
	caps_set_all()
	root := os.join_path(os.temp_dir(), 'cx_jrn_lean_w1_${on}_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	g_2037_leanapp = if on { 1 } else { 2 }
	cxstore.rec_arena_set(if on { 1 } else { -1 })
	defer {
		g_2037_leanapp = 0
		cxstore.rec_arena_set(0)
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}'),
		cx.mk_string('t2037')]) or { panic('open') }
	v := 'x'.repeat(1000)
	mut amax := u64(0)
	mut kmax := u64(0)
	for i in 1 .. n + 1 {
		ev := (cx.parse('[put k=${i} [v ${v}]]') or { panic('parse') }).elements[0]
		at := cx.mk_map([
			cx.mk_entry('actor', cx.mk_string('w1')),
			cx.mk_entry('authority', cx.mk_string('bench')),
			cx.mk_entry('stream', cx.mk_string('w1')),
			cx.mk_entry('durability', cx.mk_string('full')),
		])
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
		if is_err_value(r) {
			panic(render_canonical(r))
		}
		ab := cxstore.rec_arena_bytes()
		if ab > amax {
			amax = ab
		}
		kb := cxstore.rec_arena_kept()
		if kb > kmax {
			kmax = kb
		}
	}
	mut slots := 0
	mut blocks := u64(0)
	if g_lap_nh.len > 0 {
		for s in g_lap_nh {
			if s.sc != unsafe { nil } && s.sc.blocks > 0 {
				slots++
				blocks += s.sc.blocks
			}
		}
	}
	end_bytes := cxstore.rec_arena_bytes()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_element(cx.Element{ name: 'x' }) }
	return 'P22X W1 READ leanapp=${on} appends=${n} rec-arena-bytes-max=${amax} rec-arena-kept-max=${kmax} rec-arena-bytes-before-close=${end_bytes} after-close=${cxstore.rec_arena_bytes()} scratch-slots-used=${slots} of ${g_lap_nh.len} scratch-blocks=${blocks}'
}

fn test_w1_shaped_read_of_what_leanapp_holds_2037() {
	println(lw1_side(false, 800))
	println(lw1_side(true, 800))
}
