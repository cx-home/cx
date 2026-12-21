module fabric

import code { NetHandle, bus_str, is_err_value, render_canonical, xsp_frame_octets, xsp_text_frame_bytes }
import net
import store
import sync
import time

// cx-platform-fabric#11 (the fan-out rows, one event at a time: p99 0.23 /
// 0.64 / 1.30 ms at 1 / 10 / 100 subscribers against NATS core's 0.16 / 0.16 /
// 0.58, box-p r9x): a paced event found every subscriber's writer parked, and
// its receipt waited on that thread's wake-up. A frame sent in a reader's turn
// with no other frame buffered behind it (FabricServer.inline_ok), to a
// connection whose writer is parked on an empty queue, goes on the socket
// from the sender — one send that does not wait, the stream id written into
// the copy it sends — and wakes nobody; in a burst, or to a connection with
// frames queued or in its writer's hands, it is queued for the writer as
// before, and so is what the kernel did not take.

struct IpPair {
mut:
	client &net.TcpConn
	c      &FsConn
}

fn ip_attach(mut srv FabricServer, id int, writer bool) IpPair {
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
	if writer {
		spawn fs_conn_writer(mut srv, mut c)
		ip_wait_idle(c)
	}
	return IpPair{
		client: client
		c:      c
	}
}

// ip_wait_idle — waits (at most 2 s) for the connection's writer to park
fn ip_wait_idle(c &FsConn) {
	t0 := time.sys_mono_now()
	for time.sys_mono_now() - t0 < 2_000_000_000 {
		mut cc := unsafe { c }
		cc.oq_mu.lock()
		idle := cc.oq_idle
		cc.oq_mu.unlock()
		if idle {
			return
		}
		time.sleep(100 * time.microsecond)
	}
	panic('the writer did not park')
}

// ip_read — reads `n` octets from the client end (at most 5 s)
fn ip_read(mut c net.TcpConn, n int) []u8 {
	c.set_read_timeout(100 * time.millisecond)
	mut got := []u8{cap: n}
	mut buf := []u8{len: 65536}
	t0 := time.sys_mono_now()
	for got.len < n && time.sys_mono_now() - t0 < 5_000_000_000 {
		rd := c.read(mut buf) or { 0 }
		if rd > 0 {
			got << buf[..rd]
		}
	}
	return got
}

fn ip_server() &FabricServer {
	return &FabricServer{
		mu: sync.new_mutex()
	}
}

fn test_a_paced_frame_to_a_parked_writers_connection_goes_on_the_socket_from_the_sender() {
	mut srv := ip_server()
	mut p := ip_attach(mut srv, 1, true)
	frame := xsp_text_frame_bytes('event', 0, bus_str('a value')) or { panic('encode') }
	want := xsp_text_frame_bytes('event', 7, bus_str('a value')) or { panic('encode') }
	srv.mu.lock()
	srv.inline_ok = true
	fs_send_stream_locked(mut srv, 1, frame, 7)
	srv.inline_ok = false
	srv.mu.unlock()
	assert ip_read(mut p.client, want.len) == want, 'the frame for stream 7'
	assert p.c.oq_inline == 1 && p.c.oq_wakes == 0 && p.c.out_writes == 0, 'inline ${p.c.oq_inline} wakes ${p.c.oq_wakes} writes ${p.c.out_writes}'
	assert frame[9] == 0, 'the frame every subscriber holds was written into'
	// not a paced frame (a burst, or a sender that is no reader's turn): the writer's, as before
	srv.mu.lock()
	fs_send_stream_locked(mut srv, 1, frame, 8)
	srv.mu.unlock()
	want8 := xsp_text_frame_bytes('event', 8, bus_str('a value')) or { panic('encode') }
	assert ip_read(mut p.client, want8.len) == want8
	assert p.c.oq_inline == 1 && p.c.oq_wakes == 1
	srv.mu.lock()
	fs_close_conn_locked(mut srv, 1)
	srv.mu.unlock()
}

fn test_a_paced_frame_behind_queued_frames_is_queued_behind_them() {
	mut srv := ip_server()
	// no writer runs: the connection is not idle, and what is queued stays
	mut p := ip_attach(mut srv, 1, false)
	srv.mu.lock()
	fs_send_locked(mut srv, 1, 'f0;'.bytes())
	srv.inline_ok = true
	fs_send_locked(mut srv, 1, 'f1;'.bytes())
	srv.inline_ok = false
	srv.mu.unlock()
	assert p.c.oq.len == 2 && p.c.oq_inline == 0
	spawn fs_conn_writer(mut srv, mut p.c)
	assert ip_read(mut p.client, 6).bytestr() == 'f0;f1;'
	// a connection with no socket queues as before
	srv.conns[2] = &FsConn{
		id:      2
		open:    true
		oq_idle: true
	}
	srv.mu.lock()
	srv.inline_ok = true
	fs_send_locked(mut srv, 2, 'f0;'.bytes())
	srv.inline_ok = false
	srv.mu.unlock()
	mut c2 := srv.conns[2] or { panic('no connection') }
	assert c2.oq.len == 1 && c2.oq_inline == 0
	srv.mu.lock()
	fs_close_conn_locked(mut srv, 1)
	srv.mu.unlock()
}

fn test_a_paced_frame_the_socket_has_no_room_for_never_holds_its_sender() {
	mut srv := ip_server()
	mut p := ip_attach(mut srv, 1, true)
	// the client reads nothing yet. An 8 MiB frame is more than a loopback
	// socket's buffer: the sender must come back at once (it holds srv.mu),
	// and the frame — or what the kernel did not take of it — is the writer's.
	big := xsp_frame_octets(2, 0, '', false, false, []u8{len: 8 * 1024 * 1024, init: u8(index % 251)}) or {
		panic(err)
	}
	mut want := fs_frame_for_stream(big, 9)
	t0 := time.sys_mono_now()
	srv.mu.lock()
	srv.inline_ok = true
	fs_send_stream_locked(mut srv, 1, big, 9)
	// a frame behind it in the same turn: queued behind the rest
	fs_send_locked(mut srv, 1, 'tail;'.bytes())
	srv.inline_ok = false
	srv.mu.unlock()
	assert time.sys_mono_now() - t0 < 1_000_000_000, 'the sender waited on the socket'
	want << 'tail;'.bytes()
	assert p.c.oq_inline == 0, 'the whole 8 MiB frame was taken by one send'
	got := ip_read(mut p.client, want.len)
	assert got.len == want.len, 'received ${got.len} of ${want.len} octets'
	assert got == want, 'the octets are not the frame and its follower in order'
	srv.mu.lock()
	fs_close_conn_locked(mut srv, 1)
	srv.mu.unlock()
}

fn test_paced_frames_to_a_peer_that_stops_reading_fill_its_socket_then_queue_in_order() {
	mut srv := ip_server()
	mut p := ip_attach(mut srv, 1, true)
	// 400 paced frames of 16 KiB (6.4 MiB) to a client that reads nothing:
	// the first go on the socket from the sender, then the buffer has no
	// room and the rest are the writer's; no send waits, no frame is lost
	// or out of order
	mut want := []u8{}
	t0 := time.sys_mono_now()
	for i in 0 .. 400 {
		f := xsp_frame_octets(2, 0, '', false, false, []u8{len: 16384, init: u8((index + i) % 251)}) or {
			panic(err)
		}
		srv.mu.lock()
		srv.inline_ok = true
		fs_send_stream_locked(mut srv, 1, f, i64(1000 + i))
		srv.inline_ok = false
		srv.mu.unlock()
		want << fs_frame_for_stream(f, i64(1000 + i))
	}
	assert time.sys_mono_now() - t0 < 2_000_000_000, 'a sender waited on the socket'
	assert p.c.oq_inline > 0, 'no frame went on the socket from the sender'
	assert p.c.oq_inline < 400, 'every frame fit a socket nobody reads'
	got := ip_read(mut p.client, want.len)
	assert got.len == want.len, 'received ${got.len} of ${want.len} octets'
	assert got == want, 'the frames are not in order'
	srv.mu.lock()
	fs_close_conn_locked(mut srv, 1)
	srv.mu.unlock()
}

fn test_events_sent_one_at_a_time_reach_an_idle_subscriber_with_no_wake_of_its_writer() {
	mut srv := ip_server()
	srv.cfg.grants['did:key:pub'] = [FabricGrant{
		action: 'publish'
		scope:  '*'
	}, FabricGrant{
		action: 'observe'
		scope:  '*'
	}]
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://f11-inline-paced'), bus_str('t')]) or {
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
		store_url:    'mem://f11-inline-paced'
	}
	mut pubp := ip_attach(mut srv, 1, true)
	mut subp := ip_attach(mut srv, 2, true)
	spawn fs_conn_reader(mut srv, mut pubp.c)
	spawn fs_conn_reader(mut srv, mut subp.c)
	// the subscriber subscribes; its reply is a paced frame too (written from its reader's turn)
	sreq := xsp_frame_octets(1, 9, '', false, false, '[subscribe channel="bench/s" [pattern "m"]]'.bytes()) or {
		panic(err)
	}
	subp.client.write(sreq) or { panic(err) }
	subp.client.set_read_timeout(2 * time.second)
	mut rb := []u8{len: 4096}
	rn := subp.client.read(mut rb) or { panic('no subscribe reply') }
	reply := rb[17..rn].bytestr()
	at := reply.index('id=') or { panic('no id: ${reply}') }
	sid := reply[at + 3..].i64()
	assert sid > 0 && subp.c.oq_inline == 1, 'subscribe reply: ${reply} (inline ${subp.c.oq_inline})'
	nt := render_canonical(code.bus_null())
	for i in 0 .. 20 {
		text := '[emit channel="bench/s" [value [m i="${i}"]]]'
		req := xsp_frame_octets(1, u64(100 + i), '', false, false, text.bytes()) or { panic(err) }
		pubp.client.write(req) or { panic(err) }
		pre := fs_pre_scan_emit(req, nt)
		assert pre.scanned
		ev := fs_frame_for_stream(pre.ev_frame, sid)
		assert ip_read(mut subp.client, ev.len) == ev, 'event ${i}'
		assert ip_read(mut pubp.client, pre.reply.len) == pre.reply, 'reply ${i}'
	}
	assert subp.c.oq_inline == 21 && subp.c.oq_wakes == 0, 'subscriber: inline ${subp.c.oq_inline} wakes ${subp.c.oq_wakes}'
	assert pubp.c.oq_inline == 20 && pubp.c.oq_wakes == 0, 'publisher: inline ${pubp.c.oq_inline} wakes ${pubp.c.oq_wakes}'
	srv.mu.lock()
	fs_close_conn_locked(mut srv, 1)
	fs_close_conn_locked(mut srv, 2)
	srv.mu.unlock()
}
