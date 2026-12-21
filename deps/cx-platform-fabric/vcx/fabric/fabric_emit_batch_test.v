module fabric

import code { NetHandle, bus_str, is_err_value, render_canonical, xsp_frame_octets }
import net
import store
import sync
import time

// cx-platform-fabric#11 (the rate rows with ten publishers: 32k events/s
// against NATS core's 320k, box-p r9x): every emit's turn was its own take of
// srv.mu — at NATS core's rate ten publishers' readers hand the lock to each
// other 320,000 times a second. A reader holds a scanned emit whose next
// frame is already buffered (fs_emit_batch_max at most) and runs the held
// turns, in order, under one take of the lock with the last of them
// (fs_emit_batch_locked); the turn of a frame that is no scanned emit runs
// after the emits read before it, and emits read before a frame that closes
// the connection still have their turns.

struct EbFrame {
	ftype   u8
	stream  u64
	payload string
}

struct EbClient {
mut:
	conn  &net.TcpConn
	carry []u8
	at    int
}

// frames — reads until `n` whole frames came or `ms` passed
fn (mut c EbClient) frames(n int, ms int) []EbFrame {
	c.conn.set_read_timeout(100 * time.millisecond)
	mut out := []EbFrame{}
	mut buf := []u8{len: 65536}
	t0 := time.sys_mono_now()
	for out.len < n && time.sys_mono_now() - t0 < i64(ms) * 1_000_000 {
		for c.carry.len - c.at >= 17 {
			b := c.at
			plen := (int(c.carry[b + 11]) << 8) | int(c.carry[b + 12])
			if c.carry.len - b < 17 + plen {
				break
			}
			mut l := 0
			for i in b + 13 + plen .. b + 17 + plen {
				l = (l << 8) | int(c.carry[i])
			}
			if c.carry.len - b < 17 + plen + l {
				break
			}
			mut stream := u64(0)
			for i in b + 2 .. b + 10 {
				stream = (stream << 8) | u64(c.carry[i])
			}
			out << EbFrame{
				ftype:   c.carry[b + 1]
				stream:  stream
				payload: c.carry[b + 17 + plen..b + 17 + plen + l].bytestr()
			}
			c.at += 17 + plen + l
			if out.len == n {
				return out
			}
		}
		rd := c.conn.read(mut buf) or { 0 }
		if rd > 0 {
			c.carry << buf[..rd]
		}
	}
	return out
}

fn eb_server(name string) &FabricServer {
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

fn eb_attach(mut srv FabricServer, id int) EbClient {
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
	return EbClient{
		conn: client
	}
}

fn eb_emit(stream int, i int) []u8 {
	return xsp_frame_octets(1, u64(stream), '', false, false, '[emit channel="bench/s" [value [m i="${i}"]]]'.bytes()) or {
		panic(err)
	}
}

// eb_pair — a server, a publishing client and a subscriber on bench/s; the subscription's id
fn eb_pair(name string) (&FabricServer, EbClient, EbClient, u64) {
	mut srv := eb_server(name)
	mut pubc := eb_attach(mut srv, 1)
	mut subc := eb_attach(mut srv, 2)
	subc.conn.write(xsp_frame_octets(1, 9, '', false, false, '[subscribe channel="bench/s" [pattern "m"]]'.bytes()) or {
		panic(err)
	}) or { panic(err) }
	r := subc.frames(1, 3000)
	assert r.len == 1 && r[0].ftype == 3, 'subscribe: ${r}'
	at := r[0].payload.index('id=') or { panic('no id: ${r[0].payload}') }
	return srv, pubc, subc, r[0].payload[at + 3..].u64()
}

fn test_a_bursts_emits_take_the_server_lock_once_a_batch_and_keep_their_order() {
	mut srv, mut pubc, mut subc, sid := eb_pair('f11-emit-batch-a')
	srv.mu.lock()
	before := srv.turn_locks
	srv.mu.unlock()
	n := 500
	mut burst := []u8{}
	for i in 0 .. n {
		burst << eb_emit(1000 + i, i)
	}
	pubc.conn.write(burst) or { panic(err) }
	replies := pubc.frames(n, 10000)
	assert replies.len == n, 'the publisher was answered ${replies.len} times for ${n} emits'
	for i, r in replies {
		assert r.ftype == 3 && r.stream == u64(1000 + i), 'reply ${i}: type ${r.ftype} stream ${r.stream}'
	}
	events := subc.frames(n, 10000)
	assert events.len == n, 'the subscriber received ${events.len} of ${n} events'
	for i, e in events {
		assert e.ftype == 2 && e.stream == sid && e.payload.contains("i='${i}'"), 'event ${i}: ${e.payload}'
	}
	srv.mu.lock()
	took := srv.turn_locks - before
	srv.mu.unlock()
	assert took <= n / 5, 'the reader took srv.mu ${took} times for a burst of ${n} emits'
	assert took >= n / fs_emit_batch_max, 'a batch held more than fs_emit_batch_max emits (${took} takes)'
}

fn test_a_frame_that_is_no_scanned_emit_has_its_turn_after_the_emits_read_before_it() {
	_, mut pubc, mut subc, _ := eb_pair('f11-emit-batch-b')
	mut burst := []u8{}
	for i in 0 .. 10 {
		burst << eb_emit(1000 + i, i)
	}
	burst << xsp_frame_octets(1, 7, '', false, false, '[read channel="bench/s"]'.bytes()) or { panic(err) }
	for i in 10 .. 20 {
		burst << eb_emit(1000 + i, i)
	}
	pubc.conn.write(burst) or { panic(err) }
	replies := pubc.frames(21, 5000)
	assert replies.len == 21
	mut order := []u64{}
	for r in replies {
		order << r.stream
	}
	mut want := []u64{}
	for i in 0 .. 10 {
		want << u64(1000 + i)
	}
	want << u64(7)
	for i in 10 .. 20 {
		want << u64(1000 + i)
	}
	assert order == want, 'the replies are not in the order of the requests'
	// the read saw the tenth emit's value: the emits before it had their turns first
	assert replies[10].payload.contains("i='9'"), 'read answered ${replies[10].payload}'
	assert subc.frames(20, 5000).len == 20
}

fn test_emits_read_before_a_frame_that_closes_the_connection_still_have_their_turns() {
	_, mut pubc, mut subc, _ := eb_pair('f11-emit-batch-c')
	mut burst := []u8{}
	for i in 0 .. 5 {
		burst << eb_emit(1000 + i, i)
	}
	mut bad := eb_emit(2000, 99)
	bad[0] = 9 // no XSP version: the reader closes the connection at this frame
	burst << bad
	pubc.conn.write(burst) or { panic(err) }
	events := subc.frames(5, 5000)
	assert events.len == 5, 'the subscriber received ${events.len} of the 5 emits read before the bad frame'
	assert subc.frames(1, 300).len == 0, 'the bad frame was delivered'
}
