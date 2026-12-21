module fabric

import code { NetHandle, bus_str, is_err_value, render_canonical, xsp_frame_octets }
import net
import store
import sync
import time

// cx-platform-fabric#11 (the rate rows with ten publishers, box-p r2x: the
// daemon's resident set peaked at 263 MB with batched emit turns against NATS
// core's 34): a daemon that reads its publishers faster than its subscribers
// take their events moves the backlog into its own queues. A reader whose
// turn sent to a connection that is far behind (fs_lead_bytes queued and in
// its writer's hands) waits for it to come under half of that, at most
// fs_lead_wait_ns (fs_wait_lead); a connection still behind when the wait
// runs out is slow, and nobody waits for it for fs_lead_skip_ns — a
// subscriber that reads nothing never holds a publisher.

fn lb_conn(queued int) &FsConn {
	return &FsConn{
		id:       1
		open:     true
		oq_bytes: queued
	}
}

fn lb_drain_after(mut c FsConn, us int, to int) {
	time.sleep(us * time.microsecond)
	c.oq_mu.lock()
	c.oq_bytes = to
	c.oq_mu.unlock()
}

fn test_a_reader_waits_for_a_connection_far_behind_until_it_is_under_half_the_bound() {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	// under the bound: no wait
	mut near := lb_conn(fs_lead_bytes)
	t0 := time.sys_mono_now()
	fs_wait_lead(mut srv, mut near)
	assert time.sys_mono_now() - t0 < 500_000, 'a connection at the bound was waited for'
	assert srv.lead_peak == 0
	// far behind, and its writer drains it: the wait ends when it is under half the bound
	mut far := lb_conn(4 * fs_lead_bytes)
	th := spawn lb_drain_after(mut far, 300, fs_lead_bytes / 4)
	t1 := time.sys_mono_now()
	fs_wait_lead(mut srv, mut far)
	waited := time.sys_mono_now() - t1
	th.wait()
	assert far.oq_bytes == fs_lead_bytes / 4, 'the wait ended before the connection drained'
	assert waited >= 200_000, 'no wait for a connection four times the bound behind (${waited} ns)'
	assert far.lead_skip_until == 0, 'a connection that drained was marked slow'
	assert srv.lead_peak == 4 * fs_lead_bytes
}

fn test_a_connection_still_behind_when_the_wait_runs_out_is_not_waited_for_again_for_a_while() {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	mut stuck := lb_conn(4 * fs_lead_bytes)
	t0 := time.sys_mono_now()
	fs_wait_lead(mut srv, mut stuck)
	first := time.sys_mono_now() - t0
	assert first >= fs_lead_wait_ns, 'the wait ended early (${first} ns) on a connection that never drained'
	assert first < 50 * fs_lead_wait_ns, 'the wait ran ${first} ns'
	assert stuck.lead_skip_until > time.sys_mono_now(), 'a wait that ran out did not mark the connection slow'
	t1 := time.sys_mono_now()
	fs_wait_lead(mut srv, mut stuck)
	assert time.sys_mono_now() - t1 < fs_lead_wait_ns / 2, 'a slow connection was waited for again at once'
	// a closed connection is not waited for
	mut closed := lb_conn(4 * fs_lead_bytes)
	closed.oq_closed = true
	t2 := time.sys_mono_now()
	fs_wait_lead(mut srv, mut closed)
	assert time.sys_mono_now() - t2 < fs_lead_wait_ns / 2
}

struct LbClient {
mut:
	conn &net.TcpConn
}

fn lb_server(name string) &FabricServer {
	mut srv := &FabricServer{
		mu: sync.new_mutex()
	}
	srv.cfg.grants['did:key:pub'] = [FabricGrant{
		action: 'publish'
		scope:  '*'
	}, FabricGrant{
		action: 'observe'
		scope:  '*'
	}]
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://${name}'), bus_str('t')]) or {
		panic('journal-open unavailable')
	}
	assert !is_err_value(jn), render_canonical(jn)
	fb := fabric_open([jn])
	assert !is_err_value(fb), render_canonical(fb)
	srv.mounts['t'] = &FsMount{
		name:         'main'
		tenant:       't'
		journal_elem: jn
		fab_elem:     fb
		store_url:    'mem://${name}'
	}
	return srv
}

fn lb_attach(mut srv FabricServer, id int) LbClient {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	addr := l.addr() or { panic(err) }
	mut client := net.dial_tcp(addr.str()) or { panic(err) }
	mut side := l.accept() or { panic(err) }
	mut c := &FsConn{
		id:          id
		open:        true
		established: true
		principal:   'did:key:pub'
		tenant:      't'
		handle:      &NetHandle{
			kind:             'socket'
			transport:        'tcp'
			is_open:          true
			conn:             side
			read_deadline_ms: 1000
		}
	}
	srv.mu.lock()
	srv.conns[id] = c
	srv.mu.unlock()
	spawn fs_conn_writer(mut srv, mut c)
	spawn fs_conn_reader(mut srv, mut c)
	return LbClient{
		conn: client
	}
}

// lb_take — reads from the client end until `n` octets came or `ms` passed; the octets read
fn lb_take(mut c net.TcpConn, n int, ms int) int {
	c.set_read_timeout(50 * time.millisecond)
	mut got := 0
	mut buf := []u8{len: 262144}
	t0 := time.sys_mono_now()
	for got < n && time.sys_mono_now() - t0 < i64(ms) * 1_000_000 {
		rd := c.read(mut buf) or { 0 }
		if rd > 0 {
			got += rd
		}
	}
	return got
}

fn lb_take_bg(mut c net.TcpConn, n int, ms int, mut out []int) {
	out[0] = lb_take(mut c, n, ms)
}

// lb_burst — a server with a publisher and a subscriber on bench/s, and a
// burst of `n` emits of 1 KB; the event frame's and the reply frame's length
fn lb_burst(name string, n int) (&FabricServer, LbClient, LbClient, []u8, int, int) {
	mut srv := lb_server(name)
	mut pubc := lb_attach(mut srv, 1)
	mut subc := lb_attach(mut srv, 2)
	subc.conn.write(xsp_frame_octets(1, 9, '', false, false, '[subscribe channel="bench/s" [pattern "m"]]'.bytes()) or {
		panic(err)
	}) or { panic(err) }
	subc.conn.set_read_timeout(3 * time.second)
	mut rb := []u8{len: 4096}
	rn := subc.conn.read(mut rb) or { panic('no subscribe reply') }
	assert rn > 17 && rb[1] == 3
	nt := render_canonical(code.bus_null())
	mut burst := []u8{}
	mut ev_len := 0
	mut reply_len := 0
	for i in 0 .. n {
		// a fixed-width event number: every frame the same length
		req := xsp_frame_octets(1, u64(100000 + i), '', false, false, '[emit channel="bench/s" [value [m i="${100000 +
			i}" p="${'x'.repeat(1024)}"]]]'.bytes()) or { panic(err) }
		if i == 0 {
			pre := fs_pre_scan_emit(req, nt)
			assert pre.scanned
			ev_len = pre.ev_frame.len
			reply_len = pre.reply.len
		}
		burst << req
	}
	return srv, pubc, subc, burst, ev_len, reply_len
}

fn test_a_subscriber_that_reads_nothing_never_holds_its_publisher() {
	n := 3000
	_, mut pubc, _, burst, _, reply_len := lb_burst('f11-lead-bound-a', n)
	t0 := time.sys_mono_now()
	mut got := [0]
	th := spawn lb_take_bg(mut pubc.conn, n * reply_len, 8000, mut got)
	pubc.conn.write(burst) or { panic(err) }
	th.wait()
	took := (time.sys_mono_now() - t0) / 1_000_000
	assert got[0] == n * reply_len, 'the publisher was answered ${got[0] / reply_len} times for ${n} emits in ${took} ms'
	assert took < 4000, 'a subscriber that reads nothing held the publisher ${took} ms'
}

fn test_a_subscriber_that_keeps_reading_is_not_run_far_ahead_of_and_receives_every_event() {
	n := 20000
	mut srv, mut pubc, mut subc, burst, ev_len, reply_len := lb_burst('f11-lead-bound-b', n)
	mut replies := [0]
	mut events := [0]
	tr := spawn lb_take_bg(mut pubc.conn, n * reply_len, 20000, mut replies)
	te := spawn lb_take_bg(mut subc.conn, n * ev_len, 20000, mut events)
	pubc.conn.write(burst) or { panic(err) }
	tr.wait()
	te.wait()
	assert replies[0] == n * reply_len, 'replies: ${replies[0] / reply_len} of ${n}'
	assert events[0] == n * ev_len, 'events: ${events[0] / ev_len} of ${n}'
	// whenever the reader began a wait, the subscriber was at most the bound
	// and one turn's sends behind (a batch of fs_emit_batch_max emits)
	assert srv.lead_peak <= fs_lead_bytes + (fs_emit_batch_max + 1) * ev_len, 'the subscriber was ${srv.lead_peak} octets behind at a wait'
}
