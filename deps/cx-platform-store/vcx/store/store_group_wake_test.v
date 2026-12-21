module store

import os
import sync
import time

// cx-private#2078: an append parked at its leaseholder returns when its entry
// applies, even when the timed wait it parks in never times out. box-p read
// that wait live (box-p-p3d2078, 2 M / 64 writers): grp_append_wait threads in
// propose_opt's 200 us nanosleep, run=3, suspend count 0, for minutes, released
// only by thread_abort_safely. A poll that needs its own timer to fire before
// it looks at its answer is stuck for as long as that timer is; the commit
// path must wake the waiter itself. The host's wait_lost_timer seam makes
// every park a timed wait whose timer never fires.

@[heap]
struct WkNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
	cut   map[u32]bool
}

struct WkLink {
	from u32
mut:
	net &WkNet
}

fn (mut t WkLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	if t.net.cut[to] || t.net.cut[t.from] {
		t.net.mu.unlock()
		return
	}
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

fn wk_root(tag string) string {
	return os.join_path(os.temp_dir(), 'cx_grp_wake_${tag}_${os.getpid()}')
}

fn wk_start(mut net WkNet, tag string, id u32) &GroupHost {
	mut h := group_host_open(id, os.join_path(wk_root(tag), 'n${id}'), GrpCfg{}, WkLink{
		from: id
		net:  net
	}, fn (group string, e GrpEntry) string {
		return 'applied ${e.index}'
	}) or { panic(err) }
	h.add_group('g', [u32(1), 2, 3], 0)
	net.mu.@lock()
	net.hosts[id] = h
	net.mu.unlock()
	h.start()
	return h
}

fn wk_leaseholder(mut net WkNet, wait_ms int) u32 {
	for _ in 0 .. wait_ms / 10 {
		net.mu.@lock()
		ids := net.hosts.keys()
		net.mu.unlock()
		for id in ids {
			net.mu.@lock()
			mut h := net.hosts[id] or {
				net.mu.unlock()
				continue
			}
			net.mu.unlock()
			st := h.status('g') or { continue }
			if st.leaseholder {
				return id
			}
		}
		time.sleep(10 * time.millisecond)
	}
	return 0
}

fn test_a_parked_append_returns_when_its_entry_applies_though_its_timed_wait_never_times_out() {
	tag := 'lost'
	defer {
		os.rmdir_all(wk_root(tag)) or {}
	}
	mut net := &WkNet{}
	for id in [u32(1), 2, 3] {
		wk_start(mut net, tag, id)
	}
	lh := wk_leaseholder(mut net, 3000)
	assert lh != 0, 'a leaseholder within 3 s'
	mut leader := net.hosts[lh] or { panic('') }
	// one warm append, so the term's no-op has committed
	leader.propose('g', 'warm'.bytes(), 5 * time.second) or { panic(err) }
	// the followers are out of reach for 50 ms: the append cannot commit at
	// once, so it parks; its park is a timed wait that never times out
	net.mu.@lock()
	for id in [u32(1), 2, 3] {
		if id != lh {
			net.cut[id] = true
		}
	}
	net.mu.unlock()
	leader.wait_lost_timer = true
	t0 := time.now()
	th := spawn fn [mut leader] () string {
		return leader.propose('g', 'parked'.bytes(), 10 * time.second) or { 'ERR ${err.msg()}' }
	}()
	time.sleep(50 * time.millisecond)
	net.mu.@lock()
	net.cut.clear()
	net.mu.unlock()
	// a red run ends: the seam is lifted at 3 s whatever happened
	lift := spawn fn [mut leader] () {
		time.sleep(3 * time.second)
		leader.wait_lost_timer = false
	}()
	res := th.wait()
	took := time.since(t0)
	lift.wait()
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { continue }
		h.stop()
	}
	assert !res.starts_with('ERR'), 'the parked append answered ${res}'
	assert took < 2 * time.second, 'the parked append answered after ${took.milliseconds()} ms: its entry applied about 50 ms in, but nothing woke its wait (cx-private#2078)'
}
