module main

import os
import testenv
import time
import net
import net.mbedtls
import net.unix

// net_real_socket_test.v — BEHAVIORAL conformance for cx-platform/net over
// a REAL loopback socket (net.md §10: "Hermetic, loopback-only. Positives:
// stream round-trip; read-line empty-at-EOF + is-eof"). This is the TDD red
// test for the TCP stream core: it proves the cx `net` verbs perform real I/O,
// not the synthetic handle shape. It MUST fail against the stub (which returns
// '' / 0 / a fake [socket fd=N]) and pass only once dial/listen/accept/read/
// write/close do real syscalls.
//
// Two legs, mirroring the two endpoints:
//   - client leg: a V echo server in-process; the cx program is the CLIENT
//     (dial-tcp + write-line + read-line) and must read back what it wrote.
//   - server leg: the cx program is the SERVER (listen-tcp + accept-iter echo);
//     a V client connects and must read back what it sent.
//
// Both legs are BOUNDED (accept-timeout / bounded dial retries) so the test
// fails fast against the stub rather than hanging on a blocking accept.

fn cx_binary() string {
	return testenv.cx_bin()
}

// Disjoint PID + nanosecond-salted band (26600-26699) so the concurrent
// `v test vcx/tests/` gate processes don't collide on a port.
fn pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 26600 + int(salt)
}

fn write_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

// ── client leg: cx is the client, a V echo server backs it ──────────────────
fn test_net_tcp_client_roundtrip() {
	port := pick_port()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:${port}') or {
		eprintln('SKIP: cannot bind 127.0.0.1:${port}: ${err}')
		return
	}
	listener.set_accept_timeout(3 * time.second)
	// one-shot echo server on a background thread; bounded by accept-timeout so
	// it returns even if the cx client never really connects (the stub case).
	srv := spawn fn (mut l net.TcpListener) {
		mut c := l.accept() or {
			l.close() or {}
			return
		}
		mut buf := []u8{len: 256}
		n := c.read(mut buf) or { 0 }
		if n > 0 {
			c.write(buf[..n]) or {}
		}
		c.close() or {}
		l.close() or {}
	}(mut listener)

	prog := write_tmp('cx_net_client.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$s [\$net:dial-tcp "tcp://127.0.0.1:${port}" {}]]\n' +
		'[?let [= \$w [\$net:write-line \$s "ping-from-cx"]]\n' +
		'[?let [= \$line [\$net:read-line \$s]]\n' +
		'[?let [= \$c [\$net:close \$s]]\n' + '  \$line]]]]\n')

	// loopback dial needs the §4.5 literal-IP override grant (bare --allow-net
	// is denied for 127.0.0.0/8 by the deny set).
	res := os.execute('${cx_binary()} --allow-net=127.0.0.1:${port} ${prog}')
	srv.wait()
	// the program's last expression is the read-back string; the cx CLI renders
	// a string value in canonical quoted form, so the real round-trip surfaces
	// as 'ping-from-cx' (quotes are the render, the bytes are what crossed).
	out := res.output.trim_space()
	assert out == 'ping-from-cx', 'cx net client did not round-trip a real socket; got: ${out}'
}

// cx-platform-net#4 (cx-core-code#59's second half): dial-tcp tries EVERY
// §4.5-admitted candidate of a name (net.md §4.4, Happy Eyeballs), so a name
// whose first answer is refused still reaches a server on a later one. The
// listener is on 127.0.0.1 ONLY and the program dials `localhost`, which this
// box's resolver answers ::1 first (red before: the dial pinned ::1 and
// refused CXER4505). Where the resolver answers 127.0.0.1 first the case
// still holds, it just no longer proves the fallback.
fn test_net_dial_tcp_reaches_a_later_candidate_of_a_name() {
	port := pick_port()
	mut listener := net.listen_tcp(.ip, '127.0.0.1:${port}') or {
		eprintln('SKIP: cannot bind 127.0.0.1:${port}: ${err}')
		return
	}
	listener.set_accept_timeout(5 * time.second)
	srv := spawn fn (mut l net.TcpListener) {
		mut c := l.accept() or {
			l.close() or {}
			return
		}
		mut buf := []u8{len: 256}
		n := c.read(mut buf) or { 0 }
		if n > 0 {
			c.write(buf[..n]) or {}
		}
		c.close() or {}
		l.close() or {}
	}(mut listener)
	prog := write_tmp('cx_net_he_client.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$s [\$net:dial-tcp "tcp://localhost:${port}" {}]]\n' +
		'[?let [= \$w [\$net:write-line \$s "ping-he"]]\n' +
		'[?let [= \$line [\$net:read-line \$s]]\n' +
		'[?let [= \$c [\$net:close \$s]]\n' + '  \$line]]]]\n')
	res := os.execute('${cx_binary()} --allow-net=localhost:${port} ${prog}')
	srv.wait()
	out := res.output.trim_space()
	assert out == 'ping-he', 'dial-tcp did not reach the 127.0.0.1 candidate of localhost: ${out}'
}

// ── server leg: cx is the server, a V client drives it ──────────────────────
// PENDING the next net sub-layer: real `listen-tcp` + the lazy `accept-iter`
// connection: a cx server that listen-tcp + accept (single) + echoes one line.
// (Lazy `accept-iter` — the loop form — is a later sub-layer; single `accept`
// is the real server primitive exercised here.)
fn test_net_tcp_server_roundtrip() {
	port := pick_port() + 1
	prog := write_tmp('cx_net_server.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:${port}" {}]]\n' +
		'[?let [= \$conn [\$net:accept \$l]]\n' +
		'[?let [= \$line [\$net:read-line \$conn]]\n' +
		'[?let [= \$w [\$net:write-line \$conn \$line]]\n' +
		'[?let [= \$cc [\$net:close \$conn]]\n' + '  [\$net:close \$l]]]]]]\n')

	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >/tmp/cx-net-srv.${port}.out 2>&1 & echo \$!')
	if pid_s.exit_code != 0 {
		eprintln('SKIP: could not spawn cx net server')
		return
	}
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut got := ''
	mut connected := false
	for _ in 0 .. 30 {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(100 * time.millisecond)
			continue
		}
		connected = true
		c.write_string('hello-from-v\n') or {}
		mut buf := []u8{len: 256}
		n := c.read(mut buf) or { 0 }
		c.close() or {}
		got = buf[..n].bytestr().trim_space()
		break
	}
	assert connected, 'cx net server never accepted a connection on ${port}'
	assert got == 'hello-from-v', 'cx net server did not echo over a real socket; got: ${got}'
}

// ── #1551 — the EPHEMERAL bind, `:0` ───────────────────────────────────────
//
// net.md §4.5's listen-grant table states `0.0.0.0:0 ⇒ 0.0.0.0:0`/`*:0` with
// "selected port in `local-addr`", and §9 lists `ephemeral 0.0.0.0:0 →
// local-addr port` among the positives. §2.2 makes a port mandatory and says
// nothing forbidding the value 0. The parser refused it anyway (`port <= 0`),
// on the listen path as well as the dial path, so the §9 lane recorded as a
// positive had never run — `pick_port()` above exists because of it.
//
// The assertion is not "it binds" but "`local-addr` answers the port the kernel
// CHOSE": a cached snapshot echoing the 0 the caller asked for is the one
// number it cannot be, and is what makes an ephemeral bind useless.
fn test_issue_1551_tcp_listen_on_port_zero_reports_the_bound_port() {
	prog := write_tmp('cx_net_eph_tcp.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:0" {}]]\n' +
		'      [= \$a [\$net:local-addr \$l]]\n' +
		'      [= \$c [\$net:close \$l]]\n' + '  [probe [?splice \$a]]]\n')
	r := os.execute('${cx_binary()} --allow-net ${prog} 2>&1')
	assert !r.output.contains('CXER4500'), 'a listen on port 0 must not refuse: ${r.output}'
	assert r.output.contains("host='127.0.0.1'"), 'local-addr must answer the bound address: ${r.output}'
	assert !r.output.contains('port=0'), 'local-addr must report the SELECTED port, never the requested 0: ${r.output}'
	port := r.output.all_after('port=').all_before(' ').all_before(']').int()
	assert port > 0 && port <= 65535, 'the reported port is not a real one: ${r.output}'
}

fn test_issue_1551_udp_listen_on_port_zero_reports_the_bound_port() {
	prog := write_tmp('cx_net_eph_udp.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-udp "udp://127.0.0.1:0" {}]]\n' +
		'      [= \$a [\$net:local-addr \$l]]\n' +
		'      [= \$c [\$net:close \$l]]\n' + '  [probe [?splice \$a]]]\n')
	r := os.execute('${cx_binary()} --allow-net ${prog} 2>&1')
	assert !r.output.contains('CXER4500'), 'a udp listen on port 0 must not refuse: ${r.output}'
	assert !r.output.contains('port=0'), 'local-addr must report the SELECTED port: ${r.output}'
	port := r.output.all_after('port=').all_before(' ').all_before(']').int()
	assert port > 0 && port <= 65535, 'the reported port is not a real one: ${r.output}'
}

fn test_issue_1551_dial_on_port_zero_stays_refused() {
	// 0 names no PEER, so the dial side is unchanged — the listen/dial
	// distinction is the `for_listen` flag the parser already took.
	prog := write_tmp('cx_net_eph_dial.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[\$net:dial-tcp "tcp://127.0.0.1:0" {}]\n')
	r := os.execute('${cx_binary()} --allow-net ${prog} 2>&1')
	assert r.output.contains('CXER4500'), 'a DIAL to port 0 must still refuse: ${r.output}'
}

fn test_issue_1551_tls_listen_on_port_zero_reports_the_bound_port() {
	// 1551-b: the V fork's SSLListener answers the address it is bound to
	// (SSLListener.addr(), getsockname on its server socket), so a tls
	// ephemeral bind reports the port the kernel chose exactly as tcp and udp
	// do — it used to refuse by name, because the only answer it could give
	// was the 0 it asked for. The port is the listener's own: a TLS handshake
	// to the reported port completes.
	pair := gen_tls_loopback_pair()
	portfile := os.join_path(os.temp_dir(), 'cx-net-eph-tls-${os.getpid()}.port')
	log := os.join_path(os.temp_dir(), 'cx-net-eph-tls-${os.getpid()}.out')
	os.rm(portfile) or {}
	defer {
		os.rm(portfile) or {}
		os.rm(log) or {}
	}
	prog := write_tmp('cx_net_eph_tls.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?lib \'cx-stdlib/io\' as=io]\n' +
		'[?let [= \$l [\$net:listen-tls "tls://127.0.0.1:0" {tls: {cert: "${pair.cert_path}", key: "${pair.key_path}"}}]]\n' +
		'      [= \$a [\$first [\$net:local-addr \$l]]]\n' +
		'      [= \$w [\$io:write-file "${portfile}" [\$string \$a@port]]]\n' +
		'      [= \$s [\$net:accept \$l]]\n' + '  [\$net:close \$l]]\n')
	defer {
		os.rm(prog) or {}
	}
	pid_s := os.execute('${cx_binary()} --allow-net --allow-read --allow-write ${prog} >${log} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut got := ''
	for _ in 0 .. 50 {
		got = (os.read_file(portfile) or { '' }).trim_space()
		if got != '' {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	out := os.read_file(log) or { '' }
	assert !out.contains('CXER4500'), 'a tls listen on port 0 must not refuse: ${out}'
	port := got.int()
	assert port > 0 && port <= 65535, 'local-addr must report the SELECTED port, never the requested 0: port=${got} ${out}'
	mut ssl := mbedtls.new_ssl_conn(validate: false) or { panic(err) }
	ssl.dial('127.0.0.1', port) or {
		assert false, 'a TLS handshake to the reported port must complete: ${err}'
	}
	ssl.shutdown() or {}
}

// UDP connected client (§3.5): cx dial-udp + send + recv round-trips a datagram
// against a V UDP echo server over loopback.
fn test_net_udp_client_roundtrip() {
	port := pick_port() + 5
	mut server := net.listen_udp('127.0.0.1:${port}') or {
		eprintln('SKIP: cannot bind udp 127.0.0.1:${port}: ${err}')
		return
	}
	server.set_read_timeout(4 * time.second)
	srv := spawn fn (mut s net.UdpConn) {
		mut buf := []u8{len: 256}
		n, addr := s.read(mut buf) or {
			s.close() or {}
			return
		}
		if n > 0 {
			s.write_to(addr, buf[..n]) or {}
		}
		s.close() or {}
	}(mut server)

	prog := write_tmp('cx_udp_client.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?lib \'cx-stdlib/bytes\' as=bytes]\n' +
		'[?let [= \$s [\$net:dial-udp "udp://127.0.0.1:${port}" {}]]\n' +
		'[?let [= \$w [\$net:send \$s "udp-ping"]]\n' +
		'[?let [= \$r [\$net:recv \$s 256]]\n' +
		'[?let [= \$c [\$net:close \$s]]\n' + '  [\$bytes:to-string-latin1 \$r]]]]]\n')

	res := os.execute('${cx_binary()} --allow-net=127.0.0.1:${port} ${prog}')
	srv.wait()
	out := res.output.trim_space()
	assert out.contains('udp-ping'), 'cx udp client did not round-trip a datagram; got: ${out}'
}

// accept-iter (§3.3): a cx listen-tcp + [?for [in $conn accept-iter]] echo
// server accepts connections in a LOOP — two sequential clients both get echoed.
fn test_net_accept_iter_loop() {
	port := pick_port() + 20
	prog := write_tmp('cx_accept_iter.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:${port}" {}]]\n' +
		'  [?for [in \$conn [\$net:accept-iter \$l]]\n' +
		'    [yield [?let [= \$line [\$net:read-line \$conn]]\n' +
		'            [?let [= \$w [\$net:write-line \$conn \$line]]\n' +
		'              [\$net:close \$conn]]]]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >/tmp/cx-ai.out 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut got := []string{}
	for msg in ['first', 'second'] {
		for _ in 0 .. 30 {
			mut c := net.dial_tcp('127.0.0.1:${port}') or {
				time.sleep(100 * time.millisecond)
				continue
			}
			c.write_string('${msg}\n') or {}
			mut buf := []u8{len: 64}
			n := c.read(mut buf) or { 0 }
			c.close() or {}
			got << buf[..n].bytestr().trim_space()
			break
		}
	}
	assert got.len == 2 && got[0] == 'first' && got[1] == 'second', 'accept-iter loop did not echo both clients; got: ${got}'
}

// UDP recv-from (§3.5): a cx listen-udp server surfaces the datagram bytes +
// the sender addr; a V client sends one datagram.
fn test_net_udp_recv_from() {
	port := pick_port() + 7
	out_file := os.join_path(os.temp_dir(), 'cx-udp-rf-${port}.out')
	os.rm(out_file) or {}
	// The datagram's payload is OCTETS (net.md §3.5): the program decodes it
	// as UTF-8 to print the text — a bytes value prints as its canonical
	// literal (cx-private#1843 §18; cx-platform-net#11).
	prog := write_tmp('cx_udp_recvfrom.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?lib \'cx-stdlib/bytes\' as=bytes]\n' +
		'[?let [= \$s [\$net:listen-udp "udp://127.0.0.1:${port}" {}]]\n' +
		'  [= \$d [\$net:recv-from \$s 256]]\n' +
		'  [datagram text=[\$bytes:to-string-utf8 [\$first \$d/bytes]] [?splice \$d/from]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${out_file} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	time.sleep(500 * time.millisecond) // let the server bind
	mut c := net.dial_udp('127.0.0.1:${port}') or {
		eprintln('SKIP: udp dial failed: ${err}')
		return
	}
	c.write('udp-ping'.bytes()) or {}
	c.close() or {}
	mut out := ''
	for _ in 0 .. 30 {
		out = os.read_file(out_file) or { '' }
		if out.contains('datagram') {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert out.contains('udp-ping'), 'recv-from did not surface the datagram bytes; got: ${out}'
	assert out.contains('127.0.0.1'), 'recv-from did not surface the sender addr; got: ${out}'
}

// UDP send-to (§3.5, §4.5-gated): a cx program sends one datagram to a V server.
fn test_net_udp_send_to() {
	port := pick_port() + 8
	out_file := os.join_path(os.temp_dir(), 'cx-udp-st-${port}.out')
	os.rm(out_file) or {}
	mut server := net.listen_udp('127.0.0.1:${port}') or {
		eprintln('SKIP: cannot bind udp ${port}: ${err}')
		return
	}
	server.set_read_timeout(4 * time.second)
	srv := spawn fn (mut s net.UdpConn, f string) {
		mut buf := []u8{len: 128}
		n, _ := s.read(mut buf) or {
			s.close() or {}
			return
		}
		os.write_file(f, buf[..n].bytestr()) or {}
		s.close() or {}
	}(mut server, out_file)

	src := port + 100
	prog := write_tmp('cx_udp_sendto.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$s [\$net:listen-udp "udp://127.0.0.1:${src}" {}]]\n' +
		'  [\$net:send-to \$s "udp-to-srv" "127.0.0.1:${port}"]]\n')
	// send-to to loopback needs the §4.5 literal-IP override grant.
	os.execute('${cx_binary()} --allow-net=127.0.0.1:${port} ${prog}')
	srv.wait()
	got := os.read_file(out_file) or { '' }
	assert got.contains('udp-to-srv'), 'cx send-to did not deliver the datagram; got: ${got}'
}

// Unix-domain stream round-trip (§3.2/§3.3): cx listen-unix + accept echo
// server, driven by a V unix client over a temp socket path.
fn test_net_unix_roundtrip() {
	$if windows {
		eprintln('SKIP: Unix-domain sockets not on Windows')
		return
	}
	sock := os.join_path(os.temp_dir(), 'cx_unix_${pick_port()}.sock')
	os.rm(sock) or {}
	prog := write_tmp('cx_unix_server.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-unix "${sock}" {}]]\n' +
		'[?let [= \$conn [\$net:accept \$l]]\n' +
		'[?let [= \$line [\$net:read-line \$conn]]\n' +
		'[?let [= \$w [\$net:write-line \$conn \$line]]\n' +
		'[?let [= \$cc [\$net:close \$conn]]\n' + '  [\$net:close \$l]]]]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >/tmp/cx-unix-srv.out 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
		os.rm(sock) or {}
	}
	mut got := ''
	for _ in 0 .. 30 {
		mut c := unix.connect_stream(sock) or {
			time.sleep(100 * time.millisecond)
			continue
		}
		c.write_string('hello-unix\n') or {}
		mut buf := []u8{len: 128}
		n := c.read(mut buf) or { 0 }
		c.close() or {}
		got = buf[..n].bytestr().trim_space()
		break
	}
	assert got == 'hello-unix', 'cx unix server did not echo over a real unix socket; got: ${got}'
}

// §4.5 SSRF guard on dial (behavioral): the deny set blocks private/loopback
// candidates under a bare grant; a literal-IP grant overrides (reaches connect).
fn test_net_ssrf_dial_guard() {
	bin := cx_binary()
	priv := write_tmp('cx_ssrf_priv.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[\$net:dial-tcp "tcp://10.0.0.1:80" {}]\n')
	r1 := os.execute('${bin} --allow-net ${priv}')
	assert r1.output.contains('CXER4504'), 'private range must be denied (CXER4504); got: ${r1.output}'

	lb := write_tmp('cx_ssrf_lb.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[\$net:dial-tcp "tcp://127.0.0.1:9" {}]\n')
	r2 := os.execute('${bin} --allow-net ${lb}')
	assert r2.output.contains('CXER4504'), 'loopback must be denied under a bare grant; got: ${r2.output}'

	// literal-IP grant overrides the deny set → reaches the actual connect
	// (refused/unreachable on the dead port :9), NOT CXER4504.
	r3 := os.execute('${bin} --allow-net=127.0.0.1:9 ${lb}')
	assert !r3.output.contains('CXER4504'), 'literal-IP grant must override the deny set; got: ${r3.output}'
	assert r3.output.contains('CXER4505') || r3.output.contains('CXER4506'), 'override should reach connect on :9; got: ${r3.output}'
}

// resolve: real getaddrinfo (§3.1). `localhost` always resolves to loopback
// locally (hermetic — no external network), so the result must contain 127.0.0.1.
fn test_net_resolve_localhost() {
	prog := write_tmp('cx_net_resolve.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[\$net:resolve "localhost" {}]\n')
	res := os.execute('${cx_binary()} --allow-net ${prog}')
	out := res.output
	assert out.contains('127.0.0.1') || out.contains('::1'), 'net:resolve localhost did not return a real loopback addr; got: ${out}'
}

// ── §3.6 server-role upgrade: `net:tls-accept` (RULED: 1421-a) ─────────────
//
// The SERVER side of a TLS handshake over a socket this process already
// accepted in the clear — what `STARTTLS` is (RFC 3207; RFC 9051 §6.2.1), and
// the third combination `net.mbedtls` did not have: it dialled TLS (client
// role over an existing socket) and bound TLS (server role over a socket the
// listener itself bound), and could not upgrade a connection that had already
// carried cleartext.
//
// The fixture pair every TLS row in this tree presents (self-signed
// localhost, dialled with verification off so only the handshake mechanics
// are under measurement) -- KEY-1: generated at run time (tls_loopback_pair.v)
// into the ignored build dir, never a committed private key (RULED: D59a).
// ONE call per test: cert and key must come from the SAME pair, or the
// server signs a handshake with a key that does not match the certificate
// it presented and every caller's mbedtls client fails to verify it.
fn tls_accept_pair() TlsLoopbackPair {
	return gen_tls_loopback_pair()
}

// The upgrade in full, plus the consumption that comes with it: cleartext
// crosses the socket in BOTH directions first (this is the STARTTLS shape and
// not a TLS connection that merely skipped its listener), the cx server
// upgrades, the secure socket echoes — and then a read on the PLAINTEXT handle
// is `CXER4515`, because the upgrade consumed it (§3.6).
fn test_net_tls_accept_upgrade_and_consume() {
	port := pick_port() + 30
	pair := tls_accept_pair()
	cert := pair.cert_path
	key := pair.key_path
	log := os.join_path(os.temp_dir(), 'cx-tls-accept-${port}.out')
	os.rm(log) or {}
	prog := write_tmp('cx_tls_accept.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:${port}" {}]]\n' +
		'[?let [= \$c [\$net:accept \$l]]\n' + '[?let [= \$g [\$net:write-line \$c "220 cleartext"]]\n' +
		'[?let [= \$cmd [\$net:read-line \$c]]\n' +
		'[?let [= \$ack [\$net:write-line \$c "go ahead"]]\n' +
		'[?let [= \$s [\$net:tls-accept \$c {cert: "${cert}" key: "${key}"}]]\n' +
		'[?let [= \$line [\$net:read-line \$s]]\n' +
		'[?let [= \$w [\$net:write-line \$s \$line]]\n' +
		'  [\$net:read-line \$c]]]]]]]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${log} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut echoed := ''
	mut upgraded := false
	for _ in 0 .. 40 {
		mut tcp := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(120 * time.millisecond)
			continue
		}
		mut greet := []u8{len: 64}
		gn := tcp.read(mut greet) or { 0 }
		if greet[..gn].bytestr().trim_space() != '220 cleartext' {
			tcp.close() or {}
			break
		}
		tcp.write_string('STARTTLS\n') or {}
		mut ack := []u8{len: 64}
		an := tcp.read(mut ack) or { 0 }
		if ack[..an].bytestr().trim_space() != 'go ahead' {
			tcp.close() or {}
			break
		}
		mut ssl := mbedtls.new_ssl_conn(validate: false) or { break }
		ssl.connect(mut tcp, 'localhost') or { break }
		upgraded = true
		ssl.write_string('secret-over-tls\n') or {}
		mut rbuf := []u8{len: 64}
		rn := ssl.read(mut rbuf) or { 0 }
		echoed = rbuf[..rn].bytestr().trim_space()
		ssl.shutdown() or {}
		tcp.close() or {}
		break
	}
	assert upgraded, 'the client never completed a handshake against net:tls-accept'
	assert echoed == 'secret-over-tls', 'the upgraded socket did not echo over TLS; got: ${echoed}'
	// the consumed plaintext handle, read AFTER the server has answered
	mut out := ''
	for _ in 0 .. 40 {
		out = os.read_file(log) or { '' }
		if out.contains('CXER') {
			break
		}
		time.sleep(120 * time.millisecond)
	}
	assert out.contains('CXER4515'), 'a read on the socket tls-accept consumed must be CXER4515; got: ${out}'
}

// `cert`/`key` are REQUIRED: tls-accept is the SERVER side of the handshake
// and a server with no identity has nothing to present. The refusal is
// CXER4514 and it arrives BEFORE any handshake octet — the client is still
// sitting in cleartext.
fn test_net_tls_accept_without_an_identity_refuses() {
	port := pick_port() + 31
	log := os.join_path(os.temp_dir(), 'cx-tls-accept-noid-${port}.out')
	os.rm(log) or {}
	prog := write_tmp('cx_tls_accept_noid.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:${port}" {}]]\n' +
		'[?let [= \$c [\$net:accept \$l]]\n' + '  [\$net:tls-accept \$c {}]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${log} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut dialled := false
	for _ in 0 .. 40 {
		mut tcp := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(120 * time.millisecond)
			continue
		}
		dialled = true
		time.sleep(200 * time.millisecond)
		tcp.close() or {}
		break
	}
	assert dialled, 'could not reach the cx listener on ${port}'
	mut out := ''
	for _ in 0 .. 40 {
		out = os.read_file(log) or { '' }
		if out.contains('CXER') {
			break
		}
		time.sleep(120 * time.millisecond)
	}
	assert out.contains('CXER4514'), 'tls-accept with no cert/key must be CXER4514; got: ${out}'
}

// An ALREADY-TLS socket is CXER4522, not a second layer. §7's matrix gives
// this row no cell on an already-secured transport, and a second handshake
// over a secure socket is a caller bug rather than a degraded success.
fn test_net_tls_accept_on_a_secure_socket_refuses() {
	port := pick_port() + 32
	pair := tls_accept_pair()
	cert := pair.cert_path
	key := pair.key_path
	log := os.join_path(os.temp_dir(), 'cx-tls-accept-twice-${port}.out')
	os.rm(log) or {}
	prog := write_tmp('cx_tls_accept_twice.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tls "tls://127.0.0.1:${port}" {tls: {cert: "${cert}" key: "${key}"}}]]\n' +
		'[?let [= \$c [\$net:accept \$l]]\n' +
		'  [\$net:tls-accept \$c {cert: "${cert}" key: "${key}"}]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${log} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut handshook := false
	for _ in 0 .. 40 {
		mut tcp := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(120 * time.millisecond)
			continue
		}
		mut ssl := mbedtls.new_ssl_conn(validate: false) or { break }
		ssl.connect(mut tcp, 'localhost') or {
			tcp.close() or {}
			break
		}
		handshook = true
		time.sleep(200 * time.millisecond)
		ssl.shutdown() or {}
		tcp.close() or {}
		break
	}
	assert handshook, 'the implicit-TLS listener never completed a handshake on ${port}'
	mut out := ''
	for _ in 0 .. 40 {
		out = os.read_file(log) or { '' }
		if out.contains('CXER') {
			break
		}
		time.sleep(120 * time.millisecond)
	}
	assert out.contains('CXER4522'), 'tls-accept on an already-TLS socket must be CXER4522; got: ${out}'
}

// Mutual TLS: a `ca` in the map makes a client certificate REQUIRED, and a
// client that presents none fails the handshake — CXER4512, not a quiet
// acceptance. This is the half of `tls-accept` that cannot be measured
// without a peer, which is why it is here rather than in the corpus.
fn test_net_tls_accept_mutual_tls_refuses_a_certificateless_client() {
	port := pick_port() + 33
	pair := tls_accept_pair()
	cert := pair.cert_path
	key := pair.key_path
	log := os.join_path(os.temp_dir(), 'cx-tls-accept-mtls-${port}.out')
	os.rm(log) or {}
	prog := write_tmp('cx_tls_accept_mtls.cx', '[?lib \'cx-platform/net\' as=net]\n' +
		'[?let [= \$l [\$net:listen-tcp "tcp://127.0.0.1:${port}" {}]]\n' +
		'[?let [= \$c [\$net:accept \$l]]\n' +
		'  [\$net:tls-accept \$c {cert: "${cert}" key: "${key}" ca: "${cert}"}]]]\n')
	pid_s := os.execute('${cx_binary()} --allow-net ${prog} >${log} 2>&1 & echo \$!')
	pid := pid_s.output.trim_space().int()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut dialled := false
	for _ in 0 .. 40 {
		mut tcp := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(120 * time.millisecond)
			continue
		}
		dialled = true
		mut ssl := mbedtls.new_ssl_conn(validate: false) or {
			tcp.close() or {}
			break
		}
		// no client certificate is configured: the server asked for one and
		// this client has none, so the handshake must fail on BOTH sides.
		ssl.connect(mut tcp, 'localhost') or {
			tcp.close() or {}
			break
		}
		ssl.shutdown() or {}
		tcp.close() or {}
		break
	}
	assert dialled, 'could not reach the cx listener on ${port}'
	mut out := ''
	for _ in 0 .. 40 {
		out = os.read_file(log) or { '' }
		if out.contains('CXER') {
			break
		}
		time.sleep(120 * time.millisecond)
	}
	assert out.contains('CXER4512'), 'a mutual-TLS handshake with no client certificate must be CXER4512; got: ${out}'
}
