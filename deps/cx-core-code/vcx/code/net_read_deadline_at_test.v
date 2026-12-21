module code

import net
import time

// cx-core-code#97 (net.md §3.7 `read-at`): an ABSOLUTE read deadline on the
// handle lapses a read as a relative one does — the read-until-EOF path sees a
// timeout (CXER4507 at the verb), not an empty read that looks like EOF. Before
// it the read path armed only read_deadline_ms, so an instant set on the conn
// timed the read out with no deadline "configured" and it answered as EOF.
// A live loopback pair whose peer never writes.

fn deadline_pair() (&NetHandle, &net.TcpConn, &net.TcpListener) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	c := net.dial_tcp(addr.str()) or { panic(err) }
	s := l.accept() or { panic(err) }
	h := &NetHandle{
		kind:      'socket'
		transport: 'tcp'
		state:     'open'
		is_open:   true
		conn:      c
	}
	return h, s, l
}

fn test_a_past_read_at_lapses_the_next_read_at_once() {
	mut h, mut s, mut l := deadline_pair()
	defer {
		s.close() or {}
		l.close() or {}
	}
	assert !net_read_deadline_on(h)
	h.read_deadline_at = time.now().add(-time.second)
	assert net_read_deadline_on(h)
	t0 := time.now()
	assert (net_read_line_buf(mut h) or { 'NONE' }) == 'NONE'
	assert h.timed_out, 'a past read-at must lapse as a deadline, not read as EOF'
	assert !h.eof
	assert time.since(t0) < 2 * time.second
	assert net_read_deadline_text(h).starts_with('read deadline (read-at ')
}

fn test_a_future_read_at_lapses_at_its_instant() {
	mut h, mut s, mut l := deadline_pair()
	defer {
		s.close() or {}
		l.close() or {}
	}
	h.read_deadline_at = time.now().add(250 * time.millisecond)
	t0 := time.now()
	got := net_read_line_buf(mut h) or { 'NONE' }
	el := time.since(t0)
	assert got == 'NONE'
	assert h.timed_out
	assert el >= 150 * time.millisecond, 'lapsed before its instant: ${el}'
	assert el < 3 * time.second, 'did not lapse at its instant: ${el}'
	// the instant is the same for every later read: the next lapses at once
	t1 := time.now()
	assert (net_read_line_buf(mut h) or { 'NONE' }) == 'NONE'
	assert h.timed_out
	assert time.since(t1) < 150 * time.millisecond
}

fn test_the_relative_deadline_is_unchanged() {
	mut h, mut s, mut l := deadline_pair()
	defer {
		s.close() or {}
		l.close() or {}
	}
	h.read_deadline_ms = 200
	assert net_read_deadline_on(h)
	assert net_read_deadline_text(h) == '200ms read deadline'
	t0 := time.now()
	assert (net_read_line_buf(mut h) or { 'NONE' }) == 'NONE'
	assert h.timed_out
	assert time.since(t0) >= 150 * time.millisecond
}
