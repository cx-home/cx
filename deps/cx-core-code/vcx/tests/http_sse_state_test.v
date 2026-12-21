module main

import net
import os
import time
import testenv

// http_sse_state_test.v — cx-home/cx-core-code#147: after a [?receive] over an
// [sse-source] drains, the reader tells a clean close, a heartbeat-only window
// and a silent one apart with [$http-client:sse-state $src]; and a read deadline
// that lands inside a frame never delivers the partial lines as an event (the
// frame finishes on the next read). Before the fix: the first receive answered
// a third event with data='tw' (the cut frame), and sse-state did not exist.
//
// The scripted peer: a heartbeat, an event id=7 'one', then half a frame
// ('data: tw'), 900 ms of silence (the first receive's 400 ms deadline lapses
// inside it), the rest of the frame, a second heartbeat, then close.
fn sse_peer(ch chan string) int {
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
		c.write_string('HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-cache\r\n\r\n') or {}
		c.write_string(': hb\n\nid: 7\ndata: one\n\ndata: tw') or {}
		time.sleep(900 * time.millisecond)
		c.write_string('o\n\n: hb2\n\n') or {}
		time.sleep(200 * time.millisecond)
		c.close() or {}
		l.close() or {}
		ch <- 'done'
	}(mut l, ch)
	return int(port)
}

fn test_sse_state_tells_the_ends_of_a_drain_apart_and_a_cut_frame_waits() {
	cx := testenv.cx_bin()
	ch := chan string{cap: 1}
	port := sse_peer(ch)
	prog := "[?lib 'cx-stdlib/http-client' as=http] [?lib 'cx-stdlib/env' as=env] [?let [= \$src [\$http:sse-connect 'http://127.0.0.1:${port}/s']] [= \$a [?receive from=\$src max=5 deadline=400]] [= \$s1 [\$http:sse-state \$src]] [= \$b [?receive from=\$src max=5 deadline=4000]] [= \$s2 [\$http:sse-state \$src]] (\$a, \$s1, \$b, \$s2)]"
	res := os.execute('${os.quoted_path(cx)} --allow-net=127.0.0.1 -e ${os.quoted_path(prog)}')
	assert res.exit_code == 0, 'cx -e failed: ${res.output}'
	peer := <-ch
	assert peer == 'done', peer
	// the first drain: the event 'one' only (the cut frame is not an event); still open, one
	// heartbeat, the last id 7; the second drain finishes the cut frame whole; the peer closed:
	// open=false, the second heartbeat counted
	assert res.output.trim_space() == "(([event id='7' data=one]), [sse-state open=true heartbeats=1 last-event-id='7'], ([event data=two]), [sse-state open=false heartbeats=2 last-event-id='7'])", res.output
}

// cx-private#2008: in an executable [?receive] over an SSE source reaches the
// frame read through the http-client slot (eval_receive's g_http_receive),
// which cx build links for a closure that names the http client; the built
// OUT drains the same scripted peer exactly as `cx -e` does above.
fn test_a_built_executable_receives_over_an_sse_source_as_cx_does() {
	cx := testenv.cx_bin()
	ch := chan string{cap: 1}
	port := sse_peer(ch)
	prog := os.join_path(os.temp_dir(), 'cx_sse_build_${os.getpid()}.cx')
	out := os.join_path(os.temp_dir(), 'cx_sse_build_${os.getpid()}')
	defer {
		os.rm(prog) or {}
		os.rm(out) or {}
	}
	os.write_file(prog, "[?lib 'cx-stdlib/http-client' as=http] [?let [= \$src [\$http:sse-connect 'http://127.0.0.1:${port}/s']] [= \$a [?receive from=\$src max=5 deadline=400]] [= \$s1 [\$http:sse-state \$src]] [= \$b [?receive from=\$src max=5 deadline=4000]] [= \$s2 [\$http:sse-state \$src]] (\$a, \$s1, \$b, \$s2)]") or {
		panic(err)
	}
	b := os.execute('${os.quoted_path(cx)} build --allow-net=127.0.0.1 ${os.quoted_path(prog)} -o ${os.quoted_path(out)}')
	assert b.exit_code == 0, 'cx build failed: ${b.output}'
	res := os.execute(os.quoted_path(out))
	assert res.exit_code == 0, 'OUT failed: ${res.output}'
	peer := <-ch
	assert peer == 'done', peer
	assert res.output.trim_space() == "(([event id='7' data=one]), [sse-state open=true heartbeats=1 last-event-id='7'], ([event data=two]), [sse-state open=false heartbeats=2 last-event-id='7'])", res.output
}
