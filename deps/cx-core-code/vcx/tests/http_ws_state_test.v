module main

import net
import os
import time
import crypto.sha1
import encoding.base64
import testenv

// http_ws_state_test.v — cx-home/cx-core-code#148: [?receive from=<ws-conn> max=N
// deadline=ms] drains a held-open WebSocket in bounded batches, a deadline that
// lands inside a fragmented message loses nothing (the next receive finishes it),
// and [$http-client:ws-state $conn] reads open=, the peer's close= code and the
// pings/pongs consumed (heartbeats=). Before the fix: [?receive] refused a
// [ws-conn] (CXER0100), no ws-state, and the Close code was dropped.
//
// The scripted server: a ping, a text 'one', the first fragment of 'two' ('tw',
// fin=0), 900 ms of silence (the first 400 ms receive lapses inside the message),
// the last fragment ('o', fin=1), a pong, then Close 1001.
fn ws_frame(fin bool, opcode int, payload []u8) []u8 {
	mut b := []u8{}
	b << u8((if fin { 0x80 } else { 0 }) | opcode)
	b << u8(payload.len)
	b << payload
	return b
}

fn ws_peer(ch chan string) int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	l.set_accept_timeout(30 * time.second)
	spawn fn (mut l net.TcpListener, ch chan string) {
		mut c := l.accept() or {
			l.close() or {}
			ch <- 'no connection: ${err}'
			return
		}
		mut buf := []u8{len: 4096}
		mut head := ''
		for !head.contains('\r\n\r\n') {
			n := c.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			head += buf[..n].bytestr()
		}
		mut key := ''
		for line in head.split('\r\n') {
			if line.to_lower().starts_with('sec-websocket-key:') {
				key = line.all_after(':').trim_space()
			}
		}
		accept := base64.encode(sha1.sum((key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').bytes()))
		c.write_string('HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${accept}\r\n\r\n') or {}
		mut first := []u8{}
		first << ws_frame(true, 0x9, 'hb'.bytes())
		first << ws_frame(true, 0x1, 'one'.bytes())
		first << ws_frame(false, 0x1, 'tw'.bytes())
		c.write(first) or {}
		time.sleep(900 * time.millisecond)
		mut rest := []u8{}
		rest << ws_frame(true, 0x0, 'o'.bytes())
		rest << ws_frame(true, 0xA, 'hb2'.bytes())
		rest << ws_frame(true, 0x8, [u8(0x03), 0xE9]) // Close 1001
		c.write(rest) or {}
		time.sleep(300 * time.millisecond)
		c.close() or {}
		l.close() or {}
		ch <- 'done'
	}(mut l, ch)
	return int(port)
}

fn test_ws_receive_is_bounded_and_ws_state_reads_close_and_heartbeats() {
	cx := testenv.cx_bin()
	ch := chan string{cap: 1}
	port := ws_peer(ch)
	prog := "[?lib 'cx-stdlib/http-client' as=http] [?let [= \$c [\$http:ws-connect 'ws://127.0.0.1:${port}/s']] [= \$a [?receive from=\$c max=5 deadline=400]] [= \$s1 [\$http:ws-state \$c]] [= \$b [?receive from=\$c max=5 deadline=4000]] [= \$s2 [\$http:ws-state \$c]] ([\$count \$a], \$s1, [\$count \$b], \$s2)]"
	res := os.execute('${os.quoted_path(cx)} --allow-net=127.0.0.1 -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	peer := <-ch
	assert peer == 'done', peer
	// one whole message in the first batch (the cut 'tw' waits), the ping counted;
	// the second batch finishes 'two', counts the pong and ends at the Close 1001
	assert res.output.trim_space() == '(1, [ws-state open=true heartbeats=1], 1, [ws-state open=false close=1001 heartbeats=2])', res.output
}
