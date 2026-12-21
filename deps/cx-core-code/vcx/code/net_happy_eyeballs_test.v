@[has_globals]
module code

import net
import sync
import time

// net_happy_eyeballs_test.v — cx-core-code#59: every client dial goes through
// net_dial_tcp_candidates, which follows net.md §4.4's Happy Eyeballs (RFC
// 8305): the resolver's order, a 250 ms stagger, at most two attempts in
// flight, the first connection wins and the others are abandoned (a late
// connection closed), each attempt an audit event. Real loopback listeners;
// a black-holed candidate is a dial the test holds open through
// net_he_dial_hook, since no portable loopback address drops a SYN.

struct HeProbe {
mut:
	mu       &sync.Mutex = sync.new_mutex()
	inflight int
	peak     int
	order    []string
}

__global he_probe = &HeProbe{}

fn he_enter(addr string) {
	mut p := he_probe
	p.mu.lock()
	p.inflight++
	if p.inflight > p.peak {
		p.peak = p.inflight
	}
	p.order << addr
	p.mu.unlock()
}

fn he_leave() {
	mut p := he_probe
	p.mu.lock()
	p.inflight--
	p.mu.unlock()
}

fn he_reset() {
	he_probe = &HeProbe{}
	net_he_dial_hook = NetHeDialFn(unsafe { nil })
	net_he_stagger = time.Duration(250 * time.millisecond)
}

// a loopback listener that accepts and holds every connection
fn he_listener() (&net.TcpListener, int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := (l.addr() or { panic('addr') }).port() or { panic('port') }
	return l, int(port)
}

// a loopback port nothing listens on (a refused connect)
fn he_closed_port() int {
	mut l, port := he_listener()
	l.close() or {}
	return port
}

fn he_audit_lines() []string {
	return effects_trace_snapshot().filter(it.starts_with('audit:net/dial-attempt:'))
}

fn test_a_black_holed_first_candidate_costs_the_stagger_not_the_connect_timeout() {
	he_reset()
	mut l, port := he_listener()
	defer {
		l.close() or {}
	}
	good := '127.0.0.1:${port}'
	net_he_dial_hook = fn [good] (addr string) !&net.TcpConn {
		he_enter(addr)
		defer {
			he_leave()
		}
		if addr != good {
			time.sleep(3 * time.second)
			return error('black-holed')
		}
		return net.dial_tcp(addr)
	}
	before := he_audit_lines().len
	t0 := time.now()
	mut conn, chosen := net_dial_tcp_candidates(['10.255.255.1', '127.0.0.1'], port) or {
		assert false, 'the second candidate must connect: ${err}'
		return
	}
	el := time.since(t0)
	conn.close() or {}
	assert chosen == '127.0.0.1', 'the candidate that connected is the one pinned'
	assert el >= 240 * time.millisecond, 'the second candidate waits out the stagger (${el})'
	assert el < 1500 * time.millisecond, 'and never the first one\'s connect (${el})'
	lines := he_audit_lines()[before..]
	assert lines.any(it.contains('127.0.0.1:${port} started after the 250 ms stagger')), '${lines}'
	assert lines.any(it.contains('127.0.0.1:${port} connected')), '${lines}'
	assert lines.any(it.contains('10.255.255.1:${port} abandoned')), '${lines}'
	he_reset()
}

fn test_a_refused_candidate_starts_the_next_at_once() {
	he_reset()
	mut l, port := he_listener()
	defer {
		l.close() or {}
	}
	closed := he_closed_port()
	// the candidates share one port, so the refused one is a second loopback
	// address only where 127.0.0.2 routes (macOS does not alias it): use two
	// literal forms instead — the refused candidate dials the closed port
	good := '127.0.0.1:${port}'
	bad := '127.0.0.1:${closed}'
	// a wide stagger: an answer well inside it proves the failure started the next
	net_he_stagger = time.Duration(2 * time.second)
	net_he_dial_hook = fn [good, bad] (addr string) !&net.TcpConn {
		he_enter(addr)
		defer {
			he_leave()
		}
		if addr == '[::1]:${good.all_after_last(':')}' {
			return net.dial_tcp(bad)
		}
		return net.dial_tcp(good)
	}
	t0 := time.now()
	mut conn, chosen := net_dial_tcp_candidates(['::1', '127.0.0.1'], port) or {
		assert false, 'the second candidate must connect: ${err}'
		return
	}
	el := time.since(t0)
	conn.close() or {}
	assert chosen == '127.0.0.1'
	assert el < 1 * time.second, 'a failure does not wait out the stagger (${el})'
	assert he_probe.order == ['[::1]:${port}', '127.0.0.1:${port}'], 'resolver order: ${he_probe.order}'
	he_reset()
}

fn test_never_more_than_two_attempts_in_flight() {
	he_reset()
	mut l, port := he_listener()
	defer {
		l.close() or {}
	}
	good := '127.0.0.1:${port}'
	net_he_dial_hook = fn [good] (addr string) !&net.TcpConn {
		he_enter(addr)
		defer {
			he_leave()
		}
		if addr != good {
			time.sleep(900 * time.millisecond)
			return error('timed out')
		}
		return net.dial_tcp(addr)
	}
	t0 := time.now()
	mut conn, chosen := net_dial_tcp_candidates(['10.255.255.1', '10.255.255.2', '127.0.0.1'],
		port) or {
		assert false, 'the third candidate must connect: ${err}'
		return
	}
	el := time.since(t0)
	conn.close() or {}
	assert chosen == '127.0.0.1'
	assert he_probe.peak <= 2, 'at most two attempts in flight (peak ${he_probe.peak})'
	assert el >= 850 * time.millisecond, 'the third starts only when one of the two fails (${el})'
	he_reset()
}

fn test_a_late_connection_is_closed_not_handed_out() {
	he_reset()
	mut l, port := he_listener()
	defer {
		l.close() or {}
	}
	good := '127.0.0.1:${port}'
	net_he_dial_hook = fn [good] (addr string) !&net.TcpConn {
		if addr != good {
			// the first candidate answers late — after the second has won
			time.sleep(600 * time.millisecond)
			return net.dial_tcp(good)
		}
		return net.dial_tcp(addr)
	}
	mut winner, _ := net_dial_tcp_candidates(['10.255.255.1', '127.0.0.1'], port) or {
		assert false, 'dial: ${err}'
		return
	}
	mut a := l.accept() or { panic('accept 1: ${err}') }
	mut b := l.accept() or { panic('accept 2: ${err}') }
	// the reaped late connection reads EOF; the winner stays open
	a.set_read_timeout(2 * time.second)
	b.set_read_timeout(2 * time.second)
	mut buf := []u8{len: 8}
	mut ea := ''
	mut eb := ''
	na := a.read(mut buf) or {
		ea = err.msg()
		-1
	}
	nb := b.read(mut buf) or {
		eb = err.msg()
		-1
	}
	// exactly one of the two accepted sockets is the late one, closed by the
	// reaper (its read answers EOF); the winner's read times out
	eof_a := na == 0 || (na < 0 && !ea.contains('timed out'))
	eof_b := nb == 0 || (nb < 0 && !eb.contains('timed out'))
	assert eof_a != eof_b, 'exactly one connection is closed by the reaper (a=${na} ${ea} b=${nb} ${eb})'
	winner.close() or {}
	a.close() or {}
	b.close() or {}
	he_reset()
}

fn test_a_total_failure_names_every_address_and_reads_refused() {
	he_reset()
	p := he_closed_port()
	_, _ := net_dial_tcp_candidates(['127.0.0.1', '127.0.0.1'], p) or {
		assert err.code() == net_dial_all_refused, 'every attempt refused: ${err.msg()}'
		assert err.msg().count('127.0.0.1:${p}') == 2, err.msg()
		return
	}
	assert false, 'a closed port must refuse'
}
