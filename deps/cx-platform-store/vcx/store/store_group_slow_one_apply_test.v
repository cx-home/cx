module store

import os
import sync
import time

// cx-private#2060 (box-p-p2m2b 10 M preload; box-2 m1 at 1 M: 102 elections of
// g1, the move's freeze and one append refused 'no leaseholder took ...').
// The cx-private#2029 fix slices a backlog's applies between message rounds,
// but ONE apply still runs whole on the drainer, and a host's heartbeats,
// append answers and votes leave only from its drainer: the box-2 samples at
// an election had the drainer in a store flush's write(2) (280 of 759
// samples, PackObjectBackend_flush_with_refs_lin -> HeldAppend.append) under
// disk contention. One apply longer than an election timeout (here 700 ms,
// against 300-450 ms) silences the leaseholder: its voters campaign against
// it. The leaseholder must keep its term through one slow apply, and every
// append be answered as proposed.

@[heap]
struct SoNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct SoLink {
	from u32
mut:
	net &SoNet
}

fn (mut t SoLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

const so_slow_ms = 700
const so_count = 20

fn test_a_leaseholder_keeps_its_term_through_one_apply_longer_than_an_election_timeout() {
	root := os.join_path(os.temp_dir(), 'cx_grp_slow_one_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut net := &SoNet{}
	for id in [u32(1), 2, 3] {
		mut h := group_host_open(id, os.join_path(root, 'n${id}'), GrpCfg{}, SoLink{
			from: id
			net:  net
		}, fn (group string, e GrpEntry) string {
			// one journal append's store flush stalls in write(2) under disk load
			if e.data.bytestr() == 'slow' {
				time.sleep(so_slow_ms * time.millisecond)
			}
			return 'ok ${e.index}'
		}) or { panic(err) }
		h.quiet = true
		h.add_group('g', [u32(1), 2, 3], 0)
		net.mu.@lock()
		net.hosts[id] = h
		net.mu.unlock()
		h.start()
	}
	defer {
		for _, mut h in net.hosts {
			h.stop()
		}
	}
	mut lh := u32(0)
	for _ in 0 .. 300 {
		for id in [u32(1), 2, 3] {
			mut h := net.hosts[id] or { continue }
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
	// the leader's no-op applies first, then the term is read
	time.sleep(200 * time.millisecond)
	t0 := (leader.status('g') or { panic('no group') }).term
	// one slow apply, then appends behind it
	mut ws := []&GroupWaiter{}
	ws << leader.submit('g', 'slow'.bytes()) or { panic('submit slow: ${err.msg()}') }
	for i in 1 .. so_count {
		ws << leader.submit('g', 'a${i}'.bytes()) or { panic('submit ${i}: ${err.msg()}') }
	}
	leader.kick_drain()
	// the write bound: every append answered within 10 s (the client's
	// window is 15 s), as proposed
	deadline := time.now().add(10 * time.second)
	for {
		mut open := 0
		for mut w in ws {
			done, _, _ := w.answer()
			if !done {
				open++
			}
		}
		if open == 0 || time.now() > deadline {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	mut refused := []string{}
	for i, mut w in ws {
		done, res, err := w.answer()
		if !done || err != '' || !res.starts_with('ok ') {
			refused << 'a${i}: done=${done} res=${res} err=${err}'
		}
	}
	// every voter applied the backlog
	for _ in 0 .. 1000 {
		mut all := true
		for id in [u32(1), 2, 3] {
			mut h := net.hosts[id] or { continue }
			st := h.status('g') or { continue }
			if st.applied < st.commit || st.commit < u64(so_count) {
				all = false
			}
		}
		if all {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	mut terms := []string{}
	mut churned := false
	for id in [u32(1), 2, 3] {
		mut h := net.hosts[id] or { continue }
		st := h.status('g') or { continue }
		terms << 'n${id} term ${st.term} leader ${st.leader} applied ${st.applied}/${st.commit}'
		if st.term != t0 || st.leader != lh {
			churned = true
		}
	}
	assert refused.len == 0, '${refused.len} of ${so_count} appends not answered as proposed: ${refused#[..3]}'
	assert !churned, 'the group held an election through one slow apply (leaseholder n${lh} term ${t0}): ${terms}'
}
