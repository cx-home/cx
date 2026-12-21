module store

import sync
import time

// cx-private#2073 (bar point 1): a voter installing a leaseholder's image ran
// the install on its drainer, the only thread that sends what the voter
// answers, so it answered nothing until the install ended: at 10 M
// (box-p-p2m2f) n1 sat 2.5 h in installs, silent, and g1 ran on two voters,
// where any stall of the third lapsed the lease. The slow part of an install
// (taking the image's entries from the leaseholder) runs before the voter
// steps the image, off its drainer; the voter goes on answering its
// leaseholder meanwhile, so with the third voter gone the leaseholder keeps
// its lease through the install.

@[heap]
struct IaDisk {
mut:
	data []u8
}

fn (mut d IaDisk) read_all() ![]u8 {
	return d.data.clone()
}

fn (mut d IaDisk) append_flush(rec []u8) ! {
	d.data << rec
}

fn (mut d IaDisk) truncate(n int) ! {
	d.data = d.data[..n].clone()
}

fn (mut d IaDisk) replace(data []u8) ! {
	d.data = data.clone()
}

fn (mut d IaDisk) close() {}

@[heap]
struct IaNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct IaLink {
	from u32
mut:
	net &IaNet
}

fn (mut t IaLink) send(to u32, payload []u8) {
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

const ia_slow_ms = 1500

// IaState — a voter's state machine: the index it applied; the image whose
// entries it has taken (taking them is the slow part, once per image)
@[heap]
struct IaState {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	applied  u64
	fetched  u64
	taking   bool
	installs int
}

fn (mut s IaState) take(index u64) {
	s.mu.@lock()
	if s.fetched >= index {
		s.mu.unlock()
		return
	}
	s.taking = true
	s.mu.unlock()
	time.sleep(ia_slow_ms * time.millisecond)
	s.mu.@lock()
	s.fetched = index
	s.taking = false
	s.mu.unlock()
}

fn ia_start(mut net IaNet, id u32, disk &IaDisk, mut st IaState) &GroupHost {
	mut h := group_host_open_on(id, disk, GrpCfg{}, IaLink{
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
		// the install: takes the image's entries unless taken already, then
		// records the image's index as applied
		st.take(s.index)
		st.mu.@lock()
		st.installs++
		if s.index > st.applied {
			st.applied = s.index
		}
		st.mu.unlock()
		return true
	})
	h.set_prefetch(fn [mut st] (group string, s GrpSnapshot) u64 {
		st.take(s.index)
		return s.index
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

fn ia_stop(mut net IaNet, id u32) {
	net.mu.@lock()
	mut h := net.hosts[id] or {
		net.mu.unlock()
		return
	}
	net.hosts.delete(id)
	net.mu.unlock()
	h.stop()
}

fn test_a_voter_installing_an_image_goes_on_answering_its_leaseholder() {
	mut net := &IaNet{}
	mut disks := map[u32]&IaDisk{}
	mut states := map[u32]&IaState{}
	for id in [u32(1), 2, 3] {
		disks[id] = &IaDisk{
			data: grp_log_magic.bytes()
		}
		mut st := &IaState{}
		states[id] = st
		ia_start(mut net, id, disks[id] or { panic('') }, mut st)
	}
	defer {
		for id in [u32(1), 2, 3] {
			ia_stop(mut net, id)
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
	// voter b stops; the leaseholder goes on and compacts past it
	others := [u32(1), 2, 3].filter(it != lh)
	b := others[0]
	c := others[1]
	ia_stop(mut net, b)
	for i in 0 .. 200 {
		leader.propose('g', 'b${i}'.bytes(), 5 * time.second) or { panic(err) }
	}
	applied := leader.applied_index('g')
	leader.compact('g', leader.compact_cut('g', applied - 4)) or { panic(err) }
	leader.kick_drain()
	time.sleep(50 * time.millisecond)
	// b comes back behind the leaseholder's log: it is sent the image
	mut bst := states[b] or { panic('') }
	ia_start(mut net, b, disks[b] or { panic('') }, mut bst)
	mut taking := false
	for _ in 0 .. 300 {
		bst.mu.@lock()
		taking = bst.taking
		bst.mu.unlock()
		if taking {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	assert taking, 'voter ${b} never started taking the image'
	// while b takes the image, voter c goes: the leaseholder holds its lease
	// only if b answers it
	ia_stop(mut net, c)
	t0 := time.now()
	mut lapsed := ''
	for time.since(t0) < (ia_slow_ms - 200) * time.millisecond {
		st := leader.status('g') or { GroupStatus{} }
		if !st.leaseholder {
			lapsed = 'at ${time.since(t0).milliseconds()} ms (term ${st.term}, leader ${st.leader})'
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert lapsed == '', 'the leaseholder lost its lease while voter ${b} installed the image ${lapsed}: the installing voter answered nothing'
	// and b ends on the image, applied through it
	mut done := false
	for _ in 0 .. 500 {
		bst.mu.@lock()
		a, n := bst.applied, bst.installs
		bst.mu.unlock()
		if n >= 1 && a >= applied - 4 {
			done = true
			break
		}
		time.sleep(10 * time.millisecond)
	}
	assert done, 'voter ${b} did not install the image'
}
