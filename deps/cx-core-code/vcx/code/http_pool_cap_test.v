module code

// http_pool_cap_test.v — https://github.com/cx-home/cx-core-code/issues/336:
// when the client pool holds http_pool_max_total (64) idle keep-alive
// connections, parking one more evicts (closes) the least recently parked idle
// connection and keeps the new one. It does not close the new one, so a
// process that has talked to more than 64 origins keeps keep-alive for the
// origin it is using now. The caps (64 total, 8 per key) and the idle window
// are unchanged.
//
// Every row goes through http_do_single against loopback stubs (the sb_srv
// shape of http_short_body_test.v). A stub answers every request on a
// connection with a framed keep-alive 200 until the client closes it. It counts
// accepted connections, requests read and connections the client closed (EOF).
//
// a1 the bar: idle conns parked on 66 distinct origins, then 1000 requests to
//    one more origin use <= 2 connections (today: one per request).
// a2 the pool stays at the total cap, and the conn evicted is the least
//    recently parked one (origin 0 closed, origin 65 still parked, the busy
//    origin parked).
// a3 control: nine conns finishing on one origin park eight; the ninth is
//    closed (the per-key cap is unchanged).
import cx
import net
import sync.stdatomic
import time

@[heap]
struct PcSrv {
mut:
	listener &net.TcpListener
	port     int
	accepts  u64 // stdatomic
	requests u64 // stdatomic
	eofs     u64 // stdatomic: connections the client closed
	delay_ms int // wait before each answer (a3: keep nine requests in flight)
	one      bool // accept one connection, then close the listener (saves fds)
	stopping u64  // stdatomic: set by stop()
	loop     thread
}

const pc_resp = 'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok'

// pc_pool_clear — test isolation, as sb_pool_clear in http_short_body_test.v:
// close and drop every idle pooled connection. Test only.
fn pc_pool_clear() {
	mut to_close := []&HttpPoolConn{}
	g_http_pool_mu.lock()
	for _, list in g_http_pool {
		for c in list {
			to_close << c
		}
	}
	g_http_pool.clear()
	g_http_pool_total = 0
	g_http_pool_mu.unlock()
	for mut c in to_close {
		c.pool_close()
	}
}

fn pc_srv_start(one bool, delay_ms int) &PcSrv {
	mut listener := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err.msg()}') }
	addr := listener.addr() or { panic('addr: ${err.msg()}') }
	mut s := &PcSrv{
		listener: listener
		port:     addr.port() or { panic('port') }
		delay_ms: delay_ms
		one:      one
	}
	s.loop = spawn pc_srv_loop(mut s)
	return s
}

// stop — the accept thread is gone BEFORE the listener fd is closed, as
// FiSrv.stop in http_fault_inject_test.v
// (https://github.com/cx-home/cx-core-code/issues/340): closing first let a
// thread parked in accept wake after the fd NUMBER was the next stub's
// listener and answer that stub's client. Flag, wake with one dial the loop
// drops, join, then close.
// Only for a stub that is not `one` (a `one` stub's loop closes its own
// listener and is already gone).
fn (mut s PcSrv) stop() {
	stdatomic.store_u64(&s.stopping, 1)
	mut wake := net.dial_tcp('127.0.0.1:${s.port}') or { panic('pc stop: wake dial: ${err.msg()}') }
	wake.close() or {}
	s.loop.wait()
	s.listener.close() or {}
}

fn pc_srv_loop(mut s PcSrv) {
	for {
		mut conn := s.listener.accept() or { return }
		if stdatomic.load_u64(&s.stopping) != 0 {
			conn.close() or {}
			return
		}
		stdatomic.add_u64(&s.accepts, 1)
		spawn pc_srv_conn(mut s, mut conn)
		if s.one {
			s.listener.close() or {}
			return
		}
	}
}

fn pc_srv_conn(mut s PcSrv, mut conn net.TcpConn) {
	conn.set_read_timeout(net.infinite_timeout)
	mut pending := []u8{}
	for {
		mut tmp := []u8{len: 4096}
		n := conn.read(mut tmp) or { 0 }
		if n <= 0 {
			stdatomic.add_u64(&s.eofs, 1)
			conn.close() or {}
			return
		}
		pending << tmp[..n]
		for {
			idx := pending.bytestr().index('\r\n\r\n') or { -1 }
			if idx < 0 {
				break
			}
			pending = pending[idx + 4..].clone()
			stdatomic.add_u64(&s.requests, 1)
			if s.delay_ms > 0 {
				time.sleep(s.delay_ms * time.millisecond)
			}
			conn.write_string(pc_resp) or {}
		}
	}
}

fn pc_get(port int) cx.Node {
	return http_do_single('GET', 'http://127.0.0.1:${port}/x', [][]string{}, []u8{},
		HttpReqOpts{})
}

fn pc_ok(r cx.Node) bool {
	return r.is_element() && r.element_head().name == 'response' && !is_err_value(r)
		&& http_response_status(r) == 200 && http_body_octets(r.element()) == 'ok'.bytes()
}

// pc_parked — idle conns parked for this stub's origin.
fn pc_parked(port int) int {
	key := http_pool_key('http', '127.0.0.1', port, HttpReqOpts{})
	g_http_pool_mu.lock()
	n := if key in g_http_pool { unsafe { g_http_pool[key] }.len } else { 0 }
	g_http_pool_mu.unlock()
	return n
}

fn pc_total() int {
	g_http_pool_mu.lock()
	n := g_http_pool_total
	g_http_pool_mu.unlock()
	return n
}

// pc_wait_eofs — the stub sees a client close asynchronously; wait up to 2 s
// for at least `want` closes, then answer the count.
fn pc_wait_eofs(s &PcSrv, want u64) u64 {
	for _ in 0 .. 200 {
		if stdatomic.load_u64(&s.eofs) >= want {
			break
		}
		time.sleep(10 * time.millisecond)
	}
	return stdatomic.load_u64(&s.eofs)
}

const pc_fill = 66
const pc_busy_requests = 1000

fn test_pc_a1_a2_full_pool_keeps_keepalive_for_the_busy_origin() {
	caps_set_all()
	pc_pool_clear()
	// fill: one keep-alive request on each of 66 distinct origins
	mut fill := []&PcSrv{}
	mut fill_ok := 0
	for _ in 0 .. pc_fill {
		mut s := pc_srv_start(true, 0)
		if pc_ok(pc_get(s.port)) {
			fill_ok++
		}
		fill << s
	}
	total_after_fill := pc_total()
	eprintln('PC ROW fill origins ${pc_fill} ok ${fill_ok} pool total ${total_after_fill} (cap ${http_pool_max_total})')
	assert fill_ok == pc_fill, 'fill: every filler request must answer 200'
	assert total_after_fill == http_pool_max_total, 'fill: the pool must be at its total cap'
	// a1: 1000 requests to one more origin
	mut busy := pc_srv_start(false, 0)
	mut busy_ok := 0
	for _ in 0 .. pc_busy_requests {
		if pc_ok(pc_get(busy.port)) {
			busy_ok++
		}
	}
	accepts := stdatomic.load_u64(&busy.accepts)
	requests := stdatomic.load_u64(&busy.requests)
	a1 := busy_ok == pc_busy_requests && accepts <= 2
	eprintln('PC ROW a1 ${if a1 { 'GREEN' } else { 'RED' }} busy origin: ${busy_ok}/${pc_busy_requests} answered, ${requests} requests on ${accepts} connections (bar <= 2)')
	// a2: the cap holds; the least recently parked conn was evicted
	total := pc_total()
	first_eofs := pc_wait_eofs(fill[0], 1)
	last_parked := pc_parked(fill[pc_fill - 1].port)
	last_eofs := stdatomic.load_u64(&fill[pc_fill - 1].eofs)
	busy_parked := pc_parked(busy.port)
	a2 := total == http_pool_max_total && first_eofs == 1 && last_parked == 1 && last_eofs == 0
		&& busy_parked == 1
	eprintln('PC ROW a2 ${if a2 { 'GREEN' } else { 'RED' }} pool total ${total} (want ${http_pool_max_total}); origin 0 closed ${first_eofs} (want 1); origin ${pc_fill - 1} parked ${last_parked} closed ${last_eofs} (want 1, 0); busy origin parked ${busy_parked} (want 1)')
	busy.stop()
	pc_pool_clear()
	assert busy_ok == pc_busy_requests, 'a1: every busy-origin request must answer 200'
	assert accepts <= 2, 'a1: the busy origin used ${accepts} connections for ${pc_busy_requests} requests (bar <= 2)'
	assert total == http_pool_max_total, 'a2: pool total ${total}, want the cap ${http_pool_max_total}'
	assert first_eofs == 1, 'a2: the least recently parked conn (origin 0) must be the one closed'
	assert last_parked == 1 && last_eofs == 0, 'a2: the most recently parked filler conn must stay parked'
	assert busy_parked == 1, 'a2: the busy origin conn must be parked'
}

fn test_pc_a3_per_key_cap_unchanged() {
	caps_set_all()
	pc_pool_clear()
	mut s := pc_srv_start(false, 300)
	mut ts := []thread cx.Node{}
	for _ in 0 .. 9 {
		ts << spawn pc_get(s.port)
	}
	rs := ts.wait()
	mut ok := 0
	for r in rs {
		if pc_ok(r) {
			ok++
		}
	}
	accepts := stdatomic.load_u64(&s.accepts)
	parked := pc_parked(s.port)
	eofs := pc_wait_eofs(s, 1)
	a3 := ok == 9 && accepts == 9 && parked == http_pool_max_per_key && eofs == 1
	eprintln('PC ROW a3 ${if a3 { 'GREEN' } else { 'RED' }} nine in flight on one origin: ${ok} answered on ${accepts} connections, parked ${parked} (want ${http_pool_max_per_key}), closed ${eofs} (want 1)')
	s.stop()
	pc_pool_clear()
	assert ok == 9 && accepts == 9, 'a3: nine requests in flight must use nine connections'
	assert parked == http_pool_max_per_key, 'a3: the per-key cap parks ${http_pool_max_per_key}'
	assert eofs == 1, 'a3: the ninth conn is closed'
}
