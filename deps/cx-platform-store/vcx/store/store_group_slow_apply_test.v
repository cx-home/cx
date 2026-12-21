module store

import os
import sync
import time

// cx-private#2029 (box-p m2029w row 2): under a steady append load with no
// fault, group g1 held ~150 elections and one append was refused
// 'no leaseholder took the journal-append' after the client's 15 s window.
// The daemons' samples had each voter's drainer applying committed entries
// (journal appends, each ending in a store flush) in 390 of 400 samples.
// A host's messages leave only from its drainer (store_group_host.v drain),
// so a drainer that applies a backlog longer than an election timeout sends
// no heartbeat and no answer meanwhile: the voters campaign against a live
// leaseholder. The test gives three hosts a slow state machine (each apply
// a slow store flush, 8 ms) and a backlog of 100 appends committed at once
// (~800 ms of applies, past the 300-450 ms election timeout): the
// leaseholder keeps its term through it, and every append is answered as
// proposed within the write bound.

@[heap]
struct SaNet {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	hosts map[u32]&GroupHost
}

struct SaLink {
	from u32
mut:
	net &SaNet
}

fn (mut t SaLink) send(to u32, payload []u8) {
	t.net.mu.@lock()
	mut h := t.net.hosts[to] or {
		t.net.mu.unlock()
		return
	}
	t.net.mu.unlock()
	h.receive(payload) or { panic('a batch refused: ${err.msg()}') }
}

const sa_apply_ms = 8
const sa_backlog = 100

fn test_a_leaseholder_keeps_its_term_while_its_voters_apply_a_slow_backlog() {
	root := os.join_path(os.temp_dir(), 'cx_grp_slow_apply_${os.getpid()}')
	defer {
		os.rmdir_all(root) or {}
	}
	mut net := &SaNet{}
	for id in [u32(1), 2, 3] {
		mut h := group_host_open(id, os.join_path(root, 'n${id}'), GrpCfg{}, SaLink{
			from: id
			net:  net
		}, fn (group string, e GrpEntry) string {
			// a journal append's apply: its store flush is slow under disk load
			time.sleep(sa_apply_ms * time.millisecond)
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
	// the backlog: proposed at once, so it commits in one or two rounds and
	// every voter has ~800 ms of applies queued
	mut ws := []&GroupWaiter{}
	for i in 0 .. sa_backlog {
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
			if st.applied < st.commit || st.commit < u64(sa_backlog) {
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
	assert refused.len == 0, '${refused.len} of ${sa_backlog} appends not answered as proposed: ${refused#[..3]}'
	assert !churned, 'the group held an election while its voters applied a slow backlog (leaseholder n${lh} term ${t0}): ${terms}'
}
