module store

import sync
import time

// cx-platform-store#86: under kind, a rolling upgrade lost every acknowledged
// append of its window. A voter restarted behind its leaseholder's compacted
// log is sent an image; taking it means taking each stream's entries from
// the leaseholder (GroupServe.take_image). A take that cannot be done (the
// restarted pod knew no url for its leaseholder, a stream past the image's
// head, the leaseholder unreachable) left the voter's store where it was, and
// the host stepped the image all the same: the node promised every entry
// through the image's index, answered its leaseholder so, and applied what
// came after on a store that does not hold them. A voter steps an image only
// once its state machine holds it; until then it goes on answering its
// leaseholder without it, and the leaseholder sends the image again.

@[heap]
struct IuDisk {
mut:
	data []u8
}

fn (mut d IuDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d IuDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d IuDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d IuDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d IuDisk) close() {}

@[heap]
struct IuNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct IuLink {
	from u32
mut:
	net &IuNet
}

fn (mut t IuLink) send(to u32, payload []u8) {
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

// IuState — a voter's state machine: the index it holds; whether it can
// reach its leaseholder to take an image's entries; the images it took
@[heap]
struct IuState {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	applied  u64
	fetched  u64
	reach    bool = true
	refused  int
	installs int
}

// take — an image's entries taken from the leaseholder: none when it cannot
// be reached (the store stays where it was)
fn (mut s IuState) take(index u64) bool {
	s.mu.@lock()
	defer {
		s.mu.unlock()
	}
	if s.fetched >= index {
		return true
	}
	if !s.reach {
		s.refused++
		return false
	}
	s.fetched = index
	return true
}

fn (mut s IuState) read() (u64, int, int) {
	s.mu.@lock()
	defer {
		s.mu.unlock()
	}
	return s.applied, s.installs, s.refused
}

fn iu_start(mut net IuNet, id u32, disk &IuDisk, mut st IuState) &GroupHost {
	mut h := group_host_open_on(id, disk, GrpCfg{}, IuLink{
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
		// the install: the image's entries taken (unless taken already), then
		// its index recorded as applied; false when they cannot be taken
		if !st.take(s.index) {
			return false
		}
		st.mu.@lock()
		st.installs++
		if s.index > st.applied {
			st.applied = s.index
		}
		st.mu.unlock()
		return true
	})
	h.set_prefetch(fn [mut st] (group string, s GrpSnapshot) u64 {
		return if st.take(s.index) { s.index } else { u64(0) }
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

fn iu_stop(mut net IuNet, id u32) {
	net.mu.@lock()
	mut h := net.hosts[id] or {
		net.mu.unlock()
		return
	}
	net.hosts.delete(id)
	net.mu.unlock()
	h.stop()
}

fn test_a_voter_that_cannot_take_an_image_does_not_step_it() {
	mut net := &IuNet{}
	mut disks := map[u32]&IuDisk{}
	mut states := map[u32]&IuState{}
	for id in [u32(1), 2, 3] {
		disks[id] = &IuDisk{
			data: grp_log_magic.bytes()
		}
		mut st := &IuState{}
		states[id] = st
		iu_start(mut net, id, disks[id] or { panic('') }, mut st)
	}
	defer {
		for id in [u32(1), 2, 3] {
			iu_stop(mut net, id)
		}
	}
	mut lh := u32(0)
	for _ in 0 .. 300 {
		for id in [u32(1), 2, 3] {
			net.mu.@lock()
			mut h := net.hosts[id] or {
				net.mu.unlock()
				continue
			}
			net.mu.unlock()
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
	mut leader := net.hosts[lh] or { panic('') }
	leader.keep_bytes = 0
	for i in 0 .. 20 {
		leader.propose('g', 'a${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	// voter b stops (the operator's restart of its pod); the leaseholder goes
	// on and compacts its log past it
	b := [u32(1), 2, 3].filter(it != lh)[0]
	iu_stop(mut net, b)
	for i in 0 .. 200 {
		leader.propose('g', 'b${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	applied := leader.applied_index('g')
	leader.compact('g', leader.compact_cut('g', applied - 4)) or { panic(err) }
	leader.kick_drain()
	time.sleep(50 * time.millisecond)
	// b comes back unable to take the image (its config names no url for its
	// leaseholder): it is sent the image again and again and takes none
	mut bst := states[b] or { panic('') }
	bst.mu.@lock()
	bst.reach = false
	held := bst.applied
	bst.mu.unlock()
	mut bh := iu_start(mut net, b, disks[b] or { panic('') }, mut bst)
	mut refused := 0
	for _ in 0 .. 300 {
		_, _, refused = bst.read()
		if refused >= 1 {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert refused >= 1, 'voter ${b} was not sent the image'
	time.sleep(500 * time.millisecond)
	a, _, _ := bst.read()
	assert a == held, "voter ${b}'s state machine moved from ${held} to ${a} with no image taken"
	got := bh.applied_index('g')
	assert got <= held, 'voter ${b} stepped an image it could not take: its node applied through ${got}, its state machine holds ${held}'
	// the leaseholder sends the image again: each one a take that fails
	_, _, refused = bst.read()
	assert refused >= 3, 'voter ${b} was sent the image ${refused} time(s) in 500 ms: the leaseholder counts it caught up'
	// once it can reach its leaseholder it takes the image and catches up
	bst.mu.@lock()
	bst.reach = true
	bst.mu.unlock()
	mut done := false
	for _ in 0 .. 500 {
		a2, n, _ := bst.read()
		if n >= 1 && a2 >= applied - 4 && bh.applied_index('g') >= applied {
			done = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	a3, n3, _ := bst.read()
	assert done, 'voter ${b} did not catch up once it could take the image: state machine ${a3} (${n3} installs), node ${bh.applied_index('g')} of ${applied}'
}
