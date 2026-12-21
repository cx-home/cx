module fabric

import cx
import code { NetHandle, bus_str, is_err_value, render_canonical, xsp_frame_octets }
import net
import store
import sync
import time

// cx-platform-fabric#11: the transient plane end to end in one process — a
// fabric server over a mem:// mount, one publishing connection and three
// subscribers, each a loopback TCP pair with the daemon's own reader and
// writer threads (fs_conn_reader / fs_conn_writer). A burst of emits, every
// other one of the scan's shape (fs_pre_scan_emit) and the rest the general
// path's, reaches every subscriber once, in order, on the subscriber's own
// stream, as the canonical text the general path renders; the publisher is
// answered once an emit, in order.

struct EeFrame {
	ftype   u8
	stream  u64
	payload string
}

struct EeClient {
mut:
	conn  &net.TcpConn
	carry []u8
	at    int
}

// frames — reads until `n` whole frames came or 10 s passed
fn (mut c EeClient) frames(n int) []EeFrame {
	return c.frames_within(n, 10000)
}

// frames_within — reads until `n` whole frames came or `ms` passed
fn (mut c EeClient) frames_within(n int, ms int) []EeFrame {
	c.conn.set_read_timeout(100 * time.millisecond)
	mut out := []EeFrame{}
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
			out << EeFrame{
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

fn (mut c EeClient) request(stream u64, text string) {
	c.conn.write(xsp_frame_octets(1, stream, '', false, false, text.bytes()) or { panic(err) }) or {
		panic(err)
	}
}

fn ee_server() &FabricServer {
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
	jn := store.journal_stdlib_builtin('journal-open', [bus_str('mem://f11-emit-e2e'), bus_str('t')]) or {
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
		store_url:    'mem://f11-emit-e2e'
	}
	return srv
}

// ee_attach — connection `id` of `srv` as one end of a loopback pair, its
// reader and writer running; the client end
fn ee_attach(mut srv FabricServer, id int) EeClient {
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
	return EeClient{
		conn: client
	}
}

// ee_value — event i's value text as the publisher writes it, and the event
// payload every subscriber is sent for it (the general path's render)
fn ee_value(i int) (string, string) {
	text := if i % 2 == 0 {
		'[m i="${i}" p="${'x'.repeat(1024)}" note="event ${i}"]'
	} else {
		'[m i=${i} [n at="${i}"] "text ${i}"]'
	}
	doc := cx.parse(text) or { panic(err) }
	return text, render_canonical(fs_event_payload('bench/s', 0, doc.elements[0]))
}

fn test_a_burst_of_emits_reaches_every_subscriber_once_in_order_as_the_general_path_renders_it() {
	mut srv := ee_server()
	mut pubc := ee_attach(mut srv, 1)
	mut subs := []EeClient{}
	mut ids := []u64{}
	for k in 0 .. 3 {
		mut s := ee_attach(mut srv, 2 + k)
		s.request(9, '[subscribe channel="bench/s" [pattern "m"]]')
		r := s.frames(1)
		assert r.len == 1 && r[0].ftype == 3, 'subscribe: ${r}'
		at := r[0].payload.index('id=') or { panic('no id: ${r[0].payload}') }
		ids << r[0].payload[at + 3..].u64()
		subs << s
	}
	assert ids.len == 3 && ids[0] != ids[1] && ids[1] != ids[2] && ids[0] > 0
	n := 600
	mut burst := []u8{}
	mut want := []string{}
	for i in 0 .. n {
		text, ev := ee_value(i)
		want << ev
		burst << xsp_frame_octets(1, u64(1000 + i), '', false, false, '[emit channel="bench/s" [value ${text}]]'.bytes()) or {
			panic(err)
		}
	}
	// the even emits are the scan's, the odd ones the general path's
	nt := render_canonical(code.bus_null())
	t0, _ := ee_value(0)
	t1, _ := ee_value(1)
	assert fs_pre_scan_emit(xsp_frame_octets(1, 1, '', false, false, '[emit channel="bench/s" [value ${t0}]]'.bytes()) or {
		panic(err)
	}, nt).scanned
	assert !fs_pre_scan_emit(xsp_frame_octets(1, 1, '', false, false, '[emit channel="bench/s" [value ${t1}]]'.bytes()) or {
		panic(err)
	}, nt).scanned
	pubc.conn.write(burst) or { panic(err) }
	replies := pubc.frames(n)
	assert replies.len == n, 'the publisher was answered ${replies.len} times for ${n} emits'
	for i, r in replies {
		assert r.ftype == 3 && r.stream == u64(1000 + i) && r.payload == nt, 'reply ${i}: ${r.ftype} ${r.stream} ${r.payload}'
	}
	for k in 0 .. 3 {
		got := subs[k].frames(n)
		assert got.len == n, 'subscriber ${k} received ${got.len} of ${n} events'
		for i, f in got {
			assert f.ftype == 2 && f.stream == ids[k], 'subscriber ${k} event ${i}: type ${f.ftype} stream ${f.stream}'
			assert f.payload == want[i], 'subscriber ${k} event ${i}'
		}
		// nothing more: no event twice
		assert subs[k].frames_within(1, 300).len == 0, 'subscriber ${k} was sent an event more'
	}
	// the channel's latest value is the last emit's
	pubc.request(7, '[read channel="bench/s"]')
	rd := pubc.frames(1)
	_, last := ee_value(n - 1)
	assert rd.len == 1 && rd[0].ftype == 3
	assert last.contains(rd[0].payload), 'read answers ${rd[0].payload}'
	srv.mu.lock()
	for id in [1, 2, 3, 4] {
		fs_close_conn_locked(mut srv, id)
	}
	srv.mu.unlock()
}
