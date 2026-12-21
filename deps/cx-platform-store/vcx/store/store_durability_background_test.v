module store

import code { caps_set_all, err_code_of, is_err_value, render_canonical }
import cx
import cxstore
import os
import sync.stdatomic
import time

// DUR-1 (store.md §10.1, the `background` level): a named opt-in that
// acknowledges a commit once its log append is written, as `none`, while the
// store's background flusher makes one `full` device flush of its logs at
// most every flush-interval-ms (default 100, MongoDB's journal
// commitIntervalMs). A `full` commit still flushes before its answer; a close
// makes the last flush; a daemon mount names the level with `durability=` and
// the interval with `flush-interval-ms=`.

fn bgd_root(tag string) string {
	root := os.join_path(os.temp_dir(), 'cx_store_bgd_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	return root
}

fn bgd_open(url string, interval string) cx.Node {
	mut kv := [sw_kv('durability', cx.mk_string('background'))]
	if interval != '' {
		kv << sw_kv('flush-interval-ms', cx.mk_string(interval))
	}
	return store_stdlib_builtin('store-open-opts', [cx.mk_string(url), cx.mk_map(kv)]) or {
		panic('open')
	}
}

fn bgd_put(h cx.Node, i int, level string) cx.Node {
	d := cx.parse('[like i="${i}"]') or { panic(err) }
	if level == '' {
		return store_stdlib_builtin('store-put-doc', [h, d.elements[0]]) or { panic('put') }
	}
	return store_stdlib_builtin('store-put-doc', [h, d.elements[0],
		cx.mk_map([sw_kv('durability', cx.mk_string(level))])]) or { panic('put') }
}

// the device flushes a `full` level makes on this OS
fn bgd_flushes() u64 {
	$if macos {
		return cxstore.sync_count_full()
	} $else {
		return cxstore.sync_count_fsync()
	}
}

fn bgd_ms(h cx.Node) &MemStore {
	return store_for_guard(h) or { panic('no store') }
}

fn test_a_background_store_acknowledges_without_a_flush_and_flushes_within_the_interval() {
	caps_set_all()
	root := bgd_root('ack')
	defer {
		os.rmdir_all(root) or {}
	}
	h := bgd_open('file://${root}', '50')
	assert !is_err_value(h), 'open at background: ${render_canonical(h)}'
	bgd_put(h, 0, '') // creates the log (its header flush is full at any level)
	n := 2000
	f0 := bgd_flushes()
	t0 := time.now()
	for i in 1 .. n + 1 {
		r := bgd_put(h, i, '')
		assert !is_err_value(r), 'put ${i}: ${render_canonical(r)}'
	}
	el := time.since(t0).milliseconds()
	f1 := bgd_flushes()
	assert f1 - f0 <= u64(el / 50 + 3) * 4, '${n} single puts in ${el} ms made ${f1 - f0} device flushes (one a commit, not one an interval)'
	// within the interval and a flush, every byte acknowledged is on the device
	mut ms := bgd_ms(h)
	t1 := time.now()
	mut done := false
	for time.since(t1).milliseconds() < 50 + 2000 {
		ok, _ := store_bg_flush_state(mut ms)
		if ok {
			done = true
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert done, 'the background flush did not cover the last put within the interval'
	_, nf := store_bg_flush_state(mut ms)
	assert nf >= 1
	assert bgd_flushes() > f0
	// a commit that names `full` flushes before its answer (strongest of its batch)
	f2 := bgd_flushes()
	bgd_put(h, n + 1, 'full')
	assert bgd_flushes() > f2, 'a full commit on a background store made no flush before its answer'
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
}

fn test_a_closed_background_store_reads_back_every_acknowledged_write() {
	caps_set_all()
	root := bgd_root('reopen')
	defer {
		os.rmdir_all(root) or {}
	}
	h := bgd_open('file://${root}', '')
	assert bgd_ms(h).flush_interval_ms == 100, 'the default interval is 100 ms'
	mut hashes := []cx.Node{}
	for i in 0 .. 50 {
		hashes << bgd_put(h, i, '')
	}
	last := bgd_put(h, 50, '')
	a := store_stdlib_builtin('store-set-alias', [h, cx.mk_string('tip'), last]) or {
		panic('alias')
	}
	assert !is_err_value(a), render_canonical(a)
	f0 := bgd_flushes()
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
	assert bgd_flushes() > f0, 'the close made no last flush'
	h2 := store_stdlib_builtin('store-open', [cx.mk_string('file://${root}')]) or { panic('open') }
	for hs in hashes {
		g := store_stdlib_builtin('store-get-doc', [h2, hs]) or { panic('get') }
		assert !is_err_value(g), 'acknowledged ${render_canonical(hs)} lost: ${render_canonical(g)}'
	}
	al := store_stdlib_builtin('store-get-alias', [h2, cx.mk_string('tip')]) or { panic('alias') }
	assert render_canonical(al) == render_canonical(last), 'alias tip: ${render_canonical(al)}'
	store_stdlib_builtin('store-close', [h2]) or { panic('close') }
}

fn test_the_level_and_the_interval_refuse_what_they_are_not() {
	caps_set_all()
	root := bgd_root('refuse')
	defer {
		os.rmdir_all(root) or {}
	}
	r := bgd_open('file://${root}', '0')
	assert is_err_value(r) && err_code_of(r).contains('CXER1100'), 'flush-interval-ms 0: ${render_canonical(r)}'
	ok := svc_open_mount(StoreMount{
		name:              'm'
		url:               'file://${root}/m'
		durability:        'background'
		flush_interval_ms: '100'
	})
	assert !is_err_value(ok), 'mount at background: ${render_canonical(ok)}'
	mm := bgd_ms(ok)
	assert mm.durability == .background && mm.flush_interval_ms == 100
	assert mm.bg_flush != unsafe { nil }, 'the mount runs no flusher'
	store_stdlib_builtin('store-close', [ok]) or { panic('close') }
	bad := svc_open_mount(StoreMount{
		name:       'b'
		url:        'file://${root}/b'
		durability: 'fast'
	})
	assert is_err_value(bad) && err_code_of(bad).contains('CXER1100'), 'durability=fast: ${render_canonical(bad)}'
	bad2 := svc_open_mount(StoreMount{
		name:              'c'
		url:               'file://${root}/c'
		durability:        'background'
		flush_interval_ms: '0'
	})
	assert is_err_value(bad2) && err_code_of(bad2).contains('CXER1100'), 'flush-interval-ms=0: ${render_canonical(bad2)}'
	// and the config's [store] carries both attributes to the mount
	el := cx.parse('[stores [store name=m url="file://${root}/p" durability=background flush-interval-ms="100"]]') or {
		panic('cfg')
	}.elements[0].element()
	ms := svc_parse_stores(el) or { panic('parse: ${err}') }
	assert ms.len == 1 && ms[0].durability == 'background' && ms[0].flush_interval_ms == '100'
}

// A rotation of the active log at `background` leaves the bytes the flusher
// has not yet covered to its seal job, whose first step flushes the closed log
// `full` (cx-platform-store#60): once the log is closed the flusher no longer
// holds it, and no writer queued behind the rotation waits out a device flush.
// The rotation measured is a store's second: the first finds no spare log, so
// it writes the fresh log and flushes that header itself (`full`, which is a
// plain fsync off macOS); its seal job leaves the spare every later rotation
// renames into place (store_seal_bg_test.v measures the same rotation).
fn test_a_rotation_at_background_hands_the_log_it_closes_to_its_flush() {
	caps_set_all()
	root := bgd_root('rotate')
	defer {
		os.rmdir_all(root) or {}
	}
	h := bgd_open('file://${root}', '10000')
	assert !is_err_value(h), 'open at background: ${render_canonical(h)}'
	for i in 0 .. 5 {
		r := bgd_put(h, i, '')
		assert !is_err_value(r), 'put ${i}: ${render_canonical(r)}'
	}
	mut ms := bgd_ms(h)
	store_lock_enter(mut ms)
	spec0 := ms.obj_pack.seal_rotate() or { panic(err) }
	mut job0 := &SealJob{
		spec: spec0
		mp:   os.join_path(root, cxpack_manifest)
	}
	store_seal_work(mut job0) or { panic(err) }
	stdatomic.store_u64(&job0.done, 1)
	ms.seal_job = job0
	store_seal_join(mut ms) or { panic(err) }
	store_lock_exit(mut ms)
	$if !windows {
		assert job0.spare_ok, 'the first rotation\'s seal job left no spare log'
	}
	for i in 5 .. 10 {
		r := bgd_put(h, i, '')
		assert !is_err_value(r), 'put ${i}: ${render_canonical(r)}'
	}
	ok, _ := store_bg_flush_state(mut ms)
	assert !ok, 'the flusher already covered the puts (interval 10000 ms)'
	store_lock_enter(mut ms)
	n0 := cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
	spec := ms.obj_pack.seal_rotate() or { panic(err) }
	n1 := cxstore.sync_count_full() + cxstore.sync_count_barrier() + cxstore.sync_count_fsync()
	store_lock_exit(mut ms)
	$if !windows {
		assert spec.flush_log, 'the rotation closed a background log with no flush owed to it'
		assert n1 == n0, 'the rotation made ${n1 - n0} device flush(es) on the op-lock'
		g0 := bgd_flushes()
		cxstore.seal_log_flush(spec) or { panic(err) }
		assert bgd_flushes() >= g0 + 1, 'the closed log was handed over and never flushed'
	}
	store_stdlib_builtin('store-close', [h]) or { panic('close') }
}
