module store

import code { caps_set_all, is_err_value, render_canonical }
import cx
import cxstore
import os

// https://github.com/cx-home/cx-platform-store/issues/154 (clause B, design-store151n
// 12-10 11:21Z): the close seal's peak. P19b's close seal (store_jrun_dead_due ->
// store_cxpack_seal_log) sealed every run left in the active log in one pass: a
// journal whose log held several MiB of sealed runs' records peaked at 54-90 MB
// at its close against 26-28 MB with no close (store main 1b81ac74, box-p
// g158ctl). Bar: the close of a store whose log holds >= 4 MiB of sealed runs'
// records allocates no more than 2 MiB above the same close without the seal.
//
// The bar is read where the peak was: three sizes (QUAL-1) of a store's history,
// 384,000, 600,000 and 768,000 records in pages of 200 at `barrier`, the
// program of the read (g158ctl.sh). A short history does not show it: with
// >= 4 MiB of sealed runs' records in the log but ~28,000 records written, the
// close seal allocated 0.3 MB. What allocated was the seal's own commit: outside
// an append's flush no background checkpoint runs, so a log holding superseded
// refs records compacted the whole store inline (store_cxpack_compact gathers
// every live payload), +71.7 MB at 768,000 records. Each size closes twice, on
// two stores written alike: once with the close seal, once without
// (jrun_seal_bytes raised past the log just before the close, so the background
// seals while appending are the same in both). Measured on the closing thread:
// the bytes it allocates across journal-close (gc_thread_allocated); the log's
// sealed runs' records at the close (>= 4 MiB at each size) and the collector's
// carved bytes after the close are printed.

const csp_page = 200
const csp_mib = i64(1024 * 1024)
const csp_slack = i64(2 * 1024 * 1024)

fn csp_ev(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="r-${i}" [record [id "r-${i}"] [name "Account x"] [email "u@example.test"]]]') or {
		panic('parse')
	}).elements[0]
}

fn csp_attr() cx.Node {
	return cx.mk_map([cx.mk_entry('stream', cx.mk_string('t/x')),
		cx.mk_entry('actor', cx.mk_string('service:t')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('barrier'))])
}

fn csp_ms(j cx.Node) &MemStore {
	jj, _, _ := jrn_get_open(j)
	return store_lookup(jj.store_id) or { panic('store') }
}

struct CspRead {
	records int
	dead    i64
	live    i64
	alloc   i64
	carved  i64
	seals   u64
	log     i64
}

// csp_close — a fresh store appended `records` records in pages of 200, then
// closed with or without the close seal
fn csp_close(tag string, records int, seal bool) CspRead {
	root := os.join_path(os.temp_dir(), 'csp154-${tag}-${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	j := journal_stdlib_builtin('journal-open', [cx.mk_string('file://${root}/s'),
		cx.mk_string('acme')]) or { panic('open') }
	at := csp_attr()
	mut n := 0
	for n < records {
		mut evs := []cx.Node{cap: csp_page}
		for k in 0 .. csp_page {
			evs << csp_ev(n + k)
		}
		r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), at]) or {
			panic('append-all at ${n}')
		}
		assert !is_err_value(r), 'append-all at ${n}: ${render_canonical(r)}'
		n += csp_page
	}
	ms := csp_ms(j)
	dead, live := ms.obj_pack.runs_dead_live()
	assert dead >= 4 * csp_mib, '${tag}: the log holds ${dead} B of sealed runs at the close (the bar is read at >= 4 MiB)'
	log := os.file_size(os.join_path(root, 's', '.cxpack-active'))
	saved := g_jrun_seal_bytes
	if !seal {
		g_jrun_seal_bytes = i64(1) << 40
	}
	// cx-platform-store#197 P5: the close does not wait for a running background seal (its
	// records stay in the log, and the close then seals nothing); this case reads the close
	// seal, so the job in flight ends first and the close adopts it, as the close did before
	jrun_seal_bg_wait(ms)
	gc_collect()
	s0 := g_jrun_close_seals
	a0 := gc_thread_allocated()
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_null() }
	a1 := gc_thread_allocated()
	g_jrun_seal_bytes = saved
	gc_collect()
	return CspRead{
		records: n
		dead:    dead
		live:    live
		alloc:   i64(a1 - a0)
		carved:  i64(gc_memory_use())
		seals:   g_jrun_close_seals - s0
		log:     i64(log)
	}
}

fn test_the_close_seal_allocates_no_more_than_two_mib_above_a_close_without_it_154() {
	// https://github.com/cx-home/cx-platform-store/issues/178: the store's flush path runs
	// whole, the device flush is not made (cxstore.sync_device_off) — this case reads bytes allocated, not the device
	cxstore.sync_device_off(true)
	defer {
		cxstore.sync_device_off(false)
	}
	caps_set_all()
	mut over := []string{}
	for records in [384000, 600000, 768000] {
		on := csp_close('on${records}', records, true)
		off := csp_close('off${records}', records, false)
		println('CLOSE-SEAL-154 ${records} records: log=${on.log} dead=${on.dead} live=${on.live} | close with seal: alloc=${on.alloc} B seals=${on.seals} carved=${on.carved} | without: alloc=${off.alloc} B seals=${off.seals} carved=${off.carved} | above=${on.alloc - off.alloc} B')
		assert on.seals == 1, 'the close at ${records} records did not seal (${on.seals})'
		assert off.seals == 0
		if on.alloc > off.alloc + csp_slack {
			over << '${records} records: ${on.alloc} B vs ${off.alloc} B (+${on.alloc - off.alloc})'
		}
	}
	assert over.len == 0, 'the close seal allocates more than 2 MiB above the close without it: ${over.join('; ')}'
}
