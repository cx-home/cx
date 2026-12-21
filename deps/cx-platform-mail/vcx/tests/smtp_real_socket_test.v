// smtp_real_socket_test.v — the REAL-SOCKET gate for cx-platform/smtp
// (spec/03-approved/platform/smtp.md §9.3; #1085, RULED: 1085-a, 1085-b).
//
// conformance/platform/smtp.cxd grades the whole pure half offline: every
// hostile input there is a `bytes` argument to `server-step` with no
// listener, no port and no capability, which is what §2.1 makes possible
// and what a corpus that needed a socket could not be. What it CANNOT
// grade is the half of §8 that needs a peer on the other end of a
// connection, and the driver behavior §3.6 specifies. That is this file.
//
// Two shapes, and the second is the reason this file is worth having:
//
//   1. OUR `serve` and OUR `submit`, in two real processes over loopback.
//      A client and a server written against two separate readings of
//      RFC 5321 disagree at exactly the places that matter, and the only
//      way to know they do not is to run them against each other (§1).
//   2. A scripted V-side server that answers the four hostile replies our
//      own server never sends — a `554` greeting, a `550` on RCPT, a close
//      mid-DATA, a `535` — because CXER5700, 5704, 5705 and 5708 are
//      `submit` READING a reply, and our own server is too well-behaved
//      to produce them.
//
// The FULL mail-interop lane (the compatibility matrix, the provider rows,
// the two-process lane run per commit) is #1417's, not this file's. This
// is the landing gate: it proves the seam works on a socket at all.

module main

import net
import os
import testenv
import time

// Disjoint PID + nanosecond-salted band (28800-28895, seven ports per
// run) so concurrent `v test vcx/tests/` gate processes do not collide —
// the same discipline http_h2_serve_test.v uses, in its own band.
fn smtp_ports() (int, int, int, int, int, int, int) {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 13
	base := 28800 + int(salt) * 7
	return base, base + 1, base + 2, base + 3, base + 4, base + 5, base + 6
}

// The self-signed localhost cert/key this lane's implicit-TLS listener
// presents (the same generator imap_real_socket_test.v uses — dialled with
// tls-verify:false so only the handshake mechanics matter) -- KEY-1
// (owner Letter 13 = (a), RULED: D59a): minted at run time after all, into
// the ignored build dir, by shelling out to the system openssl (the V fork
// exposes no certificate generator -- `grep x509write
// vlib/net/mbedtls/mbedtls.c.v` finds only linker flags, no V binding); a
// committed private key is a liability this suite no longer carries.
fn smtp_tls_pair() TlsLoopbackPair {
	return gen_tls_loopback_pair()
}

fn smtp_write_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

// ── the cx server / client programs ─────────────────────────────────────

fn smtp_server_prog(port int, mode string, cert string, key string) string {
	bind := if mode == 'tls' { 'tls://127.0.0.1:${port}' } else { 'tcp://127.0.0.1:${port}' }
	mut policy := '[smtp-policy hostname="mx.test" tls=:none]'
	mut opts := '{block: true, policy: ${policy}}'
	if mode == 'tls' {
		policy = '[smtp-policy hostname="mx.test" tls=:required [credential authcid="tim" secret="tanstaaftanstaaf"]]'
		opts = '{block: true, policy: ${policy}, tls: {cert: "${cert}", key: "${key}"}}'
	}
	if mode == 'starttls' {
		// RULED: 1421-a — the STARTTLS listener: a `tcp://` bind (the MX
		// port shape) carrying the identity the upgrade presents. The
		// policy is the same one the implicit-TLS row uses, which is the
		// point: one policy, two ways of reaching a protected session.
		policy = '[smtp-policy hostname="mx.test" tls=:required [credential authcid="tim" secret="tanstaaftanstaaf"]]'
		opts = '{block: true, policy: ${policy}, tls: {cert: "${cert}", key: "${key}"}}'
	}
	if mode == 'nodsn' {
		// §4.1's DSN row needs a server that does NOT advertise it; the
		// policy toggle is how a deployment says so.
		policy = '[smtp-policy hostname="mx.test" tls=:none dsn=false]'
		opts = '{block: true, policy: ${policy}}'
	}
	if mode == 'badh' {
		// §3.6 — handler-output validation is FAIL-CLOSED. A handler that
		// returns something that is not an [smtp-verdict] is the CX
		// caller's fault (CXER5714) and the peer must see 451 4.3.0, never
		// an accept: a permanent failure destroys the message while a
		// temporary one asks the sender to try again, and a handler bug is
		// not evidence that the mail is undeliverable.
		return "[?lib 'cx-platform/smtp']\n" + '[$smtp:serve "${bind}"\n' +
			'  [?fn (\$d) "not-a-verdict"]\n' + '  ${opts}]\n'
	}
	if mode == 'rcpt' {
		// R-SMTP-2 (a) — the per-RCPT verdict. `gone@d.example` is refused
		// 550 5.1.1 INSIDE the dialogue, which is the only refusal that
		// generates no backscatter at all.
		opts = '{block: true, policy: ${policy}, rcpt-handler: [?fn (\$e \$p) ' +
			'[?if [$contains [$string [$last \$e/rcpt-to]] "gone@"] ' +
			'[then [smtp-verdict disposition=:reject code=550 enhanced="5.1.1" text="User unknown"]] ' +
			'[else [smtp-verdict disposition=:accept]]]]}'
	}
	// [body] is the delivered OCTETS (smtp.md §3.4), so the handler decodes
	// them as UTF-8 to log the text — `$string` of a bytes value writes its
	// canonical literal (cx-private#1843 §18; cx-platform-mail#8).
	return "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/bytes' as=bytes]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" + '[$smtp:serve "${bind}"\n' +
		'  [?fn (\$d) [?let [= \$w [\$io:write-line [\$env:stdout] [\$concat "DELIVERED<" [\$bytes:to-string-utf8 [\$first \$d/body]] ">|END|"]]]\n' +
		'            [smtp-verdict disposition=:accept id="q1"]]]\n' + '  ${opts}]\n'
}

fn smtp_client_prog(port int, scheme string, rcpts string, auth string, body string) string {
	mut auth_arg := '{}'
	if auth != '' {
		auth_arg = auth
	}
	mut env_children := ''
	for r in rcpts.split(',') {
		env_children += ' [rcpt-to "${r}"]'
	}
	tls := if scheme == 'smtps' { ':required' } else { ':none' }
	return "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/bytes']\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + "[?lib 'cx-stdlib/env' as=env]\n" +
		"[?lib 'cx-stdlib/strings' as=strings]\n" + '[?let [= \$r [\$smtp:submit "${scheme}://127.0.0.1:${port}"\n' +
		'              [envelope [mail-from "a@b.example"]${env_children}]\n' +
		'              [\$bytes:from-string-utf8 "${body}"]\n' + '              ${auth_arg}\n' +
		'              {hostname: "client.test", tls-verify: "false", policy: [smtp-policy hostname="client.test" tls=${tls}]}]]\n' +
		'  [\$io:write-line [\$env:stdout]\n' +
		'    [\$concat "RESULT<" [\$string \$r@accepted] "|" [\$string \$r@code] "|"\n' +
		'             [\$strings:join [?for [in \$x \$r/rcpt] [yield [\$concat [\$string \$x@address] "=" [\$string \$x@code]]]] ","] ">"]]]\n'
}

// ── process plumbing (the http_h2_serve_test.v discipline) ──────────────
// The spawned pid must be ALIVE at every poll: alive-but-not-listening is
// "still starting", and listening-but-dead is someone ELSE's process on
// our port. A launcher that cannot tell its own server from a stranger's
// has no health check at all (deployment.md §1-2).

fn smtp_pid_alive(pid string) bool {
	if pid == '' {
		return false
	}
	return os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

fn smtp_wait_own_listener(pid string, port int) bool {
	deadline := time.now().add(15 * time.second)
	for time.now() < deadline {
		if !smtp_pid_alive(pid) {
			return false
		}
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(60 * time.millisecond)
			continue
		}
		c.close() or {}
		if !smtp_listener_is(pid, port) {
			// a neighbour answers on this port: ours is still starting, or
			// lost the bind and exits (the pid check above ends the wait)
			time.sleep(50 * time.millisecond)
			continue
		}
		return true
	}
	return false
}

// smtp_listener_is: the listener on `port` is `pid`'s, read back from the OS
// (lsof, else ss — the shape test_real_socket_omitted_host_binds_loopback in
// cx-platform-net reads it with). Concurrent suites salt ports into bands that
// overlap, and the loop runs the socket suites side by side: a readiness probe
// that any listener answered adopted a neighbour's server while ours had lost
// the bind (cx-platform-net#18, cx-platform-xap#24). With neither tool on the
// box the dial alone decides, as before.
fn smtp_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

struct SmtpFixtureServer {
	pid  string
	log  string
	port int
}

fn smtp_start_server(mode string) ?SmtpFixtureServer {
	pair := smtp_tls_pair()
	cert := pair.cert_path
	key := pair.key_path
	for _ in 0 .. 6 {
		p1, p2, p3, p4, p5, _, p7 := smtp_ports()
		port := match mode {
			'tls' { p2 }
			'rcpt' { p3 }
			'starttls' { p4 }
			'badh' { p5 }
			'nodsn' { p7 }
			else { p1 }
		}
		log := os.join_path(os.temp_dir(), 'smtp_srv_${mode}_${os.getpid()}.log')
		prog := smtp_write_tmp('smtp_srv_${mode}_${os.getpid()}.cx', smtp_server_prog(port,
			mode, cert, key))
		pid_s := os.execute('${testenv.cx_bin()} --allow-net --allow-write ${prog} >${log} 2>&1 & echo \$!')
		pid := pid_s.output.trim_space()
		if smtp_wait_own_listener(pid, port) {
			testenv.reap_with_parent(pid)
			return SmtpFixtureServer{
				pid:  pid
				log:  log
				port: port
			}
		}
		if pid != '' {
			os.execute('kill ${pid} 2>/dev/null')
		}
		time.sleep(120 * time.millisecond)
	}
	return none
}

fn smtp_stop_server(pid string) {
	if pid != '' {
		os.execute('kill ${pid} 2>/dev/null')
	}
}

// The client grants are BOTH scoped and BOTH necessary (§10, net.md §4.5):
//
//   --allow-net=127.0.0.1:<port>  a BARE --allow-net does not reach
//     loopback or a private range. That is not an oversight in the grant
//     model — it is the rule that stops a program granted "the network"
//     from reaching the operator's own machine — and it means every one of
//     these clients dials a literal loopback address and needs the §4.5
//     override naming the port. `smtp.md` §10 says so in as many words, and
//     a lane that passed a bare --allow-net was measuring the REFUSAL, not
//     the protocol.
//   --allow-write  every client program writes its result to stdout with
//     [$io:write-line], which is a write capability.
//
// `port == 0` is the one case that needs no net grant at all: a program
// refused before any connection (a client URL handed to `listen`).
fn smtp_run_client(prog_src string, port int) string {
	prog := smtp_write_tmp('smtp_cli_${os.getpid()}_${time.now().unix_nano()}.cx', prog_src)
	net_grant := if port > 0 { '--allow-net=127.0.0.1:${port}' } else { '--allow-net' }
	r := os.execute('${testenv.cx_bin()} ${net_grant} --allow-write ${prog} 2>&1')
	return r.output
}

// ── 1. plaintext submit, end to end ─────────────────────────────────────

fn test_plaintext_submit_round_trips() {
	srv := smtp_start_server('plain') or {
		assert false, 'the cx smtp server did not start on a free port'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	out := smtp_run_client(smtp_client_prog(srv.port, 'smtp', 'c@d.example', '',
		'Subject: hi\\r\\n\\r\\nhello\\r\\n'), srv.port)
	assert out.contains('RESULT<true|'), 'submit did not report acceptance: ${out}'
	// The body reached the handler, dot-unstuffed and otherwise untouched.
	time.sleep(200 * time.millisecond)
	log := os.read_file(srv.log) or { '' }
	assert log.contains('DELIVERED<Received: from client.test'), 'the handler did not see §5.6\'s one prepended Received: header: ${log}'
	assert log.contains('Subject: hi'), 'the handler never saw the message: ${log}'
}

// ── 2. §6.4 — the module never modifies a message ───────────────────────

fn test_no_modification_byte_equality_over_a_socket() {
	srv := smtp_start_server('plain') or {
		assert false, 'the cx smtp server did not start on a free port'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	// Every shape a rewriter is tempted to touch: a lower-case header
	// name, a duplicated header, a folded header, a trailing-whitespace
	// line, and a dot-led body line (which crosses the wire dot-stuffed
	// and must arrive unstuffed and identical).
	body := 'subject: Lower\\r\\nX-Dup: one\\r\\nX-Dup: two\\r\\nX-Folded: a\\r\\n\\tb\\r\\n\\r\\n.leading\\r\\nplain\\r\\n'
	out := smtp_run_client(smtp_client_prog(srv.port, 'smtp', 'c@d.example', '', body), srv.port)
	assert out.contains('RESULT<true|'), 'submit was refused: ${out}'
	time.sleep(200 * time.millisecond)
	log := os.read_file(srv.log) or { '' }
	start := log.index('DELIVERED<') or {
		assert false, 'no delivery in the server log: ${log}'
		return
	}
	// The terminator is `>|END|` and not `>`: a delivered message CONTAINS
	// `>` (the `for <c@d.example>` of §5.6's own Received: line, for one), so
	// a reader that stopped at the first one would compare the first 40
	// octets of the hop header and call §6.4 measured.
	end := log.index_after('>|END|', start) or { log.len }
	got := log[start + 'DELIVERED<'.len..end]
	// The handler's projection collapses CRLF to the literal it printed,
	// so what is compared is the header set and the dot-led line — the
	// parts a rewriter would have changed.
	assert got.contains('subject: Lower'), 'the header case was rewritten: ${got}'
	assert got.contains('X-Dup: one') && got.contains('X-Dup: two'), 'a duplicated header was collapsed: ${got}'
	assert got.contains('.leading'), 'the dot-led body line did not survive unstuffing: ${got}'
	assert !got.contains('..leading'), 'the dot-led body line was left stuffed: ${got}'
	assert !got.contains('Message-ID'), 'a Message-ID was synthesized — §6.4 forbids it'
	// §5.6 — exactly ONE Received:, prepended, and nothing else added.
	assert got.contains('Received: from client.test'), 'the one Received: header of §5.6 was not prepended: ${got}'
	assert got.count('Received:') == 1, 'more than one Received: header was added: ${got}'
	assert got.index('Received:') or { -1 } == 0, 'the Received: header was not PREPENDED: ${got}'
}

// ── 3. implicit TLS + AUTH PLAIN ────────────────────────────────────────

fn test_implicit_tls_and_auth_plain() {
	srv := smtp_start_server('tls') or {
		assert false, 'the implicit-TLS cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	auth := '[sasl-auth mechanism=:plain authcid="tim" secret="tanstaaftanstaaf"]'
	out := smtp_run_client(smtp_client_prog(srv.port, 'smtps', 'c@d.example', auth,
		'Subject: tls\\r\\n\\r\\nhello\\r\\n'), srv.port)
	assert out.contains('RESULT<true|'), 'the implicit-TLS submission was refused: ${out}'
	time.sleep(200 * time.millisecond)
	log := os.read_file(srv.log) or { '' }
	assert log.contains('DELIVERED<Received: from client.test'), 'the handler did not see §5.6\'s one prepended Received: header: ${log}'
	assert log.contains('Subject: tls'), 'the handler never saw the TLS message: ${log}'
}

// A credential from the SECRETS SEAM (cx-platform-connector#13, RULED:
// SEC-1): the secret rides as a CHILD of the [sasl-auth] — an attribute holds
// a scalar and a seam secret is not one — and is consumed where AUTH writes it
// to the wire. The deployment's ONE handle names the pair `user:secret`, so
// with no authcid= it is split where it is consumed. `[?secret …]` is the very
// marker the seam answers with.
fn test_implicit_tls_and_auth_plain_from_a_sealed_credential() {
	srv := smtp_start_server('tls') or {
		assert false, 'the implicit-TLS cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	auth := '[sasl-auth [secret [?secret "tim:tanstaaftanstaaf"]]]'
	out := smtp_run_client(smtp_client_prog(srv.port, 'smtps', 'c@d.example', auth,
		'Subject: sealed\\r\\n\\r\\nhello\\r\\n'), srv.port)
	assert out.contains('RESULT<true|'), 'a submission authenticated by a sealed credential was refused: ${out}'
	assert !out.contains('tanstaaf'), 'the sealed credential reached the program output: ${out}'
}

fn test_auth_plain_with_a_wrong_secret_is_refused() {
	srv := smtp_start_server('tls') or {
		assert false, 'the implicit-TLS cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	auth := '[sasl-auth mechanism=:plain authcid="tim" secret="wrong"]'
	out := smtp_run_client(smtp_client_prog(srv.port, 'smtps', 'c@d.example', auth,
		'Subject: nope\\r\\n\\r\\nx\\r\\n'), srv.port)
	// CXER5708 — the peer rejected the credential. The reply rides the err
	// so a caller can tell "bad password" from "token expired".
	assert out.contains('CXER5708'), 'a bad credential did not surface CXER5708: ${out}'
}

// ── 4. the per-RCPT verdict, and partial acceptance as a VALUE ──────────

fn test_partial_rcpt_acceptance_is_a_value() {
	srv := smtp_start_server('rcpt') or {
		assert false, 'the rcpt-handler cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	out := smtp_run_client(smtp_client_prog(srv.port, 'smtp', 'c@d.example,gone@d.example',
		'', 'Subject: partial\\r\\n\\r\\nhello\\r\\n'), srv.port)
	// One recipient accepted, one refused 550 INSIDE the dialogue — and
	// the DATA still went, because a transport that raised on the first
	// bad recipient would make "send to 200 people, 1 of whom has left the
	// company" undeliverable (§3.1).
	assert out.contains('RESULT<true|'), 'the message was not accepted for the good recipient: ${out}'
	assert out.contains('c@d.example=250'), 'the good recipient was not accepted: ${out}'
	assert out.contains('gone@d.example=550'), 'the unknown recipient was not refused 550 in the dialogue: ${out}'
}

// ── 5. the pipelined batch, driven raw ──────────────────────────────────

fn test_server_answers_a_pipelined_batch_in_order() {
	srv := smtp_start_server('plain') or {
		assert false, 'the cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	mut c := net.dial_tcp('127.0.0.1:${srv.port}') or {
		assert false, 'dial: ${err}'
		return
	}
	defer {
		c.close() or {}
	}
	c.set_read_timeout(10 * time.second)
	greeting := smtp_read_reply(mut c)
	assert greeting.starts_with('220 '), 'greeting: ${greeting}'
	c.write('EHLO pipelining.test\r\n'.bytes()) or {
		assert false, 'write EHLO: ${err}'
		return
	}
	ehlo := smtp_read_reply(mut c)
	assert ehlo.contains('PIPELINING'), 'PIPELINING was not advertised: ${ehlo}'
	// ONE write, five commands (RFC 2920 §3.1). The reply COUNT and ORDER
	// are the invariant a pipelining client's positional matching depends
	// on: a server that coalesced or reordered would desynchronize every
	// pipelining client on the internet.
	c.write(('MAIL FROM:<a@b.example>\r\n' + 'RCPT TO:<c@d.example>\r\n' +
		'RCPT TO:<e@f.example>\r\n' + 'RCPT TO:<g@h.example>\r\n' + 'DATA\r\n').bytes()) or {
		assert false, 'write batch: ${err}'
		return
	}
	mut codes := []string{}
	for _ in 0 .. 5 {
		r := smtp_read_reply(mut c)
		if r.len < 3 {
			break
		}
		codes << r[..3]
	}
	assert codes == ['250', '250', '250', '250', '354'], 'a five-command batch was not answered with five replies in order: ${codes}'
}

// smtp_read_reply reads one complete reply group off a raw socket. It is
// deliberately the weakest possible reader — the 4th octet is not `-` —
// because this file is testing the SERVER, and a clever client-side reader
// here would be a second implementation of the thing under test.
fn smtp_read_reply(mut c net.TcpConn) string {
	mut buf := []u8{}
	for {
		mut one := []u8{len: 1}
		n := c.read(mut one) or { break }
		if n <= 0 {
			break
		}
		buf << one[0]
		if buf.len >= 2 && buf[buf.len - 2] == `\r` && buf[buf.len - 1] == `\n` {
			// find the start of the last line
			mut start := 0
			mut i := buf.len - 3
			for i >= 1 {
				if buf[i - 1] == `\n` {
					start = i
					break
				}
				i--
			}
			last := buf[start..].bytestr()
			if last.len < 4 || last[3] != `-` {
				return buf.bytestr().trim_right('\r\n')
			}
		}
		if buf.len > 65536 {
			break
		}
	}
	return buf.bytestr().trim_right('\r\n')
}

// ── 6. the four codes only a hostile PEER can produce ───────────────────
//
// Our own server is too well-behaved to answer a 554 greeting, a 550 on
// MAIL, a 535, or to close mid-DATA — so a fixture that drove only our own
// server could never measure CXER5700, 5704, 5705 or 5708 at all. This
// scripted server exists for exactly those four rows, and it is a dozen
// lines because it does nothing but read a line and write the next
// scripted reply.

fn smtp_script_server(port int, script []string, cut_after int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:${port}') or { return }
	defer {
		l.close() or {}
	}
	mut c := l.accept() or { return }
	defer {
		c.close() or {}
	}
	c.set_read_timeout(10 * time.second)
	for i, line in script {
		c.write(line.bytes()) or { return }
		if cut_after >= 0 && i == cut_after {
			return // close mid-transaction — CXER5705's vector
		}
		// read one command line (or the whole body, whose terminator we
		// simply wait for) before the next scripted reply
		mut got := []u8{}
		for {
			mut one := []u8{len: 1}
			n := c.read(mut one) or { return }
			if n <= 0 {
				return
			}
			got << one[0]
			if got.len >= 2 && got[got.len - 2] == `\r` && got[got.len - 1] == `\n` {
				break
			}
		}
	}
}

fn smtp_free_script_port() int {
	_, _, _, p4, _, _, _ := smtp_ports()
	return p4
}

fn smtp_drive_script(script []string, cut_after int, rcpt string) string {
	port := smtp_free_script_port()
	spawn smtp_script_server(port, script, cut_after)
	time.sleep(200 * time.millisecond)
	return smtp_run_client(smtp_client_prog(port, 'smtp', rcpt, '', 'Subject: x\\r\\n\\r\\ny\\r\\n'),
		port)
}

fn test_a_non_220_greeting_is_cxer5700() {
	out := smtp_drive_script(['554 5.3.2 No SMTP service here\r\n'], -1, 'c@d.example')
	assert out.contains('CXER5700'), 'a 554 greeting did not surface CXER5700: ${out}'
}

fn test_a_well_formed_refusal_is_cxer5704() {
	out := smtp_drive_script([
		'220 scripted.test ESMTP\r\n',
		// No PIPELINING: this row is about the REFUSAL code, and a script
		// that advertises the extension makes the client send MAIL+RCPT+DATA
		// as one group, which a one-reply script then answers short — a real
		// CXER5702, measured by the row below instead of this one.
		'250 scripted.test\r\n',
		'550 5.7.1 Sender denied\r\n',
	], -1, 'c@d.example')
	assert out.contains('CXER5704'), 'a 550 on MAIL FROM did not surface CXER5704: ${out}'
}

fn test_a_close_mid_transaction_is_cxer5705() {
	out := smtp_drive_script([
		'220 scripted.test ESMTP\r\n',
		// No PIPELINING, for the reason the row above gives.
		'250 scripted.test\r\n',
	], 1, 'c@d.example')
	assert out.contains('CXER5705'), 'a close after EHLO did not surface CXER5705: ${out}'
}

// ── 7. server-side STARTTLS (RFC 3207, RULED: 1421-a) ───────────────────

fn test_a_tcp_bind_that_would_advertise_starttls_without_an_identity_is_refused_at_bind() {
	// A `tcp://` bind whose policy is not `tls=:none` WILL advertise
	// `250-STARTTLS`, so it must carry the `cert`/`key` the upgrade
	// presents. Without them it would advertise an upgrade it cannot
	// perform — §6.2's harder failure to read, because a failed upgrade
	// never falls back to cleartext and the client has already committed
	// by the time it is visible. So the refusal is at BIND, where a
	// deployment can act on it, and an advertised upgrade is always one
	// this listener can perform. This test is what stops that refusal from
	// quietly becoming a silent cleartext downgrade later.
	p1, _, _, _, _, _, _ := smtp_ports()
	prog := "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$r [\$smtp:listen "tcp://127.0.0.1:${p1}" {policy: [smtp-policy hostname="mx.test" tls=:required]}]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "R<" [\$string \$r@code] ">"]]]\n'
	out := smtp_run_client(prog, p1)
	assert out.contains('CXER5706'), 'a tcp:// bind under tls=:required with no cert/key was not refused CXER5706: ${out}'
}

// The whole upgrade, in two processes: OUR client dials `smtp://` under
// `tls=:required` — which refuses to send a credential or a message octet
// until the connection is protected — against OUR server on a `tcp://`
// bind carrying an identity. It passes only if the server advertised
// `250-STARTTLS`, accepted the command, performed the server-role
// handshake (`net:tls-accept`), resumed the session without re-greeting,
// answered the second `EHLO` with `AUTH`, and then took the message.
fn test_starttls_upgrade_authenticates_and_delivers_over_a_tcp_bind() {
	srv := smtp_start_server('starttls') or {
		assert false, 'the STARTTLS cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	auth := '[sasl-auth mechanism=:plain authcid="tim" secret="tanstaaftanstaaf"]'
	out := smtp_run_client(smtp_starttls_client_prog(srv.port, auth, 'Subject: starttls\\r\\n\\r\\nhello\\r\\n'),
		srv.port)
	assert out.contains('RESULT<true|'), 'the STARTTLS submission was refused: ${out}'
	time.sleep(200 * time.millisecond)
	log := os.read_file(srv.log) or { '' }
	assert log.contains('DELIVERED<Received: from client.test'), 'the handler did not see §5.6\'s one prepended Received: header: ${log}'
	assert log.contains('Subject: starttls'), 'the handler never saw the upgraded message: ${log}'
}

// The same listener, read by a RAW client that does what a stripping
// attacker's victim would do: it sees `250-STARTTLS`, ignores it, and
// tries to authenticate in the clear. Under `tls=:required` that is `530
// 5.7.0` — the credential never crosses the cleartext connection, and the
// advertisement it skipped is right there in the same EHLO response.
fn test_the_starttls_listener_advertises_it_and_refuses_cleartext_auth() {
	srv := smtp_start_server('starttls') or {
		assert false, 'the STARTTLS cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	mut c := net.dial_tcp('127.0.0.1:${srv.port}') or {
		assert false, 'could not reach the STARTTLS listener: ${err}'
		return
	}
	defer {
		c.close() or {}
	}
	c.set_read_timeout(10 * time.second)
	greeting := smtp_raw_reply(mut c)
	assert greeting.starts_with('220 '), 'the listener did not greet 220: ${greeting}'
	c.write_string('EHLO probe.test\r\n') or {
		assert false, 'EHLO could not be written: ${err}'
		return
	}
	ehlo := smtp_raw_reply(mut c)
	assert ehlo.contains('250-STARTTLS') || ehlo.contains('250 STARTTLS'), 'the tcp:// listener did not advertise STARTTLS: ${ehlo}'
	// tim/tanstaaftanstaaf, base64 of "\0tim\0tanstaaftanstaaf" — the
	// CORRECT credential, so what is measured is the cleartext refusal and
	// not a bad password.
	c.write_string('AUTH PLAIN AHRpbQB0YW5zdGFhZnRhbnN0YWFm\r\n') or {
		assert false, 'AUTH could not be written: ${err}'
		return
	}
	refusal := smtp_raw_reply(mut c)
	assert refusal.starts_with('530 '), 'a cleartext AUTH under tls=:required was not refused 530: ${refusal}'
	c.write_string('QUIT\r\n') or {}
}

// smtp_raw_reply reads ONE reply — every continuation line of a multiline
// one (RFC 5321 §4.2.1: `250-` continues, `250 ` ends) — off a raw socket.
// It is here rather than borrowed from the client because the point of
// these rows is to read the wire with nothing of ours in between.
fn smtp_raw_reply(mut c net.TcpConn) string {
	mut acc := ''
	for _ in 0 .. 64 {
		mut buf := []u8{len: 4096}
		n := c.read(mut buf) or { return acc }
		if n <= 0 {
			return acc
		}
		acc += buf[..n].bytestr()
		lines := acc.split('\r\n')
		// complete when the last COMPLETE line is a final one (`NNN ` with
		// a space, not `NNN-`), which is what ends a reply.
		if lines.len >= 2 {
			last := lines[lines.len - 2]
			if last.len >= 4 && last[3] == ` ` {
				return acc
			}
		}
	}
	return acc
}

fn smtp_starttls_client_prog(port int, auth string, body string) string {
	// `smtp://` under `tls=:required`: the client MUST upgrade before it
	// sends anything that matters, and refuses outright if the server does
	// not advertise the upgrade (§6.2's stripping defense).
	return "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/bytes']\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + "[?lib 'cx-stdlib/env' as=env]\n" +
		"[?lib 'cx-stdlib/strings' as=strings]\n" + '[?let [= \$r [\$smtp:submit "smtp://127.0.0.1:${port}"\n' +
		'              [envelope [mail-from "a@b.example"] [rcpt-to "c@d.example"]]\n' +
		'              [\$bytes:from-string-utf8 "${body}"]\n' + '              ${auth}\n' +
		'              {hostname: "client.test", tls-verify: "false", policy: [smtp-policy hostname="client.test" tls=:required]}]]\n' +
		'  [\$io:write-line [\$env:stdout]\n' +
		'    [\$concat "RESULT<" [\$string \$r@accepted] "|" [\$string \$r@code] "|"\n' +
		'             [\$strings:join [?for [in \$x \$r/rcpt] [yield [\$concat [\$string \$x@address] "=" [\$string \$x@code]]]] ","] ">"]]]\n'
}

// ── 8. CXER5714 — the handler's own fault, fail-closed to a 451 ────────

fn test_a_handler_that_is_not_a_verdict_is_cxer5714_and_a_451() {
	srv := smtp_start_server('badh') or {
		assert false, 'the bad-handler cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	// Driven raw, because the thing being measured is what the PEER sees:
	// our own `submit` would report the 451 as CXER5704 (a well-formed 4xx
	// refusal), which is the correct client-side reading and says nothing
	// about whose fault it was. The CXER5714 stamp is the SERVER's, and it
	// rides the reply text.
	mut c := net.dial_tcp('127.0.0.1:${srv.port}') or {
		assert false, 'dial: ${err}'
		return
	}
	defer {
		c.close() or {}
	}
	c.set_read_timeout(10 * time.second)
	assert smtp_read_reply(mut c).starts_with('220 '), 'no greeting'
	for cmd in ['EHLO h.test\r\n', 'MAIL FROM:<a@b.example>\r\n', 'RCPT TO:<c@d.example>\r\n',
		'DATA\r\n'] {
		c.write(cmd.bytes()) or {
			assert false, 'write ${cmd}: ${err}'
			return
		}
		smtp_read_reply(mut c)
	}
	c.write('Subject: x\r\n\r\nbody\r\n.\r\n'.bytes()) or {
		assert false, 'write body: ${err}'
		return
	}
	final := smtp_read_reply(mut c)
	assert final.starts_with('451 4.3.0'), 'a non-verdict handler did not defer 451 4.3.0: ${final}'
	assert final.contains('CXER5714'), 'the 451 did not name CXER5714: ${final}'
}

// ── 9. CXER5707 — an MTA-STS :enforce policy the host cannot satisfy ───

fn test_an_mta_sts_enforce_policy_the_host_does_not_match_is_cxer5707() {
	// §6.3 — the policy is consumed as a VALUE (fetching one is DNS plus
	// HTTPS and this module is neither). `127.0.0.1` matches none of the
	// [mx] patterns, so the refusal lands BEFORE the connection: an
	// enforcing policy checked after the credential has left is not an
	// enforcing policy. It therefore needs no listener at all — which is
	// exactly why the check is worth having.
	_, _, _, _, _, p6, _ := smtp_ports()
	prog := "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/bytes']\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + "[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$r [\$smtp:submit "smtp://127.0.0.1:${p6}"\n' +
		'              [envelope [mail-from "a@b.example"] [rcpt-to "c@d.example"]]\n' +
		'              [\$bytes:from-string-utf8 "Subject: x\\r\\n\\r\\ny\\r\\n"]\n' + '              {}\n' +
		'              {hostname: "client.test", tls-policy: [mta-sts mode=:enforce [mx "*.example.com"]]}]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "R<" [\$string \$r@code] ">"]]]\n'
	out := smtp_run_client(prog, p6)
	assert out.contains('CXER5707'), 'a non-matching MTA-STS :enforce policy did not surface CXER5707: ${out}'
}

// ── 10. §4.3 — the pipelined group, end to end and desynchronized ──────

fn test_a_pipelined_submit_matches_replies_by_position() {
	srv := smtp_start_server('plain') or {
		assert false, 'the cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	// `:always` drives the path whether or not the peer advertised it —
	// which is what the option is for (§4.3). Three recipients means a
	// five-command group, so a client that matched replies by CODE rather
	// than by POSITION would still look right on a all-250 run; what this
	// measures is that the per-recipient rows come back in the order the
	// recipients went out, which is the property the desync case below
	// breaks.
	prog := smtp_client_prog(srv.port, 'smtp', 'a@d.example,b@d.example,c@d.example',
		'', 'Subject: pipe\r\n\r\nhello\r\n').replace('tls-verify: "false"', 'tls-verify: "false", pipelining: ":always"')
	out := smtp_run_client(prog, srv.port)
	assert out.contains('RESULT<true|'), 'the pipelined submission was refused: ${out}'
	assert out.contains('a@d.example=250,b@d.example=250,c@d.example=250'), 'the pipelined replies did not come back in command order: ${out}'
}

fn test_a_pipelined_group_answered_with_an_extra_reply_is_cxer5702() {
	// The response-confusion vector: the scripted server answers the
	// five-command group (MAIL + one RCPT + DATA is three, so this script
	// answers three commands with FOUR replies) with one reply too many.
	// An extra reply shifts the alignment by one and mis-attributes a 250
	// to the wrong recipient — §4.3 calls that a vulnerability and not a
	// performance bug, so it is CXER5702 and not a warning.
	out := smtp_drive_script([
		'220 scripted.test ESMTP\r\n',
		'250-scripted.test\r\n250 PIPELINING\r\n',
		'250 2.1.0 OK\r\n250 2.1.5 OK\r\n354 go\r\n250 2.0.0 spurious\r\n',
	], -1, 'c@d.example')
	assert out.contains('CXER5702'), 'a pipelined group answered with an extra reply did not surface CXER5702: ${out}'
}

// ── 11. §4.1 — DSN parameters are dropped AND REPORTED ─────────────────

fn test_dsn_parameters_toward_a_server_without_dsn_are_reported() {
	srv := smtp_start_server('nodsn') or {
		assert false, 'the no-DSN cx smtp server did not start'
		return
	}
	defer {
		smtp_stop_server(srv.pid)
	}
	// §4.1: "DSN params dropped AND REPORTED in the result, never sent to
	// a server that will reject them". Dropping without reporting is the
	// failure the row exists to forbid — a caller that asked for a failure
	// notification and got neither it nor a word about it was told the
	// message was accepted under terms it did not agree to.
	prog := "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/bytes']\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + "[?lib 'cx-stdlib/env' as=env]\n" +
		"[?lib 'cx-stdlib/strings' as=strings]\n" +
		'[?let [= \$r [\$smtp:submit "smtp://127.0.0.1:${srv.port}"\n' +
		'              [envelope [mail-from "a@b.example" [param name="RET" value="HDRS"]]\n' +
		'                        [rcpt-to "c@d.example" [param name="NOTIFY" value="FAILURE"]]]\n' +
		'              [\$bytes:from-string-utf8 "Subject: dsn\\r\\n\\r\\nx\\r\\n"]\n' + '              {}\n' +
		'              {hostname: "client.test", policy: [smtp-policy hostname="client.test" tls=:none]}]]\n' +
		'  [\$io:write-line [\$env:stdout]\n' +
		'    [\$concat "DROPPED<" [\$strings:join [?for [in \$d \$r/dropped] [yield [\$string \$d@extension]]] ","] "|"\n' +
		'             [\$strings:join [?for [in \$p \$r/dropped/param] [yield [\$string \$p@name]]] ","] ">"]]]\n'
	out := smtp_run_client(prog, srv.port)
	assert out.contains('DROPPED<DSN|'), 'the result did not report the dropped DSN parameters: ${out}'
	assert out.contains('RET') && out.contains('NOTIFY'), 'both dropped DSN parameters were not named: ${out}'
}

fn test_a_client_url_on_a_bind_is_refused() {
	prog := "[?lib 'cx-platform/smtp']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		// listener-bind: every interface — the URL is refused (CXER5710) before any socket exists; nothing binds
		'[?let [= \$r [\$smtp:listen "smtp://0.0.0.0:25"]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "R<" [\$string \$r@code] ">"]]]\n'
	// No port: the refusal lands on the URL, before any socket exists.
	out := smtp_run_client(prog, 0)
	assert out.contains('CXER5710'), 'a client URL on a bind was not refused CXER5710: ${out}'
}
