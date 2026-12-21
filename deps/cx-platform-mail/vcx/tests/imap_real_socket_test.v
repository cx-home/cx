// imap_real_socket_test.v — the REAL-SOCKET gate for cx-platform/imap
// (spec/03-approved/platform/imap.md §9.3; #1085, RULED: 1085-a, 1085-b).
//
// conformance/platform/imap.cxd grades the whole pure half offline: every
// hostile input there is a `bytes` argument to `server-step`,
// `parse-response` or `sequence-set` with no listener, no port and no
// capability, which is what §2.1 makes possible and what a corpus that
// needed a socket could not be. What it CANNOT grade is the half of §8
// that needs a peer on the other end of a connection, the `[op-result]`
// round trip (which needs a handler), and the composition of `sync`
// (which is impure and has no pure companion). That is this file.
//
// Two shapes, and the second is the reason this file is worth having:
//
//   1. OUR `serve` and OUR client, in two real processes over loopback.
//      A client and a server written against two separate readings of
//      RFC 9051 disagree exactly where literals are framed and where a
//      quoted string ends, and the only way to know they do not is to run
//      them against each other (§1).
//   2. A scripted V-side server that answers the greetings and refusals
//      our own server never sends — a `* BYE` greeting, a tagged `NO`, and
//      a close mid-command — because CXER5800, 5805 and 5807 are the
//      CLIENT reading a response, and our own server is too well-behaved
//      to produce them.
//
// The FULL mail-interop lane (the compatibility matrix, the provider rows,
// the two-process lane run per commit) is #1417's, not this file's. This
// is the landing gate: it proves the seam works on a socket at all.

module main

import net
import net.mbedtls
import os
import testenv
import time

// Disjoint PID + nanosecond-salted band (28900-29025, FOURTEEN ports per
// band) so concurrent `v test vcx/tests/` gate processes do not collide —
// the discipline smtp_real_socket_test.v uses, in its own band.
//
// The caller passes its OWN offset, 0..13, and no two test sites in this
// file share one. Deriving a port as "some base plus a literal" is what
// collided on the first run: two sites computed `base + 3` from two
// separate salted calls and the second `listen` panicked with EADDRINUSE,
// because a scripted listener here lives for the whole process.
//
// The band widened from twelve to fourteen for #1426: the three §3.7
// timeouts, §5.4's rate window and §3.4's IDLE re-issue each need a
// listener of their own, and reusing one would let a passing row depend on
// the order the rows ran in.
fn imap_port(n int) int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 9
	return 28900 + int(salt) * 14 + n
}

// The self-signed localhost cert/key this lane's implicit-TLS listener
// presents (the same generator smtp_real_socket_test.v uses — dialled with
// tls-verify:false so only the handshake mechanics matter) -- KEY-1:
// generated at run time (tls_loopback_pair.v) into the ignored build dir,
// never a committed private key (RULED: D59a).
fn imap_tls_pair() TlsLoopbackPair {
	return gen_tls_loopback_pair()
}

fn imap_write_tmp(name string, content string) string {
	p := os.join_path(os.temp_dir(), name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

// ── the cx server program ───────────────────────────────────────────────
//
// The handler is a CANNED mailbox rather than #1413's store: what this
// lane measures is the PROTOCOL round trip — our client's commands against
// our server's rendering of a store answer — and a real store would put
// #1413's correctness between the two halves and this one's conclusion.
// Every `[op-result]` below is a VALUE with no IMAP syntax in it, which is
// R-IMAP-2 (b)'s whole claim: the renderer is singular and lives in the
// module.
fn imap_handler_body(uidvalidity string) string {
	mut s := '[?fn (\$op) [?let [= \$k [\$string \$op@kind]]\n'
	arms := [
		['select', '[op-result [mailbox name="INBOX" uidvalidity=${uidvalidity} uidnext=5 highest-modseq=10 exists=2 [permanent-flag "\\\\*"]]]'],
		['list', '[op-result [mailbox name="INBOX" delimiter="/" [attr "\\\\HasNoChildren"]] [mailbox name="Archive" delimiter="/" [attr "\\\\Archive"]]]'],
		['status', '[op-result [mailbox name="INBOX" messages=2 uidnext=5 uidvalidity=${uidvalidity} unseen=1 highest-modseq=10]]'],
		['fetch', '[op-result [msg seq=1 uid=1 size=18 modseq=7 [flag "\\\\Seen"] [body "Subject: one"]] [msg seq=2 uid=2 size=9 modseq=9 [flag "\\\\Draft"]]]'],
		['search', '[op-result [search-result [uid 1] [uid 2]]]'],
		['store', '[op-result [msg seq=1 uid=1 [flag "\\\\Seen"]]]'],
		['append', '[op-result [appenduid uidvalidity=${uidvalidity} uid=5]]'],
		['move', '[op-result [copyuid uidvalidity=2 from="1" to="11"]]'],
		['copy', '[op-result [copyuid uidvalidity=2 from="1" to="11"]]'],
		['expunge', '[op-result [vanished uid=1] [vanished uid=3]]'],
	]
	mut depth := 0
	for a in arms {
		s += '  [?if [= \$k "${a[0]}"] [then ${a[1]}] [else '
		depth++
	}
	s += '[op-result]'
	for _ in 0 .. depth {
		s += ']]'
	}
	s += ']]'
	return s
}

// The served-side opts each mode binds with. §3.7's three timeouts are
// ONE-AT-A-TIME here on purpose: exactly one budget governs a connection at
// any moment (§3.7's table), so a row that shortened all three would not
// know which one closed the socket. Every row therefore shortens the one it
// is measuring and leaves the other two at five minutes — long enough that
// a slow machine cannot make the wrong one fire first.
fn imap_mode_timeouts(mode string) string {
	return match mode {
		'to-preauth' { ', read-timeout: "5m", idle-timeout: "5m", pre-auth-timeout: "700ms"' }
		'to-read' { ', read-timeout: "700ms", idle-timeout: "5m", pre-auth-timeout: "5m"' }
		'to-idle' { ', read-timeout: "5m", idle-timeout: "700ms", pre-auth-timeout: "5m"' }
		else { '' }
	}
}

fn imap_server_prog(port int, mode string, cert string, key string) string {
	// RULED: 1421-a — the STARTTLS listener is the SAME server on the SAME
	// policy, bound `tcp://` instead of `tls://`. That is the whole shape
	// of the row: one policy, two ways of reaching a protected session.
	bind := if mode == 'starttls' {
		'tcp://127.0.0.1:${port}'
	} else {
		'tls://127.0.0.1:${port}'
	}
	// §5.4's `[rate window=… max=…]`. `max` counts COMMANDS per window, and
	// the window is a minute so the row measures the MAX rather than
	// racing the roll.
	rate := if mode == 'rate' { ' [rate window="1m" max=3]' } else { '' }
	policy := '[imap-policy hostname="imap.test" tls=:required${rate} [credential authcid="tim" secret="tanstaaftanstaaf"]]'
	block := if mode == 'notify' { 'false' } else { 'true' }
	opts := '{block: ${block}, policy: ${policy}, tls: {cert: "${cert}", key: "${key}"}${imap_mode_timeouts(mode)}}'
	handler := match mode {
		// §3.6 — a handler that returns an [err] becomes a tagged NO with
		// the store's own text and the operation is NOT performed. Never a
		// BAD: BAD tells the client its command was malformed and invites a
		// different retry, which is a lie when the fault is ours.
		// The store's own code, deliberately NOT a CXER token: §3.6 says the
		// handler's err "becomes a tagged NO with the STORE's own code as
		// text", and a CXER code in a .v file is an EMISSION as far as
		// cxer-registry-gate is concerned — an unregistered one would red
		// the gate over a fixture that never emits it.
		'badh' { '[?fn (\$op) [err code="store/down" message="the store is down"]]' }
		// The stale-mailbox server: every SELECT reports UIDVALIDITY 99, so
		// a client resuming a [sync-state] that carries 1 must refuse.
		'stale' { imap_handler_body('99') }
		else { imap_handler_body('1') }
	}
	if mode == 'notify' {
		// §3.7's push seam, driven for real: `serve` with `block: false`
		// answers with the `[imap-server …]` value, and THAT is what
		// `notify` takes — "every session that has that mailbox selected
		// receives untagged EXISTS / FETCH / VANISHED data: immediately if
		// it is in IDLE". The push repeats rather than firing once because
		// the client's SELECT and IDLE are on the other side of a socket:
		// a single notify would be a race with the dialogue, and a row
		// that races is a row that flakes.
		event := '[mailbox-changed name="INBOX" exists=2 uidnext=9]'
		push := '[\$strings:join [?for [in \$i [\$range 1 120]]\n' +
			'    [yield [?let [= \$s [?sleep 250ms]]\n' +
			'                 [= \$e [\$imap:notify \$srv ${event}]]\n' +
			'             "x"]]] ""]'
		return "[?lib 'cx-platform/imap']\n[?lib 'cx-stdlib/strings']\n" +
			'[?let [= \$srv [\$imap:serve "${bind}"\n  ${handler}\n  ${opts}]]\n' +
			'      [= \$pushed ${push}]\n' + '  \$pushed]\n'
	}
	return "[?lib 'cx-platform/imap']\n" + '[\$imap:serve "${bind}"\n  ${handler}\n  ${opts}]\n'
}

// ── process plumbing (the smtp_real_socket_test.v discipline) ───────────
// The spawned pid must be ALIVE at every poll: alive-but-not-listening is
// "still starting", and listening-but-dead is someone ELSE's process on
// our port.

fn imap_pid_alive(pid string) bool {
	if pid == '' {
		return false
	}
	return os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

fn imap_wait_own_listener(pid string, port int) bool {
	deadline := time.now().add(15 * time.second)
	for time.now() < deadline {
		if !imap_pid_alive(pid) {
			return false
		}
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(60 * time.millisecond)
			continue
		}
		c.close() or {}
		if !imap_listener_is(pid, port) {
			// a neighbour answers on this port: ours is still starting, or
			// lost the bind and exits (the pid check above ends the wait)
			time.sleep(50 * time.millisecond)
			continue
		}
		return true
	}
	return false
}

// imap_listener_is: the listener on `port` is `pid`'s, read back from the OS
// (lsof, else ss — the shape test_real_socket_omitted_host_binds_loopback in
// cx-platform-net reads it with). Concurrent suites salt ports into bands that
// overlap, and the loop runs the socket suites side by side: a readiness probe
// that any listener answered adopted a neighbour's server while ours had lost
// the bind (cx-platform-net#18, cx-platform-xap#24). With neither tool on the
// box the dial alone decides, as before.
fn imap_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

struct ImapFixtureServer {
	pid  string
	log  string
	port int
}

fn imap_start_server(mode string) ?ImapFixtureServer {
	pair := imap_tls_pair()
	cert := pair.cert_path
	key := pair.key_path
	for _ in 0 .. 6 {
		port := match mode {
			'badh' { imap_port(1) }
			'stale' { imap_port(2) }
			'to-preauth' { imap_port(8) }
			'to-read' { imap_port(9) }
			'to-idle' { imap_port(10) }
			'rate' { imap_port(11) }
			'notify' { imap_port(13) }
			'starttls' { imap_port(14) }
			else { imap_port(0) }
		}
		log := os.join_path(os.temp_dir(), 'imap_srv_${mode}_${os.getpid()}.log')
		prog := imap_write_tmp('imap_srv_${mode}_${os.getpid()}.cx', imap_server_prog(port,
			mode, cert, key))
		// `--allow-clock` is the notify fixture's alone: it is the only
		// served program here that drives its OWN loop (`[?sleep]` between
		// pushes), and a grant handed to every row would stop this file
		// from showing which programs need a clock at all.
		grants := if mode == 'notify' {
			'--allow-net --allow-write --allow-clock'
		} else {
			'--allow-net --allow-write'
		}
		pid_s := os.execute('${testenv.cx_bin()} ${grants} ${prog} >${log} 2>&1 & echo \$!')
		pid := pid_s.output.trim_space()
		if imap_wait_own_listener(pid, port) {
			testenv.reap_with_parent(pid)
			return ImapFixtureServer{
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

fn imap_stop_server(pid string) {
	if pid != '' {
		os.execute('kill ${pid} 2>/dev/null')
	}
}

// The client grants are BOTH scoped and BOTH necessary (§10, net.md §4.5):
// a BARE --allow-net does not reach loopback, which is the rule that stops
// a program granted "the network" from reaching the operator's own
// machine — so every client here dials a literal loopback address and
// needs the §4.5 override naming the port. `--allow-write` is for the
// [$io:write-line] each program reports through.
fn imap_run_client(prog_src string, port int) string {
	prog := imap_write_tmp('imap_cli_${os.getpid()}_${time.now().unix_nano()}.cx', prog_src)
	net_grant := if port > 0 { '--allow-net=127.0.0.1:${port}' } else { '--allow-net' }
	r := os.execute('${testenv.cx_bin()} ${net_grant} --allow-write ${prog} 2>&1')
	return r.output
}

fn imap_client_head(port int) string {
	return "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/bytes']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" + "[?lib 'cx-stdlib/strings' as=strings]\n" +
		'[?let [= \$s [\$imap:connect "imaps://127.0.0.1:${port}"\n' +
		'            [sasl-auth mechanism=:plain authcid="tim" secret="tanstaaftanstaaf"]\n' +
		'            {tls-verify: "false"}]]\n'
}

fn imap_report(expr string) string {
	return '  [\$io:write-line [\$env:stdout] ${expr}]]\n'
}

// ── 1. implicit TLS, AUTHENTICATE PLAIN, and the capability list ────────

fn test_implicit_tls_connect_and_authenticate() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start on a free port'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) + '      [= \$c [\$imap:capabilities \$s]]\n' +
		imap_report('[\$concat "CONN<" [\$string \$c@rev2] "|" [\$string [\$count [?for [in \$x \$c/cap] [yield \$x]]]] ">"]')
	out := imap_run_client(prog, srv.port)
	// rev2=true is the whole point of §3.1 step 6: a client that skips
	// ENABLE gets rev1 semantics from a rev2 server and does not notice.
	assert out.contains('CONN<true|'), 'connect over implicit TLS with AUTHENTICATE PLAIN did not reach a rev2 session: ${out}'
}

// cx-platform-mail#2 (cx-core-code#59's second half): connect dials EVERY
// §4.5-admitted candidate of a name (net.md §4.4, Happy Eyeballs). The server
// binds 127.0.0.1 only and the client names `localhost`, which this box's
// resolver answers ::1 first: red before (the dial pinned ::1 and was
// refused, CXER4500), the session reached after. Where the resolver answers
// 127.0.0.1 first the case still holds, it just no longer proves the fallback.
fn test_connect_reaches_a_later_candidate_of_a_name() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start on a free port'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port).replace('imaps://127.0.0.1:', 'imaps://localhost:') +
		'      [= \$c [\$imap:capabilities \$s]]\n' +
		imap_report('[\$concat "CONN<" [\$string \$c@rev2] ">"]')
	p := imap_write_tmp('imap_cli_he_${os.getpid()}.cx', prog)
	r := os.execute('${testenv.cx_bin()} --allow-net=localhost:${srv.port} --allow-write ${p} 2>&1')
	assert r.output.contains('CONN<true>'), 'connect did not reach the 127.0.0.1 candidate of localhost: ${r.output}'
}

// A credential from the SECRETS SEAM (cx-platform-connector#13, RULED:
// SEC-1): the [sasl-auth]'s secret is the seam's SECRET carried as a child,
// consumed at AUTHENTICATE and never handed back; the one handle's
// `user:secret` pair is split where it is consumed.
fn test_authenticate_from_a_sealed_credential() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$s [\$imap:connect "imaps://127.0.0.1:${srv.port}"\n' +
		'            [sasl-auth [secret [?secret "tim:tanstaaftanstaaf"]]]\n' +
		'            {tls-verify: "false"}]]\n' +
		'      [= \$c [\$imap:capabilities \$s]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "SEALED<" [\$string \$c@rev2] ">"]]]\n'
	out := imap_run_client(prog, srv.port)
	assert out.contains('SEALED<true>'), 'AUTHENTICATE with a sealed credential did not reach a rev2 session: ${out}'
	assert !out.contains('tanstaaf'), 'the sealed credential reached the program output: ${out}'
}

fn test_a_wrong_credential_is_refused_over_a_socket() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$s [\$imap:connect "imaps://127.0.0.1:${srv.port}"\n' +
		'            [sasl-auth mechanism=:plain authcid="tim" secret="wrong"]\n' +
		'            {tls-verify: "false"}]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "R<" [\$string \$s@code] ">"]]]\n'
	out := imap_run_client(prog, srv.port)
	// §8's 5808 — the credential was rejected, and the session never
	// reached the authenticated state.
	assert out.contains('CXER5808'), 'a bad credential did not surface CXER5808: ${out}'
}

// ── 2. the mailbox verbs, over the store-operation contract ─────────────

fn test_list_select_and_status_round_trip() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) + '      [= \$mbs [\$imap:list \$s "*" {special-use: true}]]\n' +
		'      [= \$sel [\$imap:select \$s "INBOX"]]\n' +
		'      [= \$st [\$imap:status \$s "INBOX" {}]]\n' +
		imap_report('[\$concat "MB<" [\$string [\$count [?for [in \$m \$mbs] [yield \$m]]]] "|"\n' +
		'                     [\$strings:join [?for [in \$m \$mbs] [yield [\$string \$m@name]]] ","] "|"\n' +
		'                     [\$string \$sel@uidvalidity] "|" [\$string \$sel@exists] "|"\n' +
		'                     [\$string \$st@messages] ">"]')
	out := imap_run_client(prog, srv.port)
	assert out.contains('MB<2|INBOX,Archive|1|2|2>'), 'the LIST / SELECT / STATUS round trip did not match the store answer: ${out}'
}

// ── 3. the message verbs ────────────────────────────────────────────────

fn test_append_search_store_move_and_expunge() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) + '      [= \$sel [\$imap:select \$s "INBOX"]]\n' +
		'      [= \$au [\$imap:append \$s "Drafts" [\$bytes:from-string-utf8 "Subject: d\\r\\n\\r\\nx\\r\\n"]]]\n' +
		'      [= \$sr [\$imap:search \$s [\$imap:search-query {unseen: true}]]]\n' +
		'      [= \$stored [\$imap:store \$s [\$imap:sequence-set "1"] [flags-add [flag "\\\\Seen"]]]]\n' +
		'      [= \$mv [\$imap:move \$s [\$imap:sequence-set "1"] "Archive"]]\n' +
		'      [= \$ex [\$imap:expunge \$s]]\n' +
		imap_report('[\$concat "MSG<" [\$string \$au@uid] "|"\n' +
		'                      [\$strings:join [?for [in \$u \$sr/uid] [yield [\$string \$u]]] ","] "|"\n' +
		'                      [\$string [\$count [?for [in \$m \$stored] [yield \$m]]]] "|"\n' +
		'                      [\$string \$mv@to] "|"\n' +
		'                      [\$string [\$count [?for [in \$u \$ex] [yield \$u]]]] ">"]')
	out := imap_run_client(prog, srv.port)
	// UIDPLUS's [APPENDUID] and [COPYUID] both cross the wire as response
	// CODES and come back as VALUES — "so the caller knows what it just
	// created without searching for it" (§3.4).
	assert out.contains('MSG<5|1,2|1|11|2>'), 'the append / search / store / move / expunge round trip did not match the store answer: ${out}'
}

fn test_fetch_is_an_iterator_and_peeks_by_default() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) + '      [= \$sel [\$imap:select \$s "INBOX"]]\n' +
		'      [= \$uids [?for [in \$m [\$imap:fetch \$s [\$imap:sequence-set "1:3"] [items :uid :flags]]]\n' +
		'                  [yield [\$string \$m@uid]]]]\n' +
		imap_report('[\$concat "FETCH<" [\$strings:join \$uids ","] ">"]')
	out := imap_run_client(prog, srv.port)
	assert out.contains('FETCH<1,2>'), 'the fetch iterator did not yield the store\'s two messages: ${out}'
}

// ── 4. `sync` — the agent verb, whose composition has no pure companion ─

fn test_sync_first_run_is_a_baseline() {
	srv := imap_start_server('ok') or {
		assert false, 'the cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) + '      [= \$ch [\$imap:sync \$s {} {mailbox: "INBOX"}]]\n' +
		imap_report('[\$concat "SYNC<" [\$string \$ch@baseline] "|"\n' +
		'                       [\$string [\$count [?for [in \$c \$ch/changed] [yield \$c]]]] "|"\n' +
		'                       [\$string [\$count [?for [in \$v \$ch/vanished] [yield \$v]]]] "|"\n' +
		'                       [\$string \$ch/sync-state@uidnext] ">"]')
	out := imap_run_client(prog, srv.port)
	// §3.4 — "a first run establishes a BASELINE; it does not materialize
	// the mailbox": zero [changed] and zero [vanished] children, and the
	// state to persist. The case that would fail the day an implementation
	// "helpfully" enumerated the mailbox.
	assert out.contains('SYNC<true|0|0|5>'), 'the first sync was not a baseline: ${out}'
}

fn test_sync_refuses_a_changed_uidvalidity() {
	srv := imap_start_server('stale') or {
		assert false, 'the stale-mailbox cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) +
		'      [= \$ch [\$imap:sync \$s [sync-state mailbox="INBOX" uidvalidity=1 uidnext=3 modseq=4]]]\n' +
		imap_report('[\$concat "R<" [\$string \$ch@code] "|"\n' +
		'                    [?match \$ch [case [err] "0"] [else [\$string [\$count [?for [in \$c \$ch/changed] [yield \$c]]]]]] ">"]')
	out := imap_run_client(prog, srv.port)
	// §2.4 / §8's 5813 — "a UIDVALIDITY change invalidates the state, and
	// `sync` SAYS SO rather than returning changes computed against a
	// mailbox that no longer exists. That refusal IS the safety property."
	assert out.contains('CXER5813'), 'a UIDVALIDITY change did not refuse CXER5813: ${out}'
	// The refusal is an err, and an err carries no [changed] child: a path
	// into it answers the err itself (code.md §9 — an err propagates), so
	// counting `\$ch/changed` on it counted the err, not a change
	// (cx-platform-mail#5). Only a sync that answered a result is counted.
	assert out.contains('|0>'), 'the refusal returned changes anyway: ${out}'
}

// ── 5. a handler that fails (§3.6, CXER5814) ────────────────────────────

fn test_a_failing_handler_is_a_tagged_no_and_never_a_bad() {
	srv := imap_start_server('badh') or {
		assert false, 'the failing-handler cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := imap_client_head(srv.port) + '      [= \$sel [\$imap:select \$s "INBOX"]]\n' +
		imap_report('[\$concat "R<" [\$string \$sel@code] "|" [\$string \$sel@message] ">"]')
	out := imap_run_client(prog, srv.port)
	// The server stamped CXER5814 on its own response and answered a tagged
	// NO carrying the store's text; a CXER code does not cross the wire
	// (§8), so what the CLIENT sees is 5805 — the peer's own refusal,
	// surfaced verbatim. The store's message is what proves the handler's
	// failure reached the client rather than being swallowed.
	assert out.contains('CXER5805'), 'a failing handler did not reach the client as the peer\'s refusal: ${out}'
	assert out.contains('the store is down'), 'the store\'s own text was not surfaced: ${out}'
	assert !out.contains('BAD'), 'a handler failure was answered BAD, which invites the client to retry differently — §3.6 forbids it: ${out}'
}

// ── 6. the scripted hostile server: the codes our own server never sends ─

fn imap_script_server(port int, script []string, close_after int) string {
	mut l := net.listen_tcp(.ip, '127.0.0.1:${port}') or { panic('listen ${port}: ${err}') }
	spawn fn (mut l net.TcpListener, script []string, close_after int) {
		defer {
			l.close() or {}
		}
		mut c := l.accept() or { return }
		defer {
			c.close() or {}
		}
		c.set_read_timeout(5 * time.second)
		c.set_write_timeout(5 * time.second)
		mut sent := 0
		for line in script {
			c.write_string(line) or { return }
			sent++
			if close_after > 0 && sent >= close_after {
				return
			}
			mut buf := []u8{len: 4096}
			c.read(mut buf) or { return }
		}
	}(mut l, script, close_after)
	return '127.0.0.1:${port}'
}

fn imap_cleartext_client(port int) string {
	return "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$s [\$imap:connect "imap://127.0.0.1:${port}"\n' +
		'            [sasl-auth mechanism=:plain authcid="tim" secret="x"]\n' +
		'            {policy: [imap-policy tls=:none]}]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "R<" [\$string \$s@code] ">"]]]\n'
}

fn test_a_bye_greeting_is_refused() {
	port := imap_port(3)
	imap_script_server(port, ['* BYE Too many connections\r\n'], 1)
	out := imap_run_client(imap_cleartext_client(port), port)
	// §3.1 step 2 / §8's 5800 — a `* BYE` greeting is the server refusing
	// the connection, surfaced verbatim rather than retried.
	assert out.contains('CXER5800'), 'a `* BYE` greeting did not surface CXER5800: ${out}'
}

fn test_a_preauth_greeting_on_cleartext_is_refused() {
	port := imap_port(4)
	imap_script_server(port, ['* PREAUTH IMAP4rev2 you are logged in\r\n'], 1)
	out := imap_run_client(imap_cleartext_client(port), port)
	// §3.1 step 2 — "a pre-authenticated CLEARTEXT session is an
	// authentication the client never performed".
	assert out.contains('CXER5800'), 'a cleartext `* PREAUTH` greeting did not surface CXER5800: ${out}'
}

fn test_a_tagged_no_is_surfaced_verbatim() {
	port := imap_port(5)
	// The greeting deliberately carries NO capability code, so the client's
	// step 3 issues `CAPABILITY` and the scripted `NO` is what answers it —
	// the refusal therefore lands BEFORE §1.2's cleartext credential wall,
	// which is what this case is measuring.
	imap_script_server(port, ['* OK ready\r\n', 'A0001 NO [UNAVAILABLE] server busy\r\n'],
		2)
	out := imap_run_client(imap_cleartext_client(port), port)
	// §8's 5805 — a well-formed NO, with its response code and text.
	assert out.contains('CXER5805'), 'a tagged NO did not surface CXER5805: ${out}'
}

fn test_a_close_mid_command_is_connection_lost() {
	port := imap_port(6)
	// Again no capability code in the greeting: the client asks, and the
	// peer is gone by the time the answer should arrive.
	imap_script_server(port, ['* OK ready\r\n'], 1)
	out := imap_run_client(imap_cleartext_client(port), port)
	// §8's 5807 — closed mid-command; it carries `net`'s own [err] as
	// [cause] and is never re-coded.
	assert out.contains('CXER5807'), 'a close mid-command did not surface CXER5807: ${out}'
}

// ── 7. the URL split, and the cleartext credential wall ─────────────────

fn test_the_client_and_bind_url_split_is_enforced() {
	// R-SMTP-5 (a), which imap.md §6.1 adopts: a CLIENT URL names a service
	// and a BIND URL names a socket. Refused before anything is dialled or
	// bound, which is why this runs with a grant and still opens nothing.
	//
	// Each refusal is BOUND with [?let] and matched there rather than passed
	// to a helper: an [err] handed to a function as an ARGUMENT propagates
	// out of the call before the body runs, so a `code-of` helper would
	// report the err instead of its code — the shape smtp.cxd's own
	// url-split case takes for the same reason.
	prog := "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$c [\$imap:connect "tcp://127.0.0.1:1" [sasl-auth mechanism=:plain authcid="a" secret="b"]]]\n' +
		'  [?let [= \$l [\$imap:listen "imaps://127.0.0.1:1"]]\n' +
		'    [\$io:write-line [\$env:stdout]\n' +
		'      [\$concat "R<" [?match \$c [case [err] [\$string \$c@code]] [else "OPENED"]] "|"\n' +
		'               [?match \$l [case [err] [\$string \$l@code]] [else "OPENED"]] ">"]]]]\n'
	out := imap_run_client(prog, 0)
	assert out.contains('R<cx-err:CXER5815|cx-err:CXER5815>'), 'the client/bind URL split was not enforced: ${out}'
}

fn test_a_credential_never_crosses_a_cleartext_connection() {
	port := imap_port(7)
	// A well-behaved cleartext server that offers no STARTTLS: the session
	// reaches the credential wall and stops there.
	imap_script_server(port, ['* OK [CAPABILITY IMAP4rev2 LITERAL- ENABLE LOGINDISABLED] ready\r\n',
		'A0001 OK CAPABILITY completed\r\n'], 0)
	out := imap_run_client(imap_cleartext_client(port), port)
	// §1.2 / §6.2 point 3 — "turning off the TLS requirement does not turn
	// on cleartext credentials", so `tls=:none` is only usable for an
	// anonymous or pre-authenticated session.
	assert out.contains('CXER5806'), 'a credential was allowed over cleartext under tls=:none: ${out}'
}

// ── 8. the STARTTLS listener (RFC 9051 §6.2.1, RULED: 1421-a) ───────────

fn test_a_tcp_bind_with_no_identity_is_refused_at_bind() {
	// A `tcp://` bind whose policy is not `tls=:none` WILL advertise
	// `STARTTLS`, so it must carry the `cert`/`key` the upgrade presents.
	// Refusing at BIND is what keeps the server from advertising an upgrade
	// it cannot perform — §6.2's failure that is harder to read, because a
	// failed upgrade never falls back and the client has already committed.
	prog := "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/io' as=io]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$r [\$imap:listen "tcp://127.0.0.1:1" {policy: [imap-policy tls=:required]}]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "R<" [\$string \$r@code] ">"]]]\n'
	out := imap_run_client(prog, 0)
	assert out.contains('CXER5806'), 'a tcp:// bind under tls=:required with no cert/key was not refused at bind time: ${out}'
}

// The whole upgrade, in two processes: OUR client dials `imap://` — whose
// default policy is `tls=:required`, so it refuses to send a credential
// until the connection is protected — against OUR server on a `tcp://`
// bind carrying an identity. It passes only if the server advertised
// `STARTTLS`, accepted the command, performed the server-role handshake
// (`net:tls-accept`), resumed the session WITHOUT greeting again, and then
// authenticated and served a mailbox over the upgraded connection.
fn test_starttls_upgrade_authenticates_and_selects_over_a_tcp_bind() {
	srv := imap_start_server('starttls') or {
		assert false, 'the STARTTLS cx imap server did not start on a free port'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	prog := "[?lib 'cx-platform/imap']\n" + "[?lib 'cx-stdlib/bytes']\n" +
		"[?lib 'cx-stdlib/io' as=io]\n" + "[?lib 'cx-stdlib/env' as=env]\n" +
		"[?lib 'cx-stdlib/strings' as=strings]\n" +
		'[?let [= \$s [\$imap:connect "imap://127.0.0.1:${srv.port}"\n' +
		'            [sasl-auth mechanism=:plain authcid="tim" secret="tanstaaftanstaaf"]\n' +
		'            {tls-verify: "false"}]]\n' +
		'      [= \$c [\$imap:capabilities \$s]]\n' + '      [= \$sel [\$imap:select \$s "INBOX"]]\n' +
		imap_report('[\$concat "UP<" [\$string \$c@rev2] "|" [\$string \$sel@uidvalidity] "|" [\$string \$sel@exists] ">"]')
	out := imap_run_client(prog, srv.port)
	// rev2=true proves the post-upgrade CAPABILITY was the FULL list: the
	// resumed session advertises everything, which is the only list §5.1
	// lets a client trust.
	assert out.contains('UP<true|1|2>'), 'the STARTTLS upgrade did not reach an authenticated rev2 session over a tcp:// bind: ${out}'
}

// The same listener, read by a RAW client doing what a stripping attacker's
// victim would do: it sees `STARTTLS` in the capability list, ignores it,
// and tries to LOGIN in the clear. §1.2 refuses that under EVERY `tls=`
// setting, and `LOGINDISABLED` is advertised for exactly this reason.
fn test_the_starttls_listener_advertises_it_and_refuses_a_cleartext_login() {
	srv := imap_start_server('starttls') or {
		assert false, 'the STARTTLS cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	mut c := net.dial_tcp('127.0.0.1:${srv.port}') or {
		assert false, 'could not reach the STARTTLS listener: ${err}'
		return
	}
	defer {
		c.close() or {}
	}
	c.set_read_timeout(10 * time.second)
	mut greeting := []u8{len: 4096}
	gn := c.read(mut greeting) or {
		assert false, 'the listener never greeted: ${err}'
		return
	}
	greet := greeting[..gn].bytestr()
	assert greet.contains('STARTTLS'), 'the tcp:// listener did not advertise STARTTLS in its greeting: ${greet}'
	assert greet.contains('LOGINDISABLED'), 'the unprotected greeting dropped LOGINDISABLED: ${greet}'
	c.write_string('A1 LOGIN tim tanstaaftanstaaf\r\n') or {
		assert false, 'LOGIN could not be written: ${err}'
		return
	}
	mut rbuf := []u8{len: 4096}
	rn := c.read(mut rbuf) or {
		assert false, 'the listener never answered the cleartext LOGIN: ${err}'
		return
	}
	refusal := rbuf[..rn].bytestr()
	assert refusal.contains('A1 NO'), 'a cleartext LOGIN was not refused with a tagged NO: ${refusal}'
	assert refusal.contains('PRIVACYREQUIRED'), 'the refusal did not carry the PRIVACYREQUIRED response code: ${refusal}'
	c.write_string('A2 LOGOUT\r\n') or {}
}

// ── 9. §3.7's three timeouts, §5.4's rate window, §3.4's IDLE re-issue ──
//
// These five rows are driven by a RAW mbedtls client rather than by our own
// `imap:connect`, and that is the point: each one measures what the PEER
// sees on the wire when it stalls or floods — the untagged `* BYE` and the
// close — and our own client is too well-behaved to stall. The one row that
// does use our client is the IDLE re-issue, which is a CLIENT behavior and
// is therefore counted by a scripted server on the other side.
//
// The corpus cannot reach any of the first four: `server-step` cannot see a
// clock (imap.cxd's divergence 2 says so for the IDLE case), and a rate
// window measured against wall time is the driver's half of §5.4. What IS
// offline is the rate window's COUNT and refusal, which imap-207 and
// imap-208 pin.

fn imap_tls_dial(port int) !&mbedtls.SSLConn {
	mut conn := mbedtls.new_ssl_conn(mbedtls.SSLConnectConfig{
		validate:     false
		read_timeout: 10 * time.second
	})!
	conn.dial('127.0.0.1', port)!
	return conn
}

// imap_tls_read_until pumps octets until `want` appears or the deadline
// passes. It returns everything it saw, so a failing assert can print the
// dialogue rather than "false".
fn imap_tls_read_until(mut c mbedtls.SSLConn, want string, deadline time.Time) string {
	mut seen := ''
	for time.now() < deadline {
		mut buf := []u8{len: 4096}
		n := c.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		seen += buf[..n].bytestr()
		if seen.contains(want) {
			return seen
		}
	}
	return seen
}

// The RFC 4616 PLAIN credential the fixture server accepts, already
// base64-framed the way RFC 4959's initial response carries it.
const imap_plain_ir = 'AHRpbQB0YW5zdGFhZnRhbnN0YWFm'

// imap_tls_authenticated dials, swallows the greeting and authenticates, so
// a row that measures an AUTHENTICATED session's budget starts from one.
fn imap_tls_authenticated(port int) !&mbedtls.SSLConn {
	mut c := imap_tls_dial(port)!
	greet := imap_tls_read_until(mut c, '* OK', time.now().add(10 * time.second))
	if !greet.contains('* OK') {
		return error('no greeting: ${greet}')
	}
	c.write_string('T1 AUTHENTICATE PLAIN ${imap_plain_ir}\r\n')!
	ok := imap_tls_read_until(mut c, 'T1 OK', time.now().add(10 * time.second))
	if !ok.contains('T1 OK') {
		return error('AUTHENTICATE was refused: ${ok}')
	}
	return c
}

fn test_a_connection_that_never_authenticates_is_closed_by_pre_auth_timeout() {
	srv := imap_start_server('to-preauth') or {
		assert false, 'the pre-auth-timeout cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	mut c := imap_tls_dial(srv.port) or {
		assert false, 'tls dial: ${err}'
		return
	}
	defer {
		c.shutdown() or {}
	}
	started := time.now()
	// Read the greeting and then send NOTHING. Before #1426 this
	// connection held its slot until the process stopped — the exact
	// sentence issue #1426 opens with.
	seen := imap_tls_read_until(mut c, 'pre-auth-timeout', started.add(20 * time.second))
	elapsed := time.since(started)
	assert seen.contains('* BYE'), 'an unauthenticated stalled connection was not closed with a BYE: ${seen}'
	assert seen.contains('pre-auth-timeout'), 'the BYE did not name pre-auth-timeout (§3.7): ${seen}'
	// §3.7 — an unauthenticated session gets no 30-minute grace. The upper
	// bound is generous because this asserts the budget FIRED, not its
	// precision; the lower bound is what stops a close-on-accept from
	// passing as a timeout.
	assert elapsed > 400 * time.millisecond, 'the connection was closed before its 700ms pre-auth budget: ${elapsed}'
	assert elapsed < 15 * time.second, 'the pre-auth budget did not fire inside 15s: ${elapsed}'
}

fn test_an_authenticated_session_that_stalls_is_closed_by_read_timeout() {
	srv := imap_start_server('to-read') or {
		assert false, 'the read-timeout cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	mut c := imap_tls_authenticated(srv.port) or {
		assert false, 'authenticate: ${err}'
		return
	}
	defer {
		c.shutdown() or {}
	}
	// A command begun and never completed: the tag and verb are on the
	// wire, the terminating CRLF never arrives. §3.7 arms the budget per
	// COMMAND, so this is the case a per-READ deadline would miss.
	c.write_string('T2 NOO') or {
		assert false, 'write partial command: ${err}'
		return
	}
	started := time.now()
	seen := imap_tls_read_until(mut c, 'read-timeout', started.add(20 * time.second))
	assert seen.contains('* BYE'), 'a half-sent command did not end in a BYE: ${seen}'
	assert seen.contains('read-timeout'), 'the BYE did not name read-timeout (§3.7): ${seen}'
	assert time.since(started) < 15 * time.second, 'the read budget did not fire inside 15s'
}

fn test_an_idle_with_no_done_is_closed_by_idle_timeout() {
	srv := imap_start_server('to-idle') or {
		assert false, 'the idle-timeout cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	mut c := imap_tls_authenticated(srv.port) or {
		assert false, 'authenticate: ${err}'
		return
	}
	defer {
		c.shutdown() or {}
	}
	c.write_string('T2 SELECT INBOX\r\n') or {
		assert false, 'write SELECT: ${err}'
		return
	}
	sel := imap_tls_read_until(mut c, 'T2 OK', time.now().add(10 * time.second))
	assert sel.contains('T2 OK'), 'SELECT was refused: ${sel}'
	c.write_string('T3 IDLE\r\n') or {
		assert false, 'write IDLE: ${err}'
		return
	}
	started := time.now()
	// No DONE, and the server has no event to push: §3.7 says WE end the
	// IDLE rather than letting the peer end the session, and 29 minutes is
	// the ceiling the opt is clamped to — 700ms here so the row is a row.
	seen := imap_tls_read_until(mut c, 'idle-timeout', started.add(20 * time.second))
	assert seen.contains('+ idling'), 'IDLE was not entered: ${seen}'
	assert seen.contains('* BYE'), 'an IDLE with no DONE was not ended by the server: ${seen}'
	assert seen.contains('idle-timeout'), 'the BYE did not name idle-timeout (§3.7): ${seen}'
	assert time.since(started) < 15 * time.second, 'the idle budget did not fire inside 15s'
}

// #1428 — RFC 9051 §6.3.13: `DONE` ends an `IDLE`. imap-210 pins the fold
// offline; what only a socket can show is the rest of the round trip — an
// untagged notification arriving through §3.7's push seam WHILE the session
// idles, `DONE` completing the `IDLE` command's own tag, and a session that
// is still usable afterwards. Before the fix this line was answered `BAD`
// (CXER5802) with `idling` left true, so the only thing that could end an
// `IDLE` on our own server was the §3.7 budget.
fn test_done_ends_an_idle_on_a_socket_and_the_session_survives_it() {
	srv := imap_start_server('notify') or {
		assert false, 'the notify cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	mut c := imap_tls_authenticated(srv.port) or {
		assert false, 'authenticate: ${err}'
		return
	}
	defer {
		c.shutdown() or {}
	}
	c.write_string('T2 SELECT INBOX\r\n') or {
		assert false, 'write SELECT: ${err}'
		return
	}
	sel := imap_tls_read_until(mut c, 'T2 OK', time.now().add(10 * time.second))
	assert sel.contains('T2 OK'), 'SELECT was refused: ${sel}'
	c.write_string('T3 IDLE\r\n') or {
		assert false, 'write IDLE: ${err}'
		return
	}
	entered := imap_tls_read_until(mut c, '+ idling', time.now().add(10 * time.second))
	assert entered.contains('+ idling'), 'IDLE was not entered: ${entered}'
	// §3.7's push seam on the wire: untagged data with no command
	// outstanding, which is the whole reason a client holds an IDLE open.
	pushed := imap_tls_read_until(mut c, 'EXISTS', time.now().add(15 * time.second))
	assert pushed.contains('* 2 EXISTS'), 'no untagged notification reached the idling session: ${pushed}'
	// `DONE` carries no tag; what it completes is the `IDLE`'s own.
	c.write_string('DONE\r\n') or {
		assert false, 'write DONE: ${err}'
		return
	}
	done := imap_tls_read_until(mut c, 'T3 OK', time.now().add(10 * time.second))
	assert done.contains('T3 OK IDLE terminated'), 'DONE did not complete the IDLE tag (RFC 9051 §6.3.13): ${done}'
	assert !done.contains('BAD'), 'DONE was answered BAD (#1428): ${done}'
	// §6.3.13's other half: ending an IDLE ends the IDLE, not the session.
	c.write_string('T4 NOOP\r\n') or {
		assert false, 'write NOOP: ${err}'
		return
	}
	after := imap_tls_read_until(mut c, 'T4 OK', time.now().add(10 * time.second))
	assert after.contains('T4 OK'), 'the session was unusable after DONE: ${after}'
}

fn test_the_rate_window_refuses_a_flood_with_a_bye() {
	srv := imap_start_server('rate') or {
		assert false, 'the rate-window cx imap server did not start'
		return
	}
	defer {
		imap_stop_server(srv.pid)
	}
	mut c := imap_tls_authenticated(srv.port) or {
		assert false, 'authenticate: ${err}'
		return
	}
	defer {
		c.shutdown() or {}
	}
	// `[rate window="1m" max=3]`: AUTHENTICATE was the first command, so
	// the second and third NOOP are inside the bound and the fourth
	// command is over it. §5.4's refusal is a `* BYE` and a close, never a
	// silent drop — "a client that is told to back off does, and a client
	// that sees a TCP reset reconnects immediately".
	for i in 2 .. 6 {
		c.write_string('T${i} NOOP\r\n') or { break }
	}
	seen := imap_tls_read_until(mut c, '* BYE', time.now().add(15 * time.second))
	assert seen.contains('T2 OK'), 'a command inside the rate window was refused: ${seen}'
	assert seen.contains('* BYE'), 'a flood past the rate window was not refused with a BYE: ${seen}'
	assert seen.contains('too many commands in 1m'), 'the BYE did not name the rate window (§5.4): ${seen}'
	// The count and the refusal are the PURE machine's (imap-207); what
	// this row adds is that the refusal reaches a real peer over a real
	// socket rather than stopping at the fold.
	assert !seen.contains('T5 OK'), 'a command past the rate window was answered anyway: ${seen}'
}

// ── 10. §3.4's IDLE re-issue, counted on the wire ───────────────────────
//
// A scripted TLS server that speaks just enough of the dialogue to reach
// IDLE and then COUNTS how many `IDLE` commands arrive. The re-issue is a
// CLIENT behavior, so it has to be measured from the other side; `reissue`
// is the opt §3.4 names so a 25-minute period can be a 400-millisecond one
// in a test without the source being edited to measure it.

// The count is kept in a FILE rather than a shared global: a test binary
// here is not built with `-enable-globals`, and a spawned thread writing
// one line per IDLE is both simpler to read and visible in a failure.
fn imap_idle_script_server(port int, cert string, key string, tally string) ! {
	mut l := mbedtls.new_ssl_listener('127.0.0.1:${port}', mbedtls.SSLConnectConfig{
		cert:     cert
		cert_key: key
		validate: false
	})!
	spawn fn (mut l mbedtls.SSLListener, tally string) {
		defer {
			l.shutdown() or {}
		}
		mut c := l.accept() or { return }
		defer {
			c.shutdown() or {}
		}
		c.set_read_timeout(10 * time.second)
		c.write_string('* OK [CAPABILITY IMAP4rev2 LITERAL- SASL-IR ENABLE IDLE AUTH=PLAIN] ready\r\n') or {
			return
		}
		mut idles := 0
		mut idle_tag := ''
		mut pending := ''
		for {
			mut buf := []u8{len: 4096}
			n := c.read(mut buf) or { return }
			if n <= 0 {
				return
			}
			pending += buf[..n].bytestr()
			for pending.contains('\r\n') {
				line := pending.all_before('\r\n')
				pending = pending.all_after_first('\r\n')
				tag := line.all_before(' ')
				rest := line.all_after(' ')
				verb := rest.all_before(' ').to_upper()
				if line.trim_space() == 'DONE' {
					// The tag echoed here is the tag of the IDLE being
					// terminated — the client reads until it sees THAT tag
					// and sends nothing until it does, so a tag invented
					// here parks the whole dialogue (§5.2: "the server
					// echoes it exactly").
					c.write_string('${idle_tag} OK IDLE terminated\r\n') or { return }
					continue
				}
				match verb {
					'AUTHENTICATE' {
						c.write_string('${tag} OK [CAPABILITY IMAP4rev2 LITERAL- SASL-IR ENABLE IDLE] authenticated\r\n') or {
							return
						}
					}
					'CAPABILITY' {
						c.write_string('* CAPABILITY IMAP4rev2 LITERAL- SASL-IR ENABLE IDLE\r\n${tag} OK CAPABILITY completed\r\n') or {
							return
						}
					}
					'ENABLE' {
						c.write_string('* ENABLED IMAP4rev2\r\n${tag} OK ENABLE completed\r\n') or {
							return
						}
					}
					'SELECT' {
						c.write_string('* 2 EXISTS\r\n* OK [UIDVALIDITY 1] ok\r\n* OK [UIDNEXT 5] ok\r\n${tag} OK [READ-WRITE] SELECT completed\r\n') or {
							return
						}
					}
					'IDLE' {
						idles++
						idle_tag = tag
						mut f := os.open_append(tally) or { return }
						f.writeln('IDLE') or {}
						f.close()
						c.write_string('+ idling\r\n') or { return }
						if idles >= 3 {
							// Three IDLEs means two re-issues were observed
							// ON THE WIRE. Push one update so the client
							// yields, then close so its iterator ends and
							// the program can report.
							c.write_string('* 3 EXISTS\r\n') or { return }
							time.sleep(200 * time.millisecond)
							return
						}
					}
					else {
						c.write_string('${tag} OK completed\r\n') or { return }
					}
				}
			}
		}
	}(mut l, tally)
}

fn test_idle_reissues_done_and_idle_inside_its_period() {
	port := imap_port(12)
	pair := imap_tls_pair()
	cert := pair.cert_path
	key := pair.key_path
	tally := os.join_path(os.temp_dir(), 'imap_idle_tally_${os.getpid()}_${time.now().unix_nano()}.log')
	os.write_file(tally, '') or {
		assert false, 'tally: ${err}'
		return
	}
	imap_idle_script_server(port, cert, key, tally) or {
		assert false, 'the scripted IDLE server did not bind: ${err}'
		return
	}
	prog := imap_client_head(port) + '      [= \$sel [\$imap:select \$s "INBOX"]]\n' +
		'      [= \$ups [?for [in \$u [\$imap:idle \$s {reissue: "400ms"}]] [yield [\$string \$u@name]]]]\n' +
		imap_report('[\$concat "IDLE<" [\$strings:join \$ups ","] ">"]')
	started := time.now()
	out := imap_run_client(prog, port)
	elapsed := time.since(started)
	seen := os.read_lines(tally) or { []string{} }.filter(it.trim_space() == 'IDLE').len
	// §3.4 — "`idle` re-issues DONE/IDLE before the 29-minute limit RFC
	// 2177 §3 advises". THREE IDLE commands on the wire is the first one
	// plus two re-issues, and each one cost a DONE the scripted server
	// answered: the re-issue is measured, not asserted.
	assert seen >= 3, 'the IDLE was not re-issued on the wire (saw ${seen} IDLE commands): ${out}'
	assert out.contains('IDLE<EXISTS>'), 'the update pushed after the re-issues did not reach the caller: ${out}'
	// Two 400ms periods have to have elapsed for three IDLEs to exist.
	assert elapsed > 700 * time.millisecond, 'three IDLEs arrived faster than two periods: ${elapsed}'
}
