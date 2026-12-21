module main

import net
import os
import time
import testenv

// http_sse_close_test.v — cx-home/cx-core-code#149: closing a server-side
// [sse-stream] with [$http-client:close $s] ends the response — the peer reads
// end-of-stream, a send-event after the close is CXER4544, and a second close is
// the idempotent no-op §2.1 promises. Before the fix the close returned null and
// did nothing: the peer received BOTH events and never saw the stream end
// (reset only at process exit), send-after-close answered null.

fn free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	l.close() or {}
	return int(port)
}

fn test_closing_an_sse_stream_ends_the_response() {
	port := free_port()
	prog := "[?lib 'cx-platform/http' as=http] [?lib 'cx-stdlib/http-client' as=hc] [?let [= \$srv [\$http:listen 'tcp://127.0.0.1:${port}']] [?for [in \$ex [\$http:accept-iter \$srv]] [take 1] [yield [?let [= \$s [\$http:sse \$ex {keep-alive: '0s'}]] [= \$a [\$http:send-event \$s [event id='1' data='1']]] [= \$c [\$hc:close \$s]] [= \$c2 [\$hc:close \$s]] [= \$b [?match [\$http:send-event \$s [event id='2' data='2']] [case [err code=\$e] \$e] [else 'sent']]] [r [send-after-close \$b] [close \$c] [close-again \$c2]]]]]]"
	mut p := os.new_process(testenv.cx_bin())
	p.set_args(['--allow-net=127.0.0.1', '-e', prog])
	p.set_redirect_stdio()
	p.run()
	defer {
		if p.is_alive() {
			p.signal_kill()
		}
		p.close()
	}
	// the server binds asynchronously: dial until it answers
	mut c := &net.TcpConn(unsafe { nil })
	deadline := time.now().add(20 * time.second)
	for {
		c = net.dial_tcp('127.0.0.1:${port}') or {
			assert time.now() < deadline, 'the cx server never listened on ${port}: ${p.stderr_slurp()}'
			time.sleep(50 * time.millisecond)
			continue
		}
		break
	}
	c.write_string('GET /feed HTTP/1.1\r\nHost: 127.0.0.1\r\nAccept: text/event-stream\r\n\r\n') or {
		panic(err)
	}
	c.set_read_timeout(8 * time.second)
	mut body := ''
	mut eof := false
	mut buf := []u8{len: 4096}
	for {
		n := c.read(mut buf) or {
			// a timeout is not an end-of-stream; a reset or EOF error is
			eof = !err.msg().contains('timed out') && err.code() != net.err_timed_out_code
			break
		}
		if n <= 0 {
			eof = true
			break
		}
		body += buf[..n].bytestr()
	}
	c.close() or {}
	assert eof, 'the peer never read end-of-stream after the close; got: ${body}'
	assert body.contains('data: 1'), body
	assert !body.contains('data: 2'), 'an event after the close reached the peer: ${body}'
	p.wait()
	out := p.stdout_slurp()
	assert p.code == 0, '${out} ${p.stderr_slurp()}'
	assert out.contains('send-after-close') && out.contains('CXER4544'), out
	assert out.contains('[close null]') && out.contains('[close-again null]'), out
}
