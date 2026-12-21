// http_tls_resumption_test.v — cx-platform-net#21 (c): a TLS listener issues
// session tickets, so a client that reconnects with one resumes its session
// without a private-key operation. A server handshake used to be one such
// operation every time (~12 ms for RSA-4096, ~1-2 ms for P-256 under mbedtls),
// so a reconnect wave paid a full handshake per client. The ticket keys live
// only in the server process's memory and rotate every lifetime.
// The client is the system openssl (the harness's tool, tls_loopback_pair.v):
// the first connection saves the session it was given, every later one
// offers it. The listener runs four reactors (CX_HTTP_N=4), each with its own
// TLS server context, and the kernel hands each reconnect to any of them: the
// ticket keys are the LISTENER's, so all six reconnects resume (with keys per
// reactor a reconnect resumed only on the issuing reactor — 1 in 4; the loop's
// e5d20372b tick went red on exactly that).
module main

import net
import os
import testenv
import time

fn tr_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	l.close() or {}
	return port
}

fn tr_client(openssl string, port int, sess string, save bool) string {
	flag := if save { '-sess_out' } else { '-sess_in' }
	cmd := "printf 'GET / HTTP/1.1\\r\\nHost: localhost\\r\\nConnection: close\\r\\n\\r\\n' | ${openssl} s_client -connect 127.0.0.1:${port} -servername localhost ${flag} ${sess} -ign_eof 2>&1"
	return os.execute(cmd).output
}

fn test_a_reconnecting_client_resumes_its_session_from_a_ticket() {
	openssl := os.find_abs_path_of_executable('openssl') or {
		panic('openssl not on PATH: this repository runs its TLS tests with the system openssl (tls_loopback_pair.v)')
	}
	pair := gen_tls_loopback_pair()
	port := tr_free_port()
	prog := os.join_path(os.temp_dir(), 'tls_resume_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/http' as=http]\n" +
		"[\$http:serve 'tls://127.0.0.1:${port}' [?fn (\$r) [response status=200 [body \"hello\"]]]\n" +
		"  {block: true, tls: {cert: '${pair.cert_path}', key: '${pair.key_path}'}}]\n") or {
		panic(err)
	}
	log := os.join_path(os.temp_dir(), 'tls_resume_${os.getpid()}.log')
	pid := os.execute('CX_HTTP_N=4 CX_TLS_STATS=1 ${testenv.cx_bin()} --allow-net --allow-read ${prog} >${log} 2>&1 & echo \$!').output.trim_space()
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut up := false
	for _ in 0 .. 100 {
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(100 * time.millisecond)
			continue
		}
		c.close() or {}
		up = true
		break
	}
	assert up, 'the TLS listener never came up: ${os.read_file(log) or { '' }}'
	sess := os.join_path(os.temp_dir(), 'tls_resume_${os.getpid()}.sess')
	first := tr_client(openssl, port, sess, true)
	assert first.contains('hello'), first
	assert first.contains('New, TLSv1.3'), 'the first connection is a full TLS 1.3 handshake: ${first}'
	for i in 0 .. 6 {
		again := tr_client(openssl, port, sess, false)
		assert again.contains('hello'), again
		assert again.contains('Reused, TLSv1.3'), 'reconnect ${i + 1} of 6 offered the ticket it was issued and was not resumed (a reactor that did not issue it must still open it): ${again}'
	}
	time.sleep(200 * time.millisecond)
	slog := os.read_file(log) or { '' }
	assert slog.contains('cx-tls: handshakes=7 resumed=6'), 'the server counts the six resumptions: ${slog}'
}
