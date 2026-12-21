module fabric

import code { NetHandle, bytes_node, xsp_bin_frame_bytes, xsp_frame_octets }
import net
import store
import sync
import sync.stdatomic
import time

// cx-platform-fabric#25 (the same defect as cx-platform-store#192): a ping on an
// attached connection was a locked reader turn — the reader took srv.mu to
// answer it with its pong, although a pong touches nothing srv.mu guards. The
// liveness sweeper and the delivery pumps take the same srv.mu, and a macOS
// mutex is not fair: clients that ping often (every waiting client pings at a
// third of the window, xsp.md §5.1) kept srv.mu busy and starved the sweeper
// and a writer resume (the store daemon's box-p trace 8c554bcf: the sweeper
// waited 5.4-6.9 s for srv.mu, a paced stream hung 30 s with 286 pings in the
// wait). The reader answers a ping off srv.mu, the stream id and payload
// echoed verbatim (binary included), and stamps the connection's liveness; a
// full outbound queue takes the locked path (closed as wedged).

struct PoPair {
mut:
	client &net.TcpConn
	srv    &FabricServer
	c      &FsConn
}

// po_pair — an attached connection over a socket pair, its reader running
// (and its writer unless `writer` is false)
fn po_pair(writer bool) PoPair {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	l.close() or {}
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	mut c := &FsConn{
		id:          1
		open:        true
		established: true
		principal:   'did:key:pub'
		tenant:      't'
		last_seen:   fs_now_ms()
		created:     fs_now_ms()
		handle:      &NetHandle{
			kind:             'socket'
			transport:        'tcp'
			is_open:          true
			conn:             side
			read_deadline_ms: 1000
		}
	}
	srv.conns[1] = c
	if writer {
		spawn fs_conn_writer(mut srv, mut c)
	}
	spawn fs_conn_reader(mut srv, mut c)
	return PoPair{
		client: client
		srv:    srv
		c:      c
	}
}

// po_read — the octets the client end reads until it has `n` of them or `ms` passed
fn po_read(mut c net.TcpConn, n int, ms int) []u8 {
	c.set_read_timeout(10 * time.millisecond)
	mut got := []u8{}
	mut buf := []u8{len: 65536}
	t0 := time.sys_mono_now()
	for got.len < n && time.sys_mono_now() - t0 < i64(ms) * 1_000_000 {
		rd := c.read(mut buf) or { 0 }
		if rd > 0 {
			got << buf[..rd]
		}
	}
	return got
}

fn po_end(mut p PoPair) {
	p.client.close() or {}
	p.srv.mu.lock()
	fs_close_conn_locked(mut p.srv, 1)
	p.srv.mu.unlock()
}

fn test_a_ping_is_answered_while_another_turn_holds_the_lock() {
	mut p := po_pair(true)
	mut c := p.c
	stdatomic.store_i64(&c.last_seen, 0)
	ping := store.sx_frame_text('ping', 41, 'beat', false) or { panic('ping frame') }
	want := store.sx_frame_text('pong', 41, 'beat', false) or { panic('pong frame') }
	p.srv.mu.lock() // another session's long turn (or the sweeper's)
	p.client.write(ping) or { panic(err) }
	got := po_read(mut p.client, want.len, 200)
	seen := stdatomic.load_i64(&c.last_seen)
	turns := p.srv.turn_locks
	p.srv.mu.unlock()
	assert got == want, 'a ping that came while another turn held srv.mu: ${got.len} octets back in 200 ms (want its ${want.len}-octet pong, stream and payload echoed) — a pong behind srv.mu lets pinging clients starve the sweeper and a writer resume'
	assert seen > 0, 'the ping answered off srv.mu stamps the connection as heard (the liveness sweeper reads last_seen)'
	assert turns == 0, 'the ping took no locked turn'
	po_end(mut p)
}

// §5.1: the pong of a binary ping echoes its payload verbatim, binary
fn test_a_binary_ping_is_answered_verbatim_off_the_lock() {
	mut p := po_pair(true)
	pv := bytes_node([u8(0), 1, 2, 255, 13, 10])
	ping := xsp_bin_frame_bytes('ping', 42, pv) or { panic('ping frame') }
	want := xsp_bin_frame_bytes('pong', 42, pv) or { panic('pong frame') }
	p.srv.mu.lock()
	p.client.write(ping) or { panic(err) }
	got := po_read(mut p.client, want.len, 200)
	p.srv.mu.unlock()
	assert got == want, 'binary ping on stream 42: ${got.len} octets back in 200 ms (want the ${want.len}-octet binary pong, payload verbatim)'
	po_end(mut p)
}

// the control: a request frame on the same connection still waits for srv.mu
fn test_a_request_still_waits_for_the_lock() {
	mut p := po_pair(true)
	req := xsp_frame_octets(1, 300, '', false, false, '[emit channel="coord/f" [value [m]]]'.bytes()) or {
		panic(err)
	}
	p.srv.mu.lock()
	p.client.write(req) or { panic(err) }
	held := po_read(mut p.client, 1, 150)
	turns := p.srv.turn_locks
	p.srv.mu.unlock()
	after := po_read(mut p.client, 17, 3000)
	assert held.len == 0 && turns == 0, 'a request was answered while srv.mu was held (${held.len} octets) — its turn is the lock\'s'
	assert after.len >= 17, 'the request is answered once srv.mu is free (${after.len} octets)'
	po_end(mut p)
}

// a full outbound queue takes the locked path: the connection is closed as wedged
fn test_a_ping_on_a_full_outbound_queue_takes_the_locked_path() {
	mut p := po_pair(false) // no writer: the queue stays full
	mut c := p.c
	c.oq_mu.lock()
	c.oq_bytes = fs_out_cap_bytes
	c.oq_mu.unlock()
	ping := store.sx_frame_text('ping', 43, 'beat', false) or { panic('ping frame') }
	p.srv.mu.lock()
	p.client.write(ping) or { panic(err) }
	time.sleep(150 * time.millisecond)
	open_held := c.open
	c.oq_mu.lock()
	queued := c.oq.len
	c.oq_mu.unlock()
	p.srv.mu.unlock()
	assert open_held && queued == 0, 'a ping on a full queue was answered off the lock (queued ${queued}, open ${open_held})'
	t0 := time.sys_mono_now()
	for time.sys_mono_now() - t0 < 3_000_000_000 {
		p.srv.mu.lock()
		open := c.open
		p.srv.mu.unlock()
		if !open {
			break
		}
		time.sleep(2 * time.millisecond)
	}
	p.srv.mu.lock()
	closed := !c.open
	p.srv.mu.unlock()
	assert closed, 'the locked turn closes a connection whose outbound queue is full (wedged)'
	po_end(mut p)
}
