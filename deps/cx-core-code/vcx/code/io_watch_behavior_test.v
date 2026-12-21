// io_watch_behavior_test.v — the in-module behavioral tests of cx-stdlib/io's
// continuous watch, back in `module code` (RULED: RS-24).
//
// The section below was io_watch_test.v, written white-box against module
// code and absorbed into vcx/platform/platform_misc_umbrella_test.v (#783),
// where it drove the same primitives through code's public names. It tests
// Ring 1 alone — no platform symbol — so when vcx/platform splits by product
// it returns to the module it tests, carried byte-for-byte (the `// ── source:`
// stamp names the original, as the umbrellas do).

module code

import cx
import os
import time

// ── source: vcx/platform/io_watch_test.v ──
// io_watch_test.v — BEHAVIORAL coverage for cx-stdlib/io's continuous watch
// (io.md §3.7; cxstore #128-B). White-box (module code) so it drives the real
// inotify / FSEvents primitive directly, below the capability layer (the
// cap-denied path is covered by conformance/stdlib/io.cxd io-105..107). Proves
// the three locked correctness requirements:
//   1. a real change under the tree is reported by watch-next with the path;
//   2. watch-next with a timeout returns ABSENCE on expiry (no busy-wait);
//   3. watch-close UNBLOCKS a watch-next parked (blocking, no timeout) on
//      another thread.

fn iowatch_mktmp(tag string) string {
	base := os.join_path(os.temp_dir(), 'cx_iowatch_${tag}_${time.now().unix_nano()}')
	os.mkdir_all(base) or { panic('mkdir ${base}: ${err}') }
	return os.real_path(base)
}

fn iowatch_change_attr(n cx.Node, attr string) string {
	if n.is_element() {
		if n.element_head().name == 'change' {
			for a in n.element().attrs {
				if a.name == attr {
					return cx.scalar_value_str_public(a.value)
				}
			}
		}
	}
	return ''
}

// iowatch_await is the wait on the stream: it takes changes off the channel
// until one for a path ending in `name` arrives, writing that file again each
// quiet second, and answers how many other changes it took on the way. It
// ends on the EVENT, never on a time: fseventsd delivers late on a busy box
// (9-20 s in landing gates at load 30-45), and a stream fseventsd has not
// registered yet never sees a write made before it is (SinceNow is the
// daemon's "now", and Start returns first) — so a fixed budget, a single
// write, or an ordering between two files' events was each a flake (core's
// gates 15:09Z and 15:21Z, load ~60). The 120 s bound is a hang guard.
fn iowatch_await(mut w Watcher, dir string, name string) int {
	path := os.join_path(dir, name)
	os.write_file(path, 'w') or { panic('write ${path}: ${err}') }
	mut others := 0
	guard := time.now().add(120 * time.second)
	for time.now() < guard {
		ev := watcher_next(mut w, 1000)
		if iowatch_change_attr(ev, 'op') == '' {
			os.write_file(path, 'w${time.now().unix_nano()}') or { panic('write ${path}: ${err}') }
			continue
		}
		if iowatch_change_attr(ev, 'path').ends_with(name) {
			return others
		}
		others++
	}
	assert false, 'the stream delivered no change for ${name}, written each quiet second, in 120 s'
	return others
}

// iowatch_arm proves the stream live: a probe file's change arrived. Changes
// still in flight (a late repeat of the probe, the directory's own creation
// replayed) are what the tests below tolerate by name.
fn iowatch_arm(mut w Watcher, dir string) {
	iowatch_await(mut w, dir, '.arm')
}

fn test_io_watch_reports_a_real_change() {
	dir := iowatch_mktmp('detect')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := watcher_open(dir)
	id := watch_id_of(h) or { panic('watch did not return a handle: ${h}') }
	mut w := watch_lookup(id) or { panic('watcher ${id} not registered') }
	iowatch_arm(mut w, dir)
	// a.txt's change, with its path, arrives (iowatch_await asserts it)
	iowatch_await(mut w, dir, 'a.txt')
	watcher_close(id)
}

fn test_io_watch_timeout_returns_absence() {
	dir := iowatch_mktmp('timeout')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := watcher_open(dir)
	id := watch_id_of(h) or { panic('watch did not return a handle: ${h}') }
	mut w := watch_lookup(id) or { panic('watcher ${id} not registered') }
	iowatch_arm(mut w, dir)
	// Nothing is written now, so watch-next must return the §9.1.2 absence
	// channel on expiry. A change still in flight from the arm may come
	// first: it is taken and the wait repeated — the case under test is the
	// expiry, which every repeat would show.
	mut absent := false
	guard := time.now().add(120 * time.second)
	for time.now() < guard {
		ev := watcher_next(mut w, 300)
		if is_empty_absence(ev) {
			absent = true
			break
		}
		assert iowatch_change_attr(ev, 'op') != '', 'watch-next on expiry answered neither absence nor a change: ${ev}'
	}
	watcher_close(id)
	assert absent, 'watch-next never returned absence on a 300 ms expiry'
}

// test_io_watch_overflow_surfaces is deterministic (no OS, no threads): it
// drives the overflow machinery directly. A full buffer must surface
// [change op=overflow] rather than silently dropping changes (the contract's
// "you missed some — rescan"); and an OS-reported overflow on a buffer with
// room must queue a real overflow event. This is the white-box proof of the
// req-2 path that an end-to-end test cannot trigger deterministically (forcing
// a real inotify IN_Q_OVERFLOW / FSEvents coalesce is inherently racy).
fn test_io_watch_overflow_surfaces() {
	mut w := &Watcher{
		root:    '/tmp'
		events:  chan WatchChange{cap: 2}
		started: chan bool{cap: 1}
		wds:     map[int]string{}
	}
	// Fill the 2-slot buffer, then emit a third change that cannot be queued —
	// it must arm the overflow latch instead of vanishing.
	watch_emit(mut w, WatchChange{ path: '/x/a', op: 'created' })
	watch_emit(mut w, WatchChange{ path: '/x/b', op: 'created' })
	watch_emit(mut w, WatchChange{ path: '/x/c', op: 'modified' })
	mut ops := []string{}
	for _ in 0 .. 4 {
		op := iowatch_change_attr(watcher_next(mut w, 100), 'op')
		if op != '' {
			ops << op
		}
	}
	assert 'overflow' in ops, 'a full buffer must surface overflow, not drop changes; got ${ops}'
	// An OS-reported overflow when the buffer has room queues a real event
	// (so a consumer parked on an empty channel is woken).
	watch_signal_overflow(mut w)
	assert iowatch_change_attr(watcher_next(mut w, 100), 'op') == 'overflow', 'watch_signal_overflow must surface an overflow change'
}

// iowatch_park blocks indefinitely in watch-next and reports whether the
// result was absence (the expected outcome once watch-close fires).
fn iowatch_park(mut w Watcher, result chan bool) {
	ev := watcher_next(mut w, -1)
	result <- is_empty_absence(ev)
}

fn test_io_watch_close_unblocks_parked_next() {
	dir := iowatch_mktmp('close')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := watcher_open(dir)
	id := watch_id_of(h) or { panic('watch did not return a handle: ${h}') }
	mut w := watch_lookup(id) or { panic('watcher ${id} not registered') }
	iowatch_arm(mut w, dir) // live before parking
	// A parked watch-next that returns BEFORE the close was woken by a late
	// event still in flight from the arm, not by the close: park again. Only
	// a next parked across the close is the case under test.
	guard := time.now().add(120 * time.second)
	for time.now() < guard {
		result := chan bool{cap: 1}
		spawn iowatch_park(mut w, result)
		mut early := false
		select {
			woke := <-result {
				early = true
				_ = woke
			}
			400 * time.millisecond {}
		}
		if early {
			continue
		}
		watcher_close(id)
		select {
			ok := <-result {
				assert ok, 'parked watch-next returned a value, not absence, after close'
			}
			5 * time.second {
				assert false, 'watch-close failed to unblock a parked watch-next'
			}
		}
		return
	}
	assert false, 'every parked watch-next for 120 s was woken by an event before the close'
}

// ── the delivery-contract consumption arms (#762 V2) ─────────────────────

fn test_io_watch_receive_arm_and_ready_probe() {
	code.caps_set_all()
	mut env := code.new_env()
	dir := iowatch_mktmp('recvarm')
	defer {
		os.rmdir_all(dir) or {}
	}
	h := watcher_open(dir)
	id := watch_id_of(h) or { panic('watch did not return a handle: ${h}') }
	mut w := watch_lookup(id) or { panic('watcher ${id} not registered') }
	iowatch_arm(mut w, dir) // live
	// quiet: ready=false, unbatched receive answers the absence channel. A
	// change still in flight from the arm may make it ready first: it is
	// received and the probe repeated until the watch is quiet.
	mut quiet := false
	guard := time.now().add(120 * time.second)
	for time.now() < guard {
		if iowatch_sub_ready(h, mut env) {
			iowatch_sub_receive(h, 0, i64(-1), mut env)
			time.sleep(100 * time.millisecond)
			continue
		}
		q := iowatch_sub_receive(h, 0, i64(-1), mut env)
		if is_empty_absence(q) {
			quiet = true
			break
		}
	}
	assert quiet, 'the watch never went quiet (ready=false, receive=absence) in 120 s'
	// the batch form waits within its deadline for the fs event: b.txt is
	// written each quiet deadline until a batch carries its change (the 5 s
	// deadline bounds one wait; the 120 s guard the whole)
	fpath := os.join_path(dir, 'b.txt')
	mut got_b := false
	for time.now() < guard.add(120 * time.second) {
		os.write_file(fpath, 'hello ${time.now().unix_nano()}') or { panic('write ${fpath}: ${err}') }
		b := iowatch_sub_receive(h, 3, i64(5000), mut env)
		if b.is_element() {
			for it in b.element().items {
				if iowatch_change_attr(it, 'path').ends_with('b.txt') {
					got_b = true
				}
			}
		}
		if got_b {
			break
		}
	}
	assert got_b, 'expected a batch carrying the b.txt change'
	// ready stashes without consuming: write again, poll the probe until the
	// change is there (each probe is non-blocking; c.txt is written again
	// each quiet second — an overloaded fseventsd has let a single write go
	// unreported for 120 s while it reported the repeated ones), then receive
	// must still deliver the stashed event.
	fpath2 := os.join_path(dir, 'c.txt')
	mut seen_ready := false
	rguard := time.now().add(120 * time.second)
	for time.now() < rguard && !seen_ready {
		os.write_file(fpath2, 'again ${time.now().unix_nano()}') or { panic('write ${fpath2}: ${err}') }
		next_write := time.now().add(time.second)
		for time.now() < next_write {
			if iowatch_sub_ready(h, mut env) {
				seen_ready = true
				break
			}
			time.sleep(20 * time.millisecond)
		}
	}
	assert seen_ready, 'expected the ready probe to observe a change after the c.txt write (none in 120 s)'
	got := iowatch_sub_receive(h, 0, i64(-1), mut env)
	mut gname := ''
	if got.is_element() {
		gname = got.element_head().name
	}
	assert gname == 'change', 'the peeked event must still deliver on receive: ${got}'
	watcher_close(id)
}

// ── #1711: io.md §3.9's `lock` is flock(2) — a second exclusive holder WAITS ──
// Two descriptors on one file (two `open`s, as two processes would hold): while
// the first holds :exclusive, the second's :exclusive does not return; it
// returns once the first unlocks. The lock arm returned at once before, taking
// no lock at all, so both "held" it. White-box because a single corpus program
// cannot observe a wait without hanging (io-110 grades the kind refusal).

fn iolock_take_exclusive(h cx.Node) i64 {
	t0 := time.now()
	r := io_stdlib_builtin('io-lock', [h, cx.mk_string('exclusive')]) or { panic('io-lock unclaimed') }
	assert !is_err_value(r), 'second lock refused: ${r}'
	return time.since(t0).milliseconds()
}

fn test_io_lock_exclusive_waits_for_the_holder() {
	dir := iowatch_mktmp('lock')
	defer {
		os.rmdir_all(dir) or {}
	}
	path := os.join_path(dir, 'held')
	os.write_file(path, '') or { panic(err) }
	caps_set_all()
	defer {
		caps_set_empty()
	}
	n1 := io_open_impl(path, 'a')
	n2 := io_open_impl(path, 'a')
	r1 := io_stdlib_builtin('io-lock', [n1, cx.mk_string('exclusive')]) or { panic('io-lock unclaimed') }
	assert !is_err_value(r1), 'first lock refused: ${r1}'
	waiter := spawn iolock_take_exclusive(n2)
	time.sleep(400 * time.millisecond)
	io_stdlib_builtin('io-unlock', [n1]) or { panic('io-unlock unclaimed') }
	waited := waiter.wait()
	assert waited >= 300, 'the second exclusive lock returned after ${waited} ms while the first was held — no lock was taken (#1711)'
	io_stdlib_builtin('io-unlock', [n2]) or {}
	io_stdlib_builtin('io-close', [n1]) or {}
	io_stdlib_builtin('io-close', [n2]) or {}
}
