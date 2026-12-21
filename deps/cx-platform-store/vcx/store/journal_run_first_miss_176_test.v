module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import time

// cx-platform-store#176 item 3, the FIRST miss (dispatcher 12-10: the miss must not grow with
// the journal, the first one in a process included; 1.5 M records = ~7 s first miss is not
// acceptable). A file:// store of n laned records is closed and reopened, and the process's
// filters are forgotten (a fresh process); its first store:delete-doc of an absent address is
// timed. Printed as FIRST-MISS-176 at 12,000 / 48,000 / 192,000 records, with the seal path's
// cost while the store was filled (synchronous seals, so the seal's own counters hold it):
// SEAL-176 (fill ms, seals, seal ms and bytes allocated, store bytes on disk).

fn fm_store_of(j cx.Node) cx.Node {
	jj, _, _ := jrn_get_open(j)
	return jrn_store_handle(jj.store_id)
}

fn fm_open(url string) cx.Node {
	caps_set_all()
	g_jrn_run_lane = true
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string('acme')]) or {
		panic('open')
	}
	assert !is_err_value(j), render_canonical(j)
	return j
}

fn fm_fill(url string, n int) cx.Node {
	j := fm_open(url)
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

fn fm_dir_bytes(d string) i64 {
	mut n := i64(0)
	for f in os.walk_ext(d, '') {
		n += i64(os.file_size(f))
	}
	return n
}

fn fm_miss(j cx.Node) (f64, u64) {
	addr := 'sha2-256:' + 'cd'.repeat(32)
	a0 := gc_thread_allocated()
	sw := time.new_stopwatch()
	r := store_stdlib_builtin('store-delete-doc', [fm_store_of(j), cx.mk_string(addr)]) or {
		panic('delete')
	}
	ms := f64(sw.elapsed().microseconds()) / 1000.0
	b := gc_thread_allocated() - a0
	assert render_canonical(r) == 'false', render_canonical(r)
	return ms, b
}

fn test_the_first_delete_doc_miss_in_a_fresh_process() {
	root := os.join_path(os.temp_dir(), 'cx_fm176_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		g_jrn_run_lane = false
		g_jrun_seal_sync = -1
		os.rmdir_all(root) or {}
	}
	sizes := [12000, 48000, 192000]
	mut first_ms := []f64{}
	mut first_b := []u64{}
	for n in sizes {
		url := 'file://${root}/f${n}'
		g_jrun_seal_sync = 1
		s0, ns0, al0 := g_jrun_seals, g_jrun_seal_ns, g_jrun_seal_alloc
		sw := time.new_stopwatch()
		j := fm_fill(url, n)
		journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
		fill := f64(sw.elapsed().microseconds()) / 1000.0
		seals := g_jrun_seals - s0
		seal_ms := f64(g_jrun_seal_ns - ns0) / 1e6
		seal_b := g_jrun_seal_alloc - al0
		g_jrun_seal_sync = -1
		disk := fm_dir_bytes(os.join_path(root, 'f${n}'))
		println('SEAL-176: ${n} laned records appended + closed (synchronous seals): ${fill:.0f} ms, ${seals} seals, seal ${seal_ms:.1f} ms ${seal_b} B allocated, ${disk} B on disk (${f64(disk) / f64(n):.1f} B a record)')
		// a fresh process: the store reopened, its directory loaded, no filter kept
		jrun_miss_cache_reset()
		j2 := fm_open(url)
		journal_stdlib_builtin('journal-head', [j2]) or { cx.mk_null() }
		bu0, pr0, dk0 := g_jrun_miss_built, g_jrun_miss_side_probes, g_jrun_miss_side_keys
		m1, b1 := fm_miss(j2)
		built, probes, dkeys := g_jrun_miss_built - bu0, g_jrun_miss_side_probes - pr0, g_jrun_miss_side_keys - dk0
		m2, b2 := fm_miss(j2)
		first_ms << m1
		first_b << b1
		println('FIRST-MISS-176: ${n} laned records, reopened: the first delete-doc of an absent address ${m1:.2f} ms ${b1} B, the second ${m2:.2f} ms ${b2} B; first: ${built} runs read, ${probes} sidecar lookups, ${dkeys} keys decoded')
		// cx-platform-store#180 bar 4: the first miss reads no run object (every sealed run has
		// a sidecar entry; at most the active log's runs are read) and decodes one bucket a run
		// (~64 keys), never a run's whole filter: it grows with the runs, not the records
		assert built <= 4, '${n}: the first miss read ${built} runs (the sidecars were not used)'
		assert probes > 0, '${n}: the first miss made no sidecar lookup'
		assert dkeys <= 160 * probes, '${n}: the first miss decoded ${dkeys} keys in ${probes} lookups (a whole filter, not a bucket)'
		journal_stdlib_builtin('journal-close', [j2]) or { cx.mk_null() }
	}
	assert first_ms[2] < 4.0 * first_ms[0] + 25.0, 'the first miss at ${sizes[2]} takes ${first_ms[2]:.2f} ms, at ${sizes[0]} ${first_ms[0]:.2f} ms (it grows with the journal)'
	assert first_b[2] < 4 * first_b[0] + 1024 * 1024, 'the first miss at ${sizes[2]} allocates ${first_b[2]} B, at ${sizes[0]} ${first_b[0]} B (it grows with the journal)'
}
