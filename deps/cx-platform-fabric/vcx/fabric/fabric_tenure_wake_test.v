module fabric

import os
import sync
import time

// cx-platform-fabric#28 (fabric.md §10.1 "A rolling upgrade"): a tenure's
// holder idled in fs_tenure_tick_ms (20 ms) sleeps and looked for its
// shutdown and its last subscriber leaving between them. On box-2 at load1
// 25-30 a 20 ms sleep returned after 11-177 ms, and the release that lets a
// sibling take the tenure started 77 ms after the signal in the middle of 20
// hand-overs (177 at most) — a fifth of the 500 ms hand-over bound spent
// asleep. The holder now waits on a wake: the shutdown signal writes an
// octet to a pipe every holder polls, and a subscription coming or going
// writes one to its tenure's own pipe. A holder with nothing to wake it looks
// once every fs_tenure_idle_slice_ms (the stdin tether's shutdown has no
// signal), not once a tick.

fn tk_server() &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.mounts['t'] = &FsMount{
		tenant: 't'
		placed: true
	}
	srv.subs[1] = &FsSub{
		id:     1
		tenant: 't'
		stream: 'jobs'
		group:  'g'
		active: true
	}
	srv.tenures[fs_assign_key('t', 'jobs', 'g')] = fs_tenure_new()
	return srv
}

// no busy wait: a holder with nothing to wake it looks once a slice
fn test_a_holder_with_a_live_subscriber_idles_without_spinning() {
	mut srv := tk_server()
	t0 := time.sys_mono_now()
	live := fs_tenure_hold_idle(mut srv, 't', 'jobs', 'g', 500)
	ms := i64(time.sys_mono_now() - t0) / 1_000_000
	looks := srv.tenure_idle_looks
	assert live
	assert ms >= 490, 'it idled ${ms} ms of 500'
	assert looks <= ms / fs_tenure_idle_slice_ms + 2, 'the holder looked ${looks} times in ${ms} ms of idling'
}

@[heap]
struct TkStamp {
mut:
	ns i64
}

// the wake is the subscription's going, not the next tick: five times, the
// holder returns within tk_wake_ms of the moment the subscriber left
const tk_wake_ms = i64(40)

fn test_a_subscriber_leaving_wakes_the_holder() {
	mut late := []i64{}
	for _ in 0 .. 5 {
		mut srv := tk_server()
		mut left := &TkStamp{}
		spawn fn [mut srv, mut left] () {
			time.sleep(30 * time.millisecond)
			srv.mu.@lock()
			mut s := srv.subs[1] or { panic('no sub') }
			s.active = false
			left.ns = i64(time.sys_mono_now())
			fs_subs_moved_locked(mut srv)
			srv.mu.unlock()
		}()
		live := fs_tenure_hold_idle(mut srv, 't', 'jobs', 'g', 3000)
		back := i64(time.sys_mono_now())
		assert !live, 'the holder saw its last subscriber leave'
		assert left.ns > 0
		late << (back - left.ns) / 1_000_000
	}
	for ms in late {
		assert ms < tk_wake_ms, 'the holder stopped idling ${late} ms after its last subscriber left (bound ${tk_wake_ms} each)'
	}
}

// last in the file: the process stays signalled after it
fn test_the_shutdown_signal_wakes_the_holder() {
	// a handler to chain to, as the store's shutdown flag is in the daemon
	os.signal_opt(.term, fn (sig os.Signal) {}) or { panic(err) }
	fs_tenure_wake_install()
	mut srv := tk_server()
	mut sent := &TkStamp{}
	spawn fn [mut sent] () {
		time.sleep(30 * time.millisecond)
		sent.ns = i64(time.sys_mono_now())
		C.kill(C.getpid(), C.SIGTERM)
	}()
	live := fs_tenure_hold_idle(mut srv, 't', 'jobs', 'g', 3000)
	back := i64(time.sys_mono_now())
	assert !live, 'the holder saw the shutdown'
	assert fs_stopping()
	assert sent.ns > 0
	ms := (back - sent.ns) / 1_000_000
	assert ms < tk_wake_ms, 'the holder stopped idling ${ms} ms after the signal (bound ${tk_wake_ms})'
}
