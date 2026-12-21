module main

import os
import testenv
import time

// Tests for the real-socket HTTP listener attached to
// `[?http-service]`. Boots `vcx/target/cx eval` in a background
// process, hits the listener with `curl`, asserts the wire response
// shape (status + headers + body), then graceful-stops via SIGINT.
//
// Skipped when `curl` is not available (CI fallback).

// pick_port returns an ephemeral OS-assigned port by opening + closing
// a listener.  The next-port collision window is small but real; the
// tests retry on bind-failure rather than depending on a fixed port.
fn pick_port() int {
	// Disjoint PID + nanosecond-salted band (25400-25499) so the concurrent
	// `v test vcx/tests/` gate processes don't collide; the band sits below the
	// ephemeral range and clear of macOS ALF / CI reserved ports.
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 25400 + int(salt)
}

fn cx_binary() string {
	// Resolves from the test cwd (repo root when running v -enable-globals
	// test on the file). The Makefile guarantees this is built before
	// any test run.
	return testenv.cx_bin()
}

fn curl_available() bool {
	res := os.execute('which curl')
	return res.exit_code == 0
}

fn write_tmpfile(dir string, name string, content string) string {
	p := os.join_path(dir, name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

// spawn_service launches a cx-eval'd [?http-service] in the background
// and waits up to ~3s for the listener to bind. Returns the OS pid.
fn spawn_service(prog_path string, port int) int {
	cmd := '${cx_binary()} eval ${prog_path} >/tmp/cx-real-svc.${port}.out 2>&1 & echo $!'
	res := os.execute(cmd)
	if res.exit_code != 0 {
		panic('spawn failed: ${res.output}')
	}
	pid := res.output.trim_space().int()
	// Poll until the port responds OR ~3s elapse.
	mut waited := 0
	for waited < 30 {
		probe := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 1 http://127.0.0.1:${port}/__ping__')
		if probe.exit_code == 0 && probe.output != '' && probe.output != '000' {
			return pid
		}
		time.sleep(100 * time.millisecond)
		waited++
	}
	panic('listener never bound on port ${port} (pid ${pid})\n${os.read_file("/tmp/cx-real-svc.${port}.out") or { "(no output)" }}')
}

fn kill_pid(pid int) {
	if pid > 0 {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
}

fn curl_with(args string) (int, string) {
	res := os.execute('curl -s --max-time 3 ${args}')
	return res.exit_code, res.output
}

fn curl_status(url string) string {
	code, out := curl_with('-o /dev/null -w "%{http_code}" ${url}')
	if code != 0 { return '' }
	return out
}

// ── test 1 — static-file serve happy path ─────────────────────────────────

fn test_real_socket_serves_file() {
	if !curl_available() { eprintln('SKIP: curl not available'); return }
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-test-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	write_tmpfile(root, 'index.html', '<h1>cx</h1>\n')
	write_tmpfile(root, 'hi.txt', 'hello\n')
	port := pick_port()
	prog := write_tmpfile(tmp, 'svc.cx', '
[?http-service
   [name "test-real-1"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/"] [\$serve-file "index.html"]]
   [resource [GET "/*"] [\$serve-file]]]
')
	defer { os.rm(prog) or {} }
	pid := spawn_service(prog, port)
	defer { kill_pid(pid) }

	// GET / → serves index.html
	c1, body1 := curl_with('http://127.0.0.1:${port}/')
	assert c1 == 0
	assert body1 == '<h1>cx</h1>\n', 'expected index body, got ${body1}'

	// GET /hi.txt → serves hi.txt with text/plain
	c2, body2 := curl_with('http://127.0.0.1:${port}/hi.txt')
	assert c2 == 0
	assert body2 == 'hello\n'

	// HEAD / → 200 with Content-Length=12 (len of '<h1>cx</h1>\n')
	c3, head := curl_with('-I http://127.0.0.1:${port}/')
	assert c3 == 0
	assert head.contains('HTTP/1.1 200')
	assert head.contains('Content-Length: 12'), 'expected CL 12 in ${head}'
}

// ── test 2 — MIME types ───────────────────────────────────────────────────

fn test_real_socket_mime_types() {
	if !curl_available() { eprintln('SKIP: curl not available'); return }
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-mime-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	write_tmpfile(root, 'p.html', '<!doctype html>\n')
	write_tmpfile(root, 'p.css', 'body{}\n')
	write_tmpfile(root, 'p.js', 'export{}\n')
	write_tmpfile(root, 'p.wasm', '\x00asm')
	port := pick_port() + 1
	prog := write_tmpfile(tmp, 'svc-mime.cx', '
[?http-service
   [name "test-real-mime"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/*"] [\$serve-file]]]
')
	defer { os.rm(prog) or {} }
	pid := spawn_service(prog, port)
	defer { kill_pid(pid) }

	expect := {
		'/p.html': 'text/html'
		'/p.css':  'text/css'
		'/p.js':   'application/javascript'
		'/p.wasm': 'application/wasm'
	}
	for path, want in expect {
		_, head := curl_with('-I http://127.0.0.1:${port}${path}')
		assert head.to_lower().contains(want), 'expected ${want} for ${path}; got: ${head}'
	}
}

// ── test 3 — 404 on missing ───────────────────────────────────────────────

fn test_real_socket_404() {
	if !curl_available() { eprintln('SKIP: curl not available'); return }
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-404-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	port := pick_port() + 2
	prog := write_tmpfile(tmp, 'svc-404.cx', '
[?http-service
   [name "test-real-404"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/*"] [\$serve-file]]]
')
	defer { os.rm(prog) or {} }
	pid := spawn_service(prog, port)
	defer { kill_pid(pid) }

	status := curl_status('http://127.0.0.1:${port}/missing.txt')
	assert status == '404', 'expected 404 for missing, got ${status}'
}

// ── test 4 — path-traversal blocked ───────────────────────────────────────

fn test_real_socket_path_traversal() {
	if !curl_available() { eprintln('SKIP: curl not available'); return }
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-pt-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	port := pick_port() + 3
	prog := write_tmpfile(tmp, 'svc-pt.cx', '
[?http-service
   [name "test-real-pt"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/*"] [\$serve-file]]]
')
	defer { os.rm(prog) or {} }
	pid := spawn_service(prog, port)
	defer { kill_pid(pid) }

	// curl --path-as-is preserves `..` segments so the server sees them.
	res := os.execute('curl -s --path-as-is --max-time 3 -o /dev/null -w "%{http_code}" "http://127.0.0.1:${port}/../../etc/passwd"')
	assert res.exit_code == 0
	assert res.output == '400', 'expected 400 for traversal, got ${res.output}'
}

// ── test 5 — default headers + COOP/COEP ──────────────────────────────────

fn test_real_socket_default_headers() {
	if !curl_available() { eprintln('SKIP: curl not available'); return }
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-hdr-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	write_tmpfile(root, 'x.html', '<x/>\n')
	port := pick_port() + 4
	prog := write_tmpfile(tmp, 'svc-hdr.cx', '
[?http-service
   [name "test-real-hdr"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [default-headers
     Cross-Origin-Opener-Policy="same-origin"
     Cross-Origin-Embedder-Policy="require-corp"
     X-Test-Header="abc"]
   [resource [GET "/*"] [\$serve-file]]]
')
	defer { os.rm(prog) or {} }
	pid := spawn_service(prog, port)
	defer { kill_pid(pid) }

	_, head := curl_with('-I http://127.0.0.1:${port}/x.html')
	assert head.contains('Cross-Origin-Opener-Policy: same-origin'), head
	assert head.contains('Cross-Origin-Embedder-Policy: require-corp'), head
	assert head.contains('X-Test-Header: abc'), head
	// And 404 path also carries defaults.
	_, head2 := curl_with('-I http://127.0.0.1:${port}/missing')
	assert head2.contains('Cross-Origin-Opener-Policy: same-origin'), head2
}

// ── #838 — the request BODY on the real-socket lane ───────────────────────
//
// `dispatch_request` had `raw_body` in scope and `invoke_handler` passed
// `?cx.Node(none)` into `build_request_node`, so `$request/body` was absent
// for every request served over a real socket. code.md §10.3.3 states the
// request shape normatively and says `body` holds the parsed body when
// `consumes=` permits; the default `consumes` is `*/*`.
//
// THIS TEST HAS TO DRIVE A REAL SOCKET, and that is the whole reason the
// defect survived. The conformance fixtures (`conformance/code.cxd`,
// program-svc-002-post-happy-path and friends) exercise the IN-PROCESS lane
// through `[?test-service-client]`, which passes `opts.payload` as the body —
// that lane was always correct. Only the listener path dropped it, and
// nothing covered the listener path with a body-bearing request. A fixture
// cannot close this gap, so the test lives here with the other listener
// tests. It was confirmed red against the pre-fix binary.
//
// The handler echoes `$request/body` STRAIGHT into the response rather than
// through `[$cx:canonical]`. That is deliberate: `$cx:canonical` takes CX
// SOURCE and returns its canonical form, so handing it a form-encoded payload
// makes it parse `customer=Ada&qty=3` as an anonymous element with an
// attribute and the test ends up asserting against the renderer instead of
// against the body. Echoing the bytes tests exactly what this issue is about.
//
// Both directions are asserted, because the fix has two halves:
//   POST with a body -> the handler reads the bytes, exactly
//   GET with no body -> `body` stays ABSENT, not the empty string. The
//     in-process lane passes `none` for no payload, so forwarding `''` as a
//     scalar would have introduced a fresh divergence between the two lanes
//     while fixing the old one.
fn test_real_socket_post_body_reaches_handler() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	port := pick_port()
	prog := write_tmpfile(tmp, 'svc-body-${port}.cx', '
[?http-service
   [name "test-real-body"]
   [on http]
   [port ${port}]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [POST "/echo"]
     [response status=200 [body \$request/body]]]
   [resource [GET "/echo"]
     [response status=200 [body \$request/body]]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}

	// POST with a form-encoded payload — the bytes must arrive verbatim.
	c1, got1 := curl_with('-X POST -H \'Content-Type: application/x-www-form-urlencoded\' --data \'customer=Ada&qty=3\' http://127.0.0.1:${port}/echo')
	assert c1 == 0, 'curl failed for the POST'
	assert got1 == 'customer=Ada&qty=3',
		'#838: the POST body did not reach the handler intact — got [${got1}]'

	// A payload carrying a space and a quote, so a fix that mangled the bytes
	// could not pass on a substring match.
	c2, got2 := curl_with('-X POST --data \'note=a"b c\' http://127.0.0.1:${port}/echo')
	assert c2 == 0, 'curl failed for the quote-bearing POST'
	assert got2 == 'note=a"b c', 'quote-bearing body was altered — got [${got2}]'

	// GET with no body — absence stays absence, matching the in-process lane.
	c3, got3 := curl_with('http://127.0.0.1:${port}/echo')
	assert c3 == 0, 'curl failed for the GET'
	assert got3 == '',
		'#838: an empty body must stay ABSENT to match the in-process lane, got [${got3}]'
}

// ── #1058 T1.7 (RULED: 1058-T1.7-a, 1058-T1.7-c) ──────────────────────────
//
// Every BUILT-IN response `mk_wire` emits — 404, 500, 503 — used to append
// `Content-Type: text/plain; charset=utf-8` unconditionally, AFTER copying
// the service's declared `[default-headers …]`. One statement, two defects:
//
//   1. a JSON service's unrouted path answered `text/plain`, so the one
//      response a client did not ask for contradicted the media type every
//      routed response on that service declares;
//   2. when the service DID declare a Content-Type, the response carried the
//      header TWICE — the declared one from the copy loop and the appended
//      fallback. `serialize_wire` writes every header it is given, so both
//      reached the wire.
//
// These must be driven over a REAL SOCKET: the duplicate is invisible to any
// lane that reads a response as a map (the second value simply wins), and it
// is the raw bytes that a client's header parser sees. That is the same
// reason the #838 body test below lives here rather than in a fixture.
//
// The pair is deliberate. The first case alone would be satisfied by making
// the 404 unconditionally JSON; the second is what pins `text/plain` as a
// FALLBACK for a service that declares nothing, not as something removed.

fn test_real_socket_builtin_404_takes_the_declared_content_type() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-ct-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	port := pick_port() + 5
	prog := write_tmpfile(tmp, 'svc-ct-json-${port}.cx', '
[?http-service
   [name "test-real-ct-json"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [default-headers Content-Type="application/json"]
   [resource [GET "/health"] [response status=200 [body "ok"]]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}

	_, resp := curl_with('-i http://127.0.0.1:${port}/missing.json')
	assert resp.contains('404'), 'expected a 404 status line, got: ${resp}'
	// Pin WHICH built-in answered. `mk_wire` — the shape this ruling names —
	// writes `not found: <METHOD> <path>`; the static-file builtin's refusal
	// (serve_file_outcome, via mk_serve_response) writes `not found: <path>`
	// with no method and stamps its OWN Content-Type. The first cut of this
	// fixture declared `[resource [GET "/*"] [$serve-file]]`, which matches
	// every path — so it never reached an unrouted request and graded the
	// wrong code path entirely.
	assert resp.contains('not found: GET /missing.json'),
		'this must be the listener built-in 404 (mk_wire), not the static-file refusal: ${resp}'
	assert resp.contains('Content-Type: application/json'),
		'the built-in 404 must take the service\'s declared Content-Type: ${resp}'
	// Exactly ONE, counted case-insensitively over the raw bytes — the
	// duplicate is the half of this defect a map-shaped reader cannot see.
	n := resp.to_lower().count('content-type:')
	assert n == 1, 'the built-in 404 carried ${n} Content-Type headers, expected exactly 1: ${resp}'
	assert !resp.contains('text/plain'),
		'the unconditional text/plain fallback overrode the declaration: ${resp}'
}

// #1058 T1.8 (RULED: 1058-T1.8-a). The SAME rule, one path over: the STATIC-FILE
// builtin's own refusal. `[resource [GET "/*"] [$serve-file]]` matches every path,
// so a missing file is answered by serve_file_outcome → mk_serve_response, never
// by mk_wire — and before this ruling mk_serve_response stamped text/plain itself,
// which beat the service default in cx_response_to_wire. The refusal body pins
// WHICH builtin answered: `not found: <path>` with no method.
fn test_real_socket_static_file_404_takes_the_declared_content_type() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-sfct-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	port := pick_port() + 7
	prog := write_tmpfile(tmp, 'svc-sf-json-${port}.cx', '
[?http-service
   [name "test-real-sf-json"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [default-headers Content-Type="application/json"]
   [resource [GET "/*"] [$serve-file]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}

	_, resp := curl_with('-i http://127.0.0.1:${port}/missing.json')
	assert resp.contains('404'), 'expected a 404 status line, got: ${resp}'
	assert resp.contains('not found: /missing.json') && !resp.contains('not found: GET /'),
		'this must be the static-file builtin\'s refusal (no method), not mk_wire: ${resp}'
	assert resp.contains('Content-Type: application/json'),
		'the static-file 404 must take the service\'s declared Content-Type: ${resp}'
	n := resp.to_lower().count('content-type:')
	assert n == 1, 'the static-file 404 carried ${n} Content-Type headers, expected exactly 1: ${resp}'
	assert !resp.contains('text/plain'),
		'the static-file builtin\'s own text/plain stamp overrode the declaration: ${resp}'
}

fn test_real_socket_static_file_404_falls_back_to_text_plain() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-sfctp-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	port := pick_port() + 8
	prog := write_tmpfile(tmp, 'svc-sf-plain-${port}.cx', '
[?http-service
   [name "test-real-sf-plain"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/*"] [$serve-file]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}

	_, resp := curl_with('-i http://127.0.0.1:${port}/missing.txt')
	assert resp.contains('404'), 'expected a 404 status line, got: ${resp}'
	assert resp.contains('not found: /missing.txt'), 'this must be the static-file refusal: ${resp}'
	assert resp.contains('Content-Type: text/plain; charset=utf-8'),
		'a service declaring no Content-Type must keep the text/plain fallback: ${resp}'
	n := resp.to_lower().count('content-type:')
	assert n == 1, 'the static-file 404 carried ${n} Content-Type headers, expected exactly 1: ${resp}'
}

fn test_real_socket_builtin_404_falls_back_to_text_plain() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-ctp-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	port := pick_port() + 6
	prog := write_tmpfile(tmp, 'svc-ct-plain-${port}.cx', '
[?http-service
   [name "test-real-ct-plain"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/health"] [response status=200 [body "ok"]]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}

	_, resp := curl_with('-i http://127.0.0.1:${port}/missing.txt')
	assert resp.contains('404'), 'expected a 404 status line, got: ${resp}'
	assert resp.contains('not found: GET /missing.txt'),
		'this must be the listener built-in 404 (mk_wire), not the static-file refusal: ${resp}'
	assert resp.contains('Content-Type: text/plain; charset=utf-8'),
		'a service declaring no Content-Type must keep the text/plain fallback: ${resp}'
	n := resp.to_lower().count('content-type:')
	assert n == 1, 'the built-in 404 carried ${n} Content-Type headers, expected exactly 1: ${resp}'
}

// ── test 12 — #1393: the `[auth …]` seam is enforced ON THIS LANE ──────────
//
// It was not. `CXER0161` was raised at exactly one site in the tree —
// `route_client_call` in services.v, which serves the in-process `cx-test://`
// substrate — and the socket listener never read `res.auth`. So the resource
// definition that `conformance/code.cxd program-svc-009-401-unauthorized`
// grades as a 401 answered **200 with the protected body** over a real socket,
// with no diagnostic anywhere.
//
// Measured at 3ca1d0b39, before the fix, both over a real socket:
//   GET /guarded    -> HTTP/1.1 200 OK, body `ok`
//   GET /files/secret.txt -> HTTP/1.1 200 OK, body `SECRET FILE CONTENTS`
//
// The second is the sharper one: a guarded `[$serve-file]` route was bypassed
// TWICE — the static-file fast path returns before any request env exists, so
// it never reached even the place a check would have gone.
//
// THIS IS THE THIRD INSTANCE OF ONE PATTERN, and the two comments above this
// one in http_umbrella_test.v record the other two: #838 gave this lane the
// request HEADERS and the same change gave it the request BODY, each of which
// "survived because the conformance fixtures drive the IN-PROCESS lane … Only
// the real-socket path dropped it, and nothing exercised that path". The
// fixtures grade the substrate; this file is the only thing that grades the
// socket. So every seam the two lanes share belongs here, asserted on both
// sides — which is why the passing-guard and unguarded arms are in this test
// beside the refusals rather than left implied.
fn test_real_socket_enforces_the_auth_seam() {
	if !curl_available() { eprintln('SKIP: curl not available'); return }
	tmp := os.temp_dir()
	root := os.join_path(tmp, 'cx-svc-auth-${time.now().unix_milli}')
	os.mkdir_all(root) or { panic(err) }
	defer { os.rmdir_all(root) or {} }
	write_tmpfile(root, 'secret.txt', 'SECRET FILE CONTENTS\n')
	port := pick_port() + 9
	prog := write_tmpfile(tmp, 'svc-auth.cx', '
[?http-service
   [name "test-real-auth"]
   [on http]
   [port ${port}]
   [root "${root}"]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/open"] [response status=200 [body "open"]]]
   [resource [GET "/guarded"]
      [auth [?fn \$req [err code=\'no-token\' message=\'no token\']]]
      [response status=200 [body "ok"]]]
   [resource [GET "/allowed"]
      [auth [?fn \$req true]]
      [response status=200 [body "allowed"]]]
   [resource [GET "/files/*"]
      [auth [?fn \$req [err code=\'no-token\' message=\'no token\']]]
      [\$serve-file]]]
')
	defer { os.rm(prog) or {} }
	pid := spawn_service(prog, port)
	defer { kill_pid(pid) }

	// 1. A guard that returns err REFUSES, with the code code.md §10.3.6
	//    assigns — and the protected body must not appear.
	st1, body1 := curl_with('-i http://127.0.0.1:${port}/guarded')
	assert st1 == 0
	assert body1.contains('HTTP/1.1 401'), 'guarded route did not answer 401:\n${body1}'
	assert body1.contains('cx-err:CXER0161'), 'expected CXER0161 in the 401 body:\n${body1}'
	// RFC 9110 reason phrase. `reason_phrase` had 400 and 403 and not 401,
	// because nothing on this lane had ever refused for want of a credential,
	// so the first enforced refusal went out as `401 Client Error`.
	assert body1.contains('HTTP/1.1 401 Unauthorized'), 'wrong reason phrase:\n${body1}'
	assert !body1.contains('ok\n') && !body1.ends_with('ok'), 'the protected body leaked:\n${body1}'

	// 2. THE FAST-PATH HOLE. A guarded static-file route must refuse, and the
	//    file bytes must not be on the wire. Before the fix this served the
	//    file: the `[$serve-file]` fast path returned before the check.
	st2, body2 := curl_with('-i http://127.0.0.1:${port}/files/secret.txt')
	assert st2 == 0
	assert body2.contains('HTTP/1.1 401'), 'guarded static route did not answer 401:\n${body2}'
	assert !body2.contains('SECRET FILE CONTENTS'), 'the guarded FILE leaked over the wire:\n${body2}'

	// 3. Not a blanket deny: a guard that does NOT return err admits.
	st3, body3 := curl_with('http://127.0.0.1:${port}/allowed')
	assert st3 == 0
	assert body3 == 'allowed', 'a passing guard did not admit; got ${body3}'

	// 4. An unguarded sibling on the SAME service is unaffected — the fix
	//    must not turn the absence of a guard into a refusal.
	st4, body4 := curl_with('http://127.0.0.1:${port}/open')
	assert st4 == 0
	assert body4 == 'open', 'unguarded route regressed; got ${body4}'
}

// ── #1734 — a body over 64 KiB, and the 413 a body over max-body-bytes= earns ─
//
// code.md §10.3.1: the default body cap is 10 MiB and a body over
// `max-body-bytes=` is a 413 `CXER0164`. The listener's reactor read every
// request into ONE 64 KiB buffer and had no err_cb, so a body over 64 KiB
// answered NOTHING (`curl: (52) Empty reply from server`) whatever the cap
// said — and a cap below 64 KiB was never enforced on this lane at all. Three
// requests pin both halves: 70 000 bytes under the default cap reach the
// handler intact (it answers their length), and under a 16 KiB cap 10 000
// bytes are admitted while 20 000 are refused 413 naming the code, before the
// handler runs.
fn test_real_socket_body_over_64k_and_the_413() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	port := pick_port() + 7
	big := write_tmpfile(tmp, 'svc-1734-big-${port}.txt', 'a'.repeat(70000))
	mid := write_tmpfile(tmp, 'svc-1734-mid-${port}.txt', 'b'.repeat(20000))
	small := write_tmpfile(tmp, 'svc-1734-small-${port}.txt', 'c'.repeat(10000))
	prog := write_tmpfile(tmp, 'svc-1734-${port}.cx', '
[?lib \'cx-stdlib/strings\' as=s]
[?http-service
   [name "test-real-1734"]
   [on http]
   [port ${port}]
   [block false]
   [bind-host "127.0.0.1"]
   [resource [POST "/len"]
     [response status=200 [body [\$string [\$s:length-bytes [\$string \$request/body]]]]]]]
[?http-service
   [name "test-real-1734-capped"]
   [on http]
   [port ${port + 1}]
   [max-body-bytes 16384]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [POST "/len"]
     [response status=200 [body [\$string [\$s:length-bytes [\$string \$request/body]]]]]]]
')
	defer {
		os.rm(prog) or {}
		os.rm(big) or {}
		os.rm(mid) or {}
		os.rm(small) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}
	c1, got1 := curl_with('-X POST --data-binary @${big} http://127.0.0.1:${port}/len')
	assert c1 == 0, '#1734: a 70 000-byte body under the default 10 MiB cap answered nothing (curl exit ${c1})'
	assert got1 == '70000', '#1734: the 70 000-byte body did not reach the handler intact — got [${got1}]'
	c2, got2 := curl_with('-X POST --data-binary @${small} http://127.0.0.1:${port + 1}/len')
	assert c2 == 0, 'a 10 000-byte body under a 16 KiB cap failed (curl exit ${c2})'
	assert got2 == '10000', 'a body under the cap was not admitted — got [${got2}]'
	c3, got3 := curl_with('-i -X POST --data-binary @${mid} http://127.0.0.1:${port + 1}/len')
	assert c3 == 0, '#1734: a body over max-body-bytes= answered nothing (curl exit ${c3})'
	assert got3.contains('HTTP/1.1 413'), '#1734: a body over max-body-bytes= must be a 413:\n${got3}'
	assert got3.contains('cx-err:CXER0164'), 'the 413 must name CXER0164:\n${got3}'
	assert !got3.contains('20000'), 'the handler ran for a body over the cap:\n${got3}'
}

// ── cx-platform-net#2 — a chunked request body is decoded AND bounded ──────
//
// code.md §10.3.1's cap is on the body, whatever its framing. The reactor read
// a body by Content-Length only, so a `Transfer-Encoding: chunked` request had
// none: the 413 check was skipped and the handler saw an empty body. Three
// requests: a 2 000-byte chunked body under a 4 KiB cap reaches the handler
// decoded (it answers 2000), a 6 000-byte chunked body is refused 413 naming
// CXER0164 before the handler runs, and a malformed chunk size is a 400.
fn test_real_socket_chunked_body_is_decoded_and_bounded() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	port := pick_port() + 11
	under := write_tmpfile(tmp, 'svc-net2-under-${port}.txt', 'd'.repeat(2000))
	over := write_tmpfile(tmp, 'svc-net2-over-${port}.txt', 'e'.repeat(6000))
	prog := write_tmpfile(tmp, 'svc-net2-${port}.cx', '
[?lib \'cx-stdlib/strings\' as=s]
[?http-service
   [name "test-real-net2"]
   [on http]
   [port ${port}]
   [max-body-bytes 4096]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [POST "/len"]
     [response status=200 [body [\$string [\$s:length-bytes [\$string \$request/body]]]]]]]
')
	defer {
		os.rm(prog) or {}
		os.rm(under) or {}
		os.rm(over) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}
	c1, got1 := curl_with('-X POST -H "Transfer-Encoding: chunked" --data-binary @${under} http://127.0.0.1:${port}/len')
	assert c1 == 0, 'net#2: a chunked body under the cap answered nothing (curl exit ${c1})'
	assert got1 == '2000', 'net#2: a 2 000-byte chunked body must reach the handler decoded — got [${got1}]'
	c2, got2 := curl_with('-i -X POST -H "Transfer-Encoding: chunked" --data-binary @${over} http://127.0.0.1:${port}/len')
	assert c2 == 0, 'net#2: a chunked body over the cap answered nothing (curl exit ${c2})'
	assert got2.contains('HTTP/1.1 413'), 'net#2: a chunked body over max-body-bytes= must be a 413 (code.md §10.3.1):\n${got2}'
	assert got2.contains('cx-err:CXER0164'), 'net#2: the 413 must name CXER0164:\n${got2}'
	assert !got2.contains('6000'), 'net#2: the handler ran for a chunked body over the cap:\n${got2}'
	raw := os.execute('printf "POST /len HTTP/1.1\\r\\nHost: x\\r\\nTransfer-Encoding: chunked\\r\\nConnection: close\\r\\n\\r\\nzz\\r\\nabc\\r\\n0\\r\\n\\r\\n" | nc -w 3 127.0.0.1 ${port}')
	assert raw.output.contains('HTTP/1.1 400'), 'net#2: a malformed chunk size must be a 400:\n${raw.output}'
}

// ── cx-platform-net#3 — an out-of-range response status is a 500 on the wire ─
//
// code.md §10.3.3: a response status MUST be 100–599, other values raise
// CXER0165 and the client sees a 500 carrying it — the in-process lane's
// program-svc-025, here on the socket listener, which wrote `HTTP/1.1 700`.
fn test_real_socket_out_of_range_status_is_a_500() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	port := pick_port() + 13
	prog := write_tmpfile(tmp, 'svc-net3-${port}.cx', '
[?http-service
   [name "test-real-net3"]
   [on http]
   [port ${port}]
   [block true]
   [bind-host "127.0.0.1"]
   [resource [GET "/x"]
     [response status=700 body="bad"]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}
	c, got := curl_with('-i http://127.0.0.1:${port}/x')
	assert c == 0, 'net#3: the request answered nothing (curl exit ${c})'
	assert got.contains('HTTP/1.1 500'), 'net#3: status=700 must reach the wire as a 500 (code.md §10.3.3):\n${got}'
	assert got.contains('cx-err:CXER0165'), 'net#3: the 500 must name CXER0165:\n${got}'
	assert !got.contains('HTTP/1.1 700'), 'net#3: the out-of-range status reached the wire:\n${got}'
}

// ── cx-private#1806 — an omitted host binds LOOPBACK, never every interface ──
//
// A [?http-service] that names no [bind-host] used to bind 0.0.0.0, so every
// real-socket test host asked macOS's application firewall about every rebuilt
// cx (#1784) and a demo answered the whole LAN. The listener's own socket is
// read back from the OS (lsof, else ss): it must be 127.0.0.1:<port>, and no
// wildcard (`*:<port>`, `0.0.0.0:<port>`, `[::]:<port>`) may be listening.
fn test_real_socket_omitted_host_binds_loopback() {
	if !curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	tmp := os.temp_dir()
	port := pick_port() + 17
	prog := write_tmpfile(tmp, 'svc-1806-${port}.cx', '
[?http-service
   [name "test-real-1806"]
   [on http]
   [port ${port}]
   [block true]
   [resource [GET "/x"]
     [response status=200 body="ok"]]]
')
	defer {
		os.rm(prog) or {}
	}
	pid := spawn_service(prog, port)
	defer {
		kill_pid(pid)
	}
	mut socks := os.execute('lsof -nP -iTCP:${port} -sTCP:LISTEN 2>/dev/null').output
	if socks.trim_space() == '' {
		socks = os.execute('ss -ltnH "sport = :${port}" 2>/dev/null').output
	}
	assert socks.trim_space() != '', '#1806: no listener read back on ${port} (neither lsof nor ss answered)'
	assert socks.contains('127.0.0.1:${port}'), '#1806: an omitted host must bind loopback 127.0.0.1:${port}:\n${socks}'
	assert !socks.contains('*:${port}') && !socks.contains('0.0.0.0:${port}') && !socks.contains('[::]:${port}'),
		'#1806: an omitted host bound a wildcard address:\n${socks}'
}
