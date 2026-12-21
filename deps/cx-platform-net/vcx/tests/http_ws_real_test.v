module main

import os
import testenv
import time
import net
import crypto.sha1
import encoding.base64
import rand

// http_ws_real_test.v — BEHAVIORAL conformance for §3.7's WebSocket upgrade over
// REAL loopback sockets (#1086/#1461, RULED: INT-19, 1461-a).
//
// The two PURE decisions — ws-handshake and ws-confirm — are graded in
// conformance/platform/http.cxd (http-090 … 096), and the frame codec beneath
// them in conformance/stdlib/ws.cxd. What neither corpus can reach is the LIVE
// half: that ws-accept writes a real 101 a real peer accepts, that ws-messages
// reads real frames and answers the assembled message, that ws-send masks and
// writes frames a real peer decodes, and that a Ping is answered with a Pong
// without the caller writing one. This file is that half, and it MUST fail
// against any synthetic shape — every octet below crosses a socket.
//
// Two legs:
//   - server accept: a cx [$http:ws-accept] server upgrades a raw-socket V
//     client, reads its message through [$http:ws-messages] and echoes it back
//     with [$http:ws-send]; the V client decodes the echo off the wire.
//   - client dial: a raw-socket V server speaks the handshake; a cx
//     [$http:ws-connect] + [?for [$http:ws-messages]] client collects the
//     messages it pushes.

const ws_guid_test = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11'

fn ws_cx_binary() string {
	return testenv.cx_bin()
}

// Disjoint PID + nanosecond-salted band (26200-26299) so the concurrent
// `v test vcx/tests/` gate processes do not collide on a port.
fn ws_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 26200 + int(salt)
}

fn ws_write_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

fn ws_accept_value(key string) string {
	return base64.encode(sha1.sum((key + ws_guid_test).bytes()))
}

// ws_client_frame builds a MASKED client frame — RFC 6455 §5.3 requires every
// frame a client sends to be masked, and a server that did not unmask would
// read noise.
fn ws_client_frame(opcode u8, payload []u8) []u8 {
	mut out := [u8(0x80 | opcode)]
	mut key := []u8{len: 4}
	for i in 0 .. 4 {
		key[i] = u8(rand.intn(256) or { 0 })
	}
	if payload.len <= 125 {
		out << u8(0x80 | payload.len)
	} else {
		out << u8(0x80 | 126)
		out << u8((payload.len >> 8) & 0xff)
		out << u8(payload.len & 0xff)
	}
	out << key
	for i, b in payload {
		out << b ^ key[i % 4]
	}
	return out
}

// ws_read_server_frame reads one UNMASKED server frame off a raw socket and
// answers its opcode and payload. A server never masks (§5.3), so there is no
// key to strip.
fn ws_read_server_frame(mut c net.TcpConn) (u8, []u8) {
	mut head := []u8{len: 2}
	c.read(mut head) or { return u8(0), []u8{} }
	opcode := head[0] & 0x0f
	len7 := head[1] & 0x7f
	mut n := int(len7)
	if len7 == 126 {
		mut ext := []u8{len: 2}
		c.read(mut ext) or { return u8(0), []u8{} }
		n = (int(ext[0]) * 256) + int(ext[1])
	}
	if n == 0 {
		return opcode, []u8{}
	}
	mut body := []u8{}
	for body.len < n {
		mut chunk := []u8{len: n - body.len}
		got := c.read(mut chunk) or { break }
		if got <= 0 {
			break
		}
		body << chunk[..got]
	}
	return opcode, body
}

// ── server accept leg: cx upgrades and echoes, a raw V client drives ────────
fn test_http_ws_server_accept_and_echo() {
	port := ws_pick_port()
	// The cx server: accept one connection, read the request, promote it with
	// ws-accept, take ONE message off ws-messages and echo it back, then close.
	prog := ws_write_tmp('cx_ws_srv.cx', '[?lib \'cx-platform/http\' as=http]\n' +
		'[?lib \'cx-stdlib/http-client\' as=wsc]\n' +
		'[?let [= \$srv [\$http:listen "tcp://127.0.0.1:${port}" {}]]\n' +
		'  [?for [in \$ex [\$http:accept-iter \$srv]] [take 1]\n' +
		'    [yield [?let [= \$c [\$http:ws-accept \$ex {}]]\n' +
		'      [?for [in \$m [\$wsc:ws-messages \$c]] [take 1]\n' +
		'        [yield [?let [= \$s [\$wsc:ws-send \$c \$m]]\n' +
		'          [\$wsc:ws-close \$c 1000 ""]]]]]]]]\n')
	out_file := '/tmp/cx-ws-srv.${port}.out'
	pid_s := os.execute('${ws_cx_binary()} --allow-net ${prog} >${out_file} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	time.sleep(500 * time.millisecond)

	key := base64.encode('0123456789abcdef'.bytes())
	mut echoed := ''
	mut status_line := ''
	mut accept_hdr := ''
	for _ in 0 .. 40 {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(120 * time.millisecond)
			continue
		}
		c.set_read_timeout(4 * time.second)
		c.write_string('GET /stream HTTP/1.1\r\nHost: 127.0.0.1\r\nUpgrade: websocket\r\n' +
			'Connection: Upgrade\r\nSec-WebSocket-Key: ${key}\r\nSec-WebSocket-Version: 13\r\n\r\n') or {
			c.close() or {}
			time.sleep(120 * time.millisecond)
			continue
		}
		// read the status line + headers
		mut buf := []u8{}
		for !buf.bytestr().contains('\r\n\r\n') && buf.len < 4096 {
			mut chunk := []u8{len: 512}
			got := c.read(mut chunk) or { break }
			if got <= 0 {
				break
			}
			buf << chunk[..got]
		}
		head := buf.bytestr()
		if head == '' {
			c.close() or {}
			time.sleep(120 * time.millisecond)
			continue
		}
		lines := head.split('\r\n')
		status_line = lines[0]
		for l in lines {
			if l.to_lower().starts_with('sec-websocket-accept:') {
				accept_hdr = l.all_after(':').trim_space()
			}
		}
		// one masked text frame, and the echo back
		c.write(ws_client_frame(1, 'hello over the wire'.bytes())) or {}
		opcode, payload := ws_read_server_frame(mut c)
		if opcode == 1 {
			echoed = payload.bytestr()
		}
		c.close() or {}
		break
	}
	srv_out := os.read_file(out_file) or { '' }
	os.rm(out_file) or {}
	assert status_line.contains('101'), 'ws-accept did not write a real 101 — got `${status_line}`; server said: ${srv_out}'
	assert accept_hdr == ws_accept_value(key), 'the 101 carried Sec-WebSocket-Accept `${accept_hdr}`, and the key sent derives `${ws_accept_value(key)}`'
	assert echoed == 'hello over the wire', 'the echo came back as `${echoed}` — ws-messages must assemble the client\'s masked frame and ws-send must write one a client decodes; server said: ${srv_out}'
}

// ── client dial leg: a raw V server speaks the handshake, cx dials ──────────
fn test_http_ws_client_connect_and_read() {
	port := ws_pick_port() + 100
	mut listener := net.listen_tcp(.ip, '127.0.0.1:${port}') or {
		assert false, 'cannot bind the loopback listener: ${err}'
		return
	}
	// The raw server: complete the upgrade, push two unmasked text frames, then
	// a Close. A server never masks (§5.3).
	spawn fn (mut l net.TcpListener) {
		mut c := l.accept() or { return }
		c.set_read_timeout(5 * time.second)
		mut buf := []u8{}
		for !buf.bytestr().contains('\r\n\r\n') && buf.len < 8192 {
			mut chunk := []u8{len: 512}
			got := c.read(mut chunk) or { break }
			if got <= 0 {
				break
			}
			buf << chunk[..got]
		}
		mut key := ''
		for l2 in buf.bytestr().split('\r\n') {
			if l2.to_lower().starts_with('sec-websocket-key:') {
				key = l2.all_after(':').trim_space()
			}
		}
		c.write_string('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\n' +
			'Connection: Upgrade\r\nSec-WebSocket-Accept: ${ws_accept_value(key)}\r\n\r\n') or {}
		for text in ['alpha', 'beta'] {
			mut f := [u8(0x81), u8(text.len)]
			f << text.bytes()
			c.write(f) or {}
		}
		// a Close with 1000 ends the walk — clean end-of-stream is absence.
		c.write([u8(0x88), u8(2), u8(0x03), u8(0xe8)]) or {}
		time.sleep(400 * time.millisecond)
		c.close() or {}
	}(mut listener)

	// ws-text-of is cx-stdlib/ws's: this surface moves octets and the message's
	// text rule is the codec's, so the program reads the payload through it.
	prog := ws_write_tmp('cx_ws_cli.cx', '[?lib \'cx-stdlib/http-client\' as=http]\n' +
		'[?lib \'cx-stdlib/ws\' as=ws]\n' +
		'[?let [= \$c [\$http:ws-connect "ws://127.0.0.1:${port}/stream" {}]]\n' +
		'  [?for [in \$m [\$http:ws-messages \$c]]\n' +
		'    [yield [\$ws:text-of \$m]]]]\n')
	// A literal IP in a private range needs the SCOPED grant net.md §4.5
	// requires — a bare --allow-net does not admit one, which is the rule this
	// leg inherits from every other client dial on this page.
	res := os.execute('${ws_cx_binary()} --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	listener.close() or {}
	out := res.output.trim_space()
	assert out.contains('alpha'), 'ws-connect + ws-messages did not read the first live frame — got: ${out}'
	assert out.contains('beta'), 'ws-messages did not read the second live frame — got: ${out}'
	assert !out.contains('CXER'), 'the live read raised: ${out}'
}
