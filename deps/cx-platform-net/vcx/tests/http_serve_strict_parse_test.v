module main

import net
import os
import testenv
import time

// cx-platform-net#16 (cx-private#1919): `$http:serve`'s HTTP/1.1 request reader
// is strict about the shapes a proxy and a server can read differently
// (request smuggling, RFC 9112 §2.2, §5.2, §6.1, §6.3, §7.1). Each refused
// shape is answered 400 CXER0160 and the connection closes; it used to be
// served (framed by Content-Length, a bare LF read as a line end) or left with
// no answer. The valid shapes beside them still answer 200 with the body read
// right: a leading CRLF before the request-line, and Transfer-Encoding across
// two lines (`deflate` then `chunked`) whose chunked body used to be dropped.
// The cases are llhttp's (nodejs/llhttp test/request, cx-examples
// conformance/llhttp), one connection each.

// its own band, 31500-31599: 28900's is http_umbrella_test's and the IMAP
// suite's, and a collision there refused this test's first dial once.
fn sp_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 31500 + int(salt)
}

fn sp_program(port int) string {
	return "[?lib 'cx-platform/http' as=http]
[?lib 'cx-stdlib/strings' as=str]
[?def echo (\$req) [response status=200 [body [\$str:join ([\$string \$req@method], [\$string \$req@path], [?else [\$string \$req/body/text()] '']) '|']]]]
[\$http:serve 'tcp://127.0.0.1:${port}' \$echo {block: true}]
"
}

fn C.recv(int, voidptr, usize, int) isize

fn C.send(int, voidptr, usize, int) isize

fn C.shutdown(int, int) int

// sp_exchange sends `req` on a fresh connection, half-closes it, and answers
// what came back before the server closed (or the timeout lapsed).
fn sp_exchange(port int, req string) string {
	mut c := net.dial_tcp('127.0.0.1:${port}') or { return 'dial refused: ${err}' }
	c.set_blocking(false) or {}
	fd := c.sock.handle
	assert C.send(fd, req.str, req.len, 0) == req.len
	C.shutdown(fd, 1)
	mut buf := []u8{len: 4096}
	mut got := []u8{}
	deadline := time.now().add(3 * time.second)
	for time.now() < deadline {
		n := C.recv(fd, buf.data, usize(buf.len), 0)
		if n > 0 {
			got << buf[..int(n)]
			continue
		}
		if n == 0 {
			break
		}
		time.sleep(5 * time.millisecond)
	}
	c.close() or {}
	return got.bytestr()
}

struct SpCase {
	name string
	req  string
	want string // '' = refused (400); otherwise the 200 body
}

const sp_cases = [
	// refused: the smuggling shapes
	SpCase{'CL.TE: Transfer-Encoding beside Content-Length', 'POST /p HTTP/1.1\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n0\r\n\r\n', ''},
	SpCase{'empty Transfer-Encoding beside Content-Length', 'POST /first HTTP/1.1\r\nTransfer-Encoding:\r\nContent-Length: 5\r\n\r\nhello', ''},
	SpCase{'chunked not the final coding', 'POST /p HTTP/1.1\r\nTransfer-Encoding: chunked, deflate\r\n\r\nWorld', ''},
	SpCase{'chunkedchunked', 'POST /p HTTP/1.1\r\nTransfer-Encoding: chunkedchunked\r\n\r\n5\r\nWorld\r\n0\r\n\r\n', ''},
	SpCase{'an unknown transfer coding', 'PUT /url HTTP/1.1\r\nTransfer-Encoding: pigeons\r\n\r\n', ''},
	SpCase{'an empty Content-Length', 'POST / HTTP/1.1\r\nContent-Length:\r\n\r\n', ''},
	SpCase{'a signed Content-Length', 'POST / HTTP/1.1\r\nContent-Length: +5\r\n\r\nhello', ''},
	SpCase{'a bare LF between fields', 'GET / HTTP/1.1\r\nHost: localhost\r\nDummy: x\nContent-Length: 23\r\n\r\nGET / HTTP/1.1\r\nDummy: GET /admin HTTP/1.1\r\nHost: localhost\r\n\r\n', ''},
	SpCase{'a bare LF ending the head', 'GET / HTTP/1.1\r\nHost: a\r\n\n', ''},
	SpCase{'whitespace before a field line', 'POST /hello HTTP/1.1\r\nHost: localhost\r\nFoo: bar\r\n Content-Length: 38\r\n\r\nGET /bye HTTP/1.1\r\nHost: localhost\r\n\r\n', ''},
	SpCase{'raw UTF-8 in the request-target', 'GET /\xce\xb4\xc2\xb6/pope HTTP/1.1\r\nHost: a\r\n\r\n', ''},
	SpCase{'a space after the chunk size', 'PUT /url HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\na \r\n0123456789\r\n0\r\n\r\n', ''},
	SpCase{'a chunk extension with no name', 'POST /p HTTP/1.1\r\nTransfer-encoding: chunked\r\n\r\n2;\r\naa\r\n0\r\n\r\n', ''},
	SpCase{'a chunk size line broken by a lone CR', 'GET / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n5\r\r;ABCD\r\n34\r\nE\r\n0\r\n\r\n', ''},
	// accepted, and read right
	SpCase{'a CRLF before the request-line', '\r\nGET /test HTTP/1.1\r\n\r\n', 'GET|/test|'},
	SpCase{'Transfer-Encoding over two lines, chunked last', 'POST /two HTTP/1.1\r\nTransfer-Encoding: deflate\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nWorld\r\n0\r\n\r\n', 'POST|/two|World'},
	SpCase{'chunk extensions with a name, a token and a quoted value', 'POST /ext HTTP/1.1\r\nTransfer-Encoding: chunked\r\n\r\n5;a\r\nhello\r\n6 ;b=c ; d="x y"\r\n world\r\n0\r\n\r\n', 'POST|/ext|hello world'},
	SpCase{'a plain Content-Length body', 'POST /cl HTTP/1.1\r\nContent-Length: 5\r\n\r\nhello', 'POST|/cl|hello'},
	SpCase{'repeated identical Content-Length', 'POST /cl2 HTTP/1.1\r\nContent-Length: 5\r\nContent-Length: 5\r\n\r\nhello', 'POST|/cl2|hello'},
]

fn test_the_serve_parser_refuses_smuggling_shapes_and_reads_valid_ones() {
	dir := os.join_path(os.temp_dir(), 'cx-strict-parse-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	port := sp_pick_port()
	prog := os.join_path(dir, 'sp.cx')
	os.write_file(prog, sp_program(port)) or { panic(err) }
	out := os.join_path(dir, 'sp.out')
	res := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} > ${out} 2>&1 & echo $!')
	assert res.exit_code == 0
	pid := res.output.trim_space()
	defer {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
	budget := int(testenv.readiness_budget_ms()) + 10000
	mut up := false
	for _ in 0 .. budget / 50 {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		c.close() or {}
		up = true
		break
	}
	assert up, 'the server did not come up: ${os.read_file(out) or { '' }}'
	mut bad := []string{}
	for k in sp_cases {
		got := sp_exchange(port, k.req)
		if k.want == '' {
			if !got.starts_with('HTTP/1.1 400') || !got.contains('cx-err:CXER0160') {
				bad << '${k.name}: want 400 CXER0160, got ${got#[..120]}'
			}
		} else {
			body := got.all_after('\r\n\r\n')
			if !got.starts_with('HTTP/1.1 200') || body != k.want {
				bad << '${k.name}: want 200 ${k.want}, got ${got#[..160]}'
			}
		}
	}
	assert bad.len == 0, bad.join('\n') + '\nserver log: ' + (os.read_file(out) or { '' })
}
