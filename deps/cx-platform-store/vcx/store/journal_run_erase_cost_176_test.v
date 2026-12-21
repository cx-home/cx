module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

// cx-platform-store#176 (design-store151n JUDGED S3, "the cost of a miss"): store:delete-doc
// of an address the store does not hold. Printed as ERASE-MISS-176 at three sizes, mem:// and
// file://: the first miss and the median of five after it (ms, bytes allocated).

fn ec_store_of(j cx.Node) cx.Node {
	jj, _, _ := jrn_get_open(j)
	return jrn_store_handle(jj.store_id)
}

fn ec_fill(url string, n int) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open')
	}
	assert !is_err_value(j)
	at := cx.mk_map([cx.mk_entry('actor', cx.mk_string('u')),
		cx.mk_entry('authority', cx.mk_string('g')),
		cx.mk_entry('durability', cx.mk_string('none'))])
	for i in 1 .. n + 1 {
		ev := (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [amount ${(i * 37) % 10000}]]]') or {
			panic('parse')
		}).elements[0]
		r := journal_stdlib_builtin('journal-append', [j, ev, at]) or { panic('append') }
		assert !is_err_value(r)
	}
	return j
}

// ec_miss — one delete-doc of an absent address: (ms, bytes this thread allocated, answer)
fn ec_miss(j cx.Node) (f64, u64, string) {
	addr := 'sha2-256:' + 'cd'.repeat(32)
	a0 := gc_thread_allocated()
	sw := time.new_stopwatch()
	r := store_stdlib_builtin('store-delete-doc', [ec_store_of(j), cx.mk_string(addr)]) or {
		panic('delete')
	}
	ms := f64(sw.elapsed().microseconds()) / 1000.0
	return ms, gc_thread_allocated() - a0, render_canonical(r)
}

struct EcCost {
	first_ms f64
	first_b  u64
	ms       f64 // the median of 5 misses after the first
	b        u64
}

fn ec_measure(j cx.Node) EcCost {
	f, fb, a := ec_miss(j)
	assert a == 'false', a
	mut ms := []f64{}
	mut bs := []u64{}
	for _ in 0 .. 5 {
		m, b, a2 := ec_miss(j)
		assert a2 == 'false', a2
		ms << m
		bs << b
	}
	ms.sort()
	bs.sort()
	return EcCost{f, fb, ms[2], bs[2]}
}

// cx-platform-store#176 item 3: the miss at three sizes. Before the bound it was a scan of
// every frame (linear: 70 ms file:// at 12,000, about 9 s at 1.5 million); the bound asked
// for is a flat or log curve for a miss after the first (the bytes a miss allocates at
// 192,000 records under 4x those at 12,000, plus 64 KiB)
fn test_the_cost_of_a_delete_doc_miss_on_a_laned_store() {
	defer {
		g_jrn_run_lane = false
	}
	root := os.join_path(os.temp_dir(), 'cx_ec176_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	sizes := [12000, 48000, 192000]
	mut mem := []EcCost{}
	mut fil := []EcCost{}
	for n in sizes {
		jm := ec_fill('mem://ec176-${n}', n)
		cm := ec_measure(jm)
		journal_stdlib_builtin('journal-close', [jm]) or { cx.mk_null() }
		jf := ec_fill('file://${root}/s${n}', n)
		cf := ec_measure(jf)
		journal_stdlib_builtin('journal-close', [jf]) or { cx.mk_null() }
		mem << cm
		fil << cf
		println('ERASE-MISS-176: ${n} laned records, one delete-doc of an absent address: mem:// first ${cm.first_ms:.2f} ms ${cm.first_b} B, then ${cm.ms:.2f} ms ${cm.b} B; file:// first ${cf.first_ms:.2f} ms ${cf.first_b} B, then ${cf.ms:.2f} ms ${cf.b} B (median of 5)')
	}
	assert mem[2].ms < 2000.0 && fil[2].ms < 2000.0
	assert mem[2].b < 4 * mem[0].b + 65536, 'mem:// a miss at ${sizes[2]} allocates ${mem[2].b} B, at ${sizes[0]} ${mem[0].b} B (not bounded)'
	assert fil[2].b < 4 * fil[0].b + 65536, 'file:// a miss at ${sizes[2]} allocates ${fil[2].b} B, at ${sizes[0]} ${fil[0].b} B (not bounded)'
}
