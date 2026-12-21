// vtest retry: 0
module store

// journal_run_seal_safe_125_test.v — https://github.com/cx-home/v/issues/125 P4 (design-v125a,
// JUDGE-125 (9)): where the collector's stops land on the 768,000-record row. 744 of 931
// forced (mach) suspends found the background seal worker (jrun_bg_run) inside miniz's deflate
// (tdefl_compress_* / mz_adler32 under JrunSplice.spill), a C call that never reaches the
// collector's poll, so every stop that comes while the worker compresses has to suspend it
// and wait for the suspend's ack. The deflate call now runs in a GC-safe region
// (gc_safe_region_enter / _exit): the stop leaves the worker running.
//
// Twelve seals of 12,000 records, each on its background worker; the test thread collects every ~1 ms for
// as long as the worker runs and counts the forced suspends (the collector's own count,
// vgc_stat_mach_suspends). The worker is the only thread a seal adds: 50 collections before the first
// read the suspends of every other thread, and that rate is taken off. Red on store main (the worker suspended at most collections, in
// tdefl_compress_* / mz_adler32), green at <= a third of the collections
// (read: 8 to 10 of ~50, none in the deflate).
import code { caps_set_all, is_err_value, render_canonical }
import cx
import os
import sync.stdatomic
import time

const js125_tenant = 'tenant-1'

// the pause between two collections: the worker runs between them as it runs between the
// row's collections (a stop every ~1 ms of the row's 700 a run)
const js125_gap = time.millisecond

fn js125_root() string {
	d := os.join_path(os.temp_dir(), 'cx_jrun_safe125_${os.getpid()}')
	os.rmdir_all(d) or {}
	os.mkdir_all(d) or { panic(err) }
	return d
}

fn js125_event(i int) cx.Node {
	return (cx.parse('[delta op=:create identity="acct-${i}" [record [id "acct-${i}"] [name "Account ${i}"] [owner "user-${i % 17}"] [amount ${(i * 37) % 10000}] [status :open]]]') or {
		panic('parse')
	}).elements[0]
}

fn js125_all(j cx.Node, from int, n int) {
	at := [cx.mk_entry('actor', cx.mk_string('service:all')),
		cx.mk_entry('authority', cx.mk_string('binding:t')),
		cx.mk_entry('durability', cx.mk_string('none'))]
	mut evs := []cx.Node{}
	for i in from .. from + n {
		evs << js125_event(i)
	}
	r := journal_stdlib_builtin('journal-append-all', [j, store_seq(evs), cx.mk_map(at)]) or {
		panic('append-all ${from}')
	}
	assert !is_err_value(r), 'append-all ${from}: ${render_canonical(r)}'
}

// js125_suspends — the collector's forced suspends so far (0 off the vgc collector)
fn js125_suspends() u64 {
	$if vgc ? {
		return vgc_stat_mach_suspends
	}
	return 0
}

fn test_the_seal_worker_is_not_suspended_in_its_deflate_125() {
	$if !vgc ? {
		eprintln('seal-safe 125: not the vgc collector, nothing to read')
		return
	}
	root := js125_root()
	g_jrun_seal_bytes = 1 << 30 // no seal but the one this case starts
	defer {
		g_jrun_seal_bytes = 0
		g_jrn_run_lane = false
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		os.rmdir_all(root) or {}
	}
	caps_set_all()
	g_jrn_run_lane = true
	url := 'file://${root}/s'
	j := journal_stdlib_builtin('journal-open', [cx.mk_string(url), cx.mk_string(js125_tenant)]) or {
		panic('open ${url}')
	}
	assert !is_err_value(j), 'open ${url}: ${render_canonical(j)}'
	jj, _, _ := jrn_get_open(j)
	mut ms := store_lookup(jj.store_id) or { panic('store') }
	// the other threads' rate: 50 collections before any worker exists
	b0 := js125_suspends()
	for _ in 0 .. 50 {
		gc_collect()
		time.sleep(js125_gap)
	}
	base := js125_suspends() - b0
	// twelve seals of 12,000 records each, every one on its own background worker (a -prod
	// seal is ~15 ms: ~30 collections in all)
	per := 12000
	mut colls := 0
	mut susp := u64(0)
	mut us := i64(0)
	mut blobs := i64(0)
	for r in 0 .. 12 {
		for p in 0 .. per / 200 {
			js125_all(j, 1 + r * per + p * 200, 200)
		}
		// the worker is held at its start (g_jrun_bg_hold, a sleep: a safe region) until it has
		// registered with the collector, so the count is the seal's own work
		stdatomic.store_u64(&g_jrun_bg_hold, 1)
		assert jrun_seal_bg_begin(mut ms), 'seal ${r}: the background seal did not start'
		job := jrun_bg_get(ms)
		assert job != unsafe { nil }
		time.sleep(5 * time.millisecond)
		s0 := js125_suspends()
		stdatomic.store_u64(&g_jrun_bg_hold, 0)
		for stdatomic.load_u64(&job.done) == 0 {
			gc_collect()
			colls++
			time.sleep(js125_gap)
		}
		susp += js125_suspends() - s0
		us += job.ns / 1000
		blobs += job.blob_bytes
		assert jrun_seal_bg_join(mut ms) or { panic(err) }, 'seal ${r}: the background seal was not adopted'
	}
	other := f64(base) / 50.0 * f64(colls)
	worker := f64(susp) - other
	eprintln('seal-safe 125: twelve background seals of ${per} records (${us} us on the workers, ${blobs} B of blobs): ${colls} collections, ${susp} forced suspends (other threads ${base} in 50 collections before them -> ${other:.1f}), the workers ${worker:.1f}')
	journal_stdlib_builtin('journal-close', [j]) or { cx.mk_string('') }
	assert colls >= 20, 'only ${colls} collections ran during the seals: too few to read'
	// design-v125a's 'green at 0' is the deflate call's own count: 0 in the pv125/sw-diag read
	// (red: 47 of 51 to 64 of 65 collections, nearly all in tdefl_compress_* / mz_adler32).
	// What stays is the workers' own V and C code between the regions (sw-diag, 6 of 48 once
	// the spawn's registration is left out: 3 the filter keys' sort in JrunSplice.finish, 1
	// the blob's sha256, 1 a push, none in the deflate)
	assert worker <= f64(colls) / 3.0, 'the seal workers were suspended ${worker:.1f} times in ${colls} collections (bar <= a third; red reads nearly every one)'
}
