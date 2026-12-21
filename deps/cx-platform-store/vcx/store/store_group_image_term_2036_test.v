module store

import sync
import time

// cx-private#2036 kind5i: a pod that joined group g as a learner was sent
// the group's image again every 2-3 s for 55 minutes and never caught up
// ('join failed: group g: the promotion refused: not-caught-up: learner 4
// holds 0 of 697938'), so the operator waited on it forever. g elected a
// new leaseholder every 2-4 s under the kind load, and an image is taken off
// the drainer (cx-private#2073) for longer than that: the take ended after
// the voter had heard the next leaseholder's term, the node stepped the image
// in the message it came in, and the step dropped it as a stale term. The
// state machine held the image (recorded installed), the node did not (its
// commit stayed where it was), and every new leaseholder sent it again.
// An image is of committed entries, which no later term undoes: a voter that
// took one installs it whatever term it has heard since.

@[heap]
struct ItDisk {
mut:
	data []u8
}

fn (mut d ItDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d ItDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d ItDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d ItDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d ItDisk) close() {}

@[heap]
struct ItNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct ItLink {
	from u32
mut:
	net &ItNet
}

fn (mut t ItLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	if t.from !in t.net.hosts {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

// ItState — a voter's state machine: the index it holds, the images taken
// (each a take of the image's entries), and a gate the take waits at
@[heap]
struct ItState {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	applied u64
	takes   int
	gate    bool // a take waits while this is set
	waiting bool // a take is waiting at the gate
}

fn (mut s ItState) take(index u64) u64 {
	s.mu.@lock()
	s.takes++
	s.mu.unlock()
	for {
		s.mu.@lock()
		g := s.gate
		s.waiting = g
		s.mu.unlock()
		if !g {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	s.mu.@lock()
	if index > s.applied {
		s.applied = index
	}
	s.mu.unlock()
	return index
}

fn (mut s ItState) read() (u64, int, bool) {
	s.mu.@lock()
	defer {
		s.mu.unlock()
	}
	return s.applied, s.takes, s.waiting
}

fn it_start(mut net ItNet, id u32, disk &ItDisk, mut st ItState) &GroupHost {
	mut h := group_host_open_on(id, disk, GrpCfg{}, ItLink{
		from: id
		net:  net
	}, fn [mut st] (group string, e GrpEntry) string {
		st.mu.@lock()
		if e.index > st.applied {
			st.applied = e.index
		}
		st.mu.unlock()
		return 'ok ${e.index}'
	}, u64(time.now().unix_nano()) ^ (u64(id) << 32)) or { panic(err) }
	h.quiet = true
	h.set_snapshots(fn [mut st] (group string) GrpSnapshot {
		st.mu.@lock()
		a := st.applied
		st.mu.unlock()
		return GrpSnapshot{
			index: a
			data:  'image ${a}'.bytes()
		}
	}, fn [mut st] (group string, s GrpSnapshot) bool {
		// the install: the prefetch took the entries; the index is recorded
		st.mu.@lock()
		if s.index > st.applied {
			st.applied = s.index
		}
		st.mu.unlock()
		return true
	})
	h.set_prefetch(fn [mut st] (group string, s GrpSnapshot) u64 {
		return st.take(s.index)
	})
	st.mu.@lock()
	applied := st.applied
	st.mu.unlock()
	h.add_group('g', [u32(1), 2, 3], applied)
	net.mu.@lock()
	net.hosts[id] = h
	net.mu.unlock()
	h.start()
	return h
}

fn it_stop(mut net ItNet, id u32) {
	net.mu.@lock()
	mut h := net.hosts[id] or {
		net.mu.unlock()
		return
	}
	net.hosts.delete(id)
	net.mu.unlock()
	h.stop()
}

fn it_host(mut net ItNet, id u32) &GroupHost {
	net.mu.@lock()
	defer {
		net.mu.unlock()
	}
	return net.hosts[id] or { panic('no host ${id}') }
}

fn test_an_image_taken_across_a_leaseholder_change_is_installed_once() {
	mut net := &ItNet{}
	mut disks := map[u32]&ItDisk{}
	mut states := map[u32]&ItState{}
	for id in [u32(1), 2, 3] {
		disks[id] = &ItDisk{
			data: grp_log_magic.bytes()
		}
		mut st := &ItState{}
		states[id] = st
		it_start(mut net, id, disks[id] or { panic('') }, mut st)
	}
	defer {
		for id in [u32(1), 2, 3] {
			it_stop(mut net, id)
		}
	}
	mut lh := u32(0)
	for _ in 0 .. 300 {
		for id in [u32(1), 2, 3] {
			mut h := it_host(mut net, id)
			st := h.status('g') or { continue }
			if st.leaseholder {
				lh = id
			}
		}
		if lh != 0 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert lh != 0, 'a leaseholder within 3 s'
	mut leader := it_host(mut net, lh)
	leader.keep_bytes = 0
	for i in 0 .. 20 {
		leader.propose('g', 'a${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	// voter b stops; the two others go on and both compact past it (on kind
	// every voter compacts: whichever leads next has no entry b needs)
	others := [u32(1), 2, 3].filter(it != lh)
	b := others[0]
	c := others[1]
	it_stop(mut net, b)
	for i in 0 .. 200 {
		leader.propose('g', 'b${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	mut ch := it_host(mut net, c)
	ch.keep_bytes = 0
	for _ in 0 .. 300 {
		if ch.applied_index('g') >= leader.applied_index('g') {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	applied := leader.applied_index('g')
	leader.compact('g', leader.compact_cut('g', applied - 4)) or { panic(err) }
	ch.compact('g', ch.compact_cut('g', applied - 4)) or { panic(err) }
	leader.kick_drain()
	ch.kick_drain()
	time.sleep(50 * time.millisecond)
	// b comes back; its take of the image waits at the gate
	mut bst := states[b] or { panic('') }
	bst.mu.@lock()
	bst.gate = true
	held := bst.applied
	bst.mu.unlock()
	mut bh := it_start(mut net, b, disks[b] or { panic('') }, mut bst)
	mut waiting := false
	for _ in 0 .. 300 {
		_, _, waiting = bst.read()
		if waiting {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert waiting, 'voter ${b} was not sent the image (it holds ${held} of ${applied})'
	// while b takes it, the leaseholder goes (a pod restarted, an election
	// under load): c leads in a newer term and b hears it
	t0 := (bh.status('g') or { panic('') }).term
	it_stop(mut net, lh)
	mut heard := false
	for _ in 0 .. 1000 {
		st := bh.status('g') or { continue }
		if st.term > t0 && st.leader == c {
			heard = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert heard, 'voter ${b} did not hear leaseholder ${c} within 10 s while it took the image'
	_, takes0, _ := bst.read()
	assert takes0 == 1
	// the take ends: b installs the image it took, in the term it now has
	bst.mu.@lock()
	bst.gate = false
	bst.mu.unlock()
	mut done := false
	for _ in 0 .. 300 {
		st := bh.status('g') or { continue }
		if st.commit >= applied - 4 && bh.applied_index('g') >= applied {
			done = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	time.sleep(300 * time.millisecond)
	_, takes, _ := bst.read()
	st := bh.status('g') or { panic('') }
	assert done, 'voter ${b} did not catch up after its take: node commit ${st.commit}, applied ${bh.applied_index('g')} of ${applied}, ${takes} take(s)'
	assert takes == 1, 'voter ${b} took the image ${takes} times: the image taken across the leaseholder change was dropped as a stale term, and leaseholder ${c} sent it again'
}
