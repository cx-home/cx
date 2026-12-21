module store

import os

// cx-platform-store#60 (write-4 p99): four writers' frame turns took srv.mu, a first-fit mutex,
// in no order — a reader woken at an unlock lost the lock to a turn that arrived after it, and
// in reference#22's write-4 on box-p (store 63f8b9f) about one op in four or five per writer
// waited ~2 ms (431 of a reader thread's 714 samples in __psynch_mutexwait) while p50 was 0.29.
// Frame turns pass an arrival-order gate (SxTurnGate) before srv.mu, so a turn waits for the
// turns that arrived before it, no more.

fn test_gate_serves_tickets_in_arrival_order() {
	mut g := SxTurnGate{}
	a := g.take()
	b := g.take()
	assert g.is_turn(a)
	assert !g.is_turn(b)
	g.leave()
	assert g.is_turn(b)
	g.leave()
	c := g.enter()
	assert c == 2
	g.leave()
}

struct GateLog {
mut:
	g    SxTurnGate
	seen []u64
}

fn gate_worker(mut l GateLog, n int) {
	for _ in 0 .. n {
		t := l.g.enter()
		l.seen << t // inside the gate: one turn at a time
		l.g.leave()
	}
}

fn test_four_threads_take_turns_in_ticket_order() {
	mut l := &GateLog{}
	mut ths := []thread{}
	for _ in 0 .. 4 {
		ths << spawn gate_worker(mut l, 500)
	}
	ths.wait()
	assert l.seen.len == 2000
	for i, t in l.seen {
		assert t == u64(i), 'turn ${i} was ticket ${t}'
	}
}

fn test_frame_turn_passes_the_gate_before_the_lock() {
	src := os.read_file(os.join_path(os.dir(@FILE), 'store_xsp_serve.v')) or {
		assert false, 'read store_xsp_serve.v: ${err}'
		return
	}
	i := src.index('fn sx_reader_turn(') or { -1 }
	assert i >= 0
	body := src[i..]
	end := body.index('\n}\n') or { body.len }
	turn := body[..end]
	g := turn.index('srv.turns.enter()') or { -1 }
	m := turn.index('srv.mu.lock()') or { -1 }
	assert g >= 0 && m > g, 'sx_reader_turn takes srv.mu without the arrival-order gate'
	assert turn.count('srv.turns.leave()') == turn.count('srv.mu.unlock()'), 'each unlock of the turn leaves the gate'
}
