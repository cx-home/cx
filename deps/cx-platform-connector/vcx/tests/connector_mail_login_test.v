module main

import net
import os
import testenv
import time

// connector_mail_login_test.v — THE REAL-SOCKET STEP for the connector kit's
// MAIL LOGIN: a stored credential reaching SMTP AUTH and IMAP AUTHENTICATE
// (cx-platform-connector#13; spec/03-approved/platform/connector.md §3.16,
// §3.17, §4.2; cx-private #1462; RULED: SEC-1, 1430-e).
//
// Every DECISION a mail kind takes is graded hermetically by connector-1000 …
// 1049 and 1100 … 1149, and connector_mail_test.v grades the unauthenticated
// submission. What this file adds is the LOGIN: the deployment binds a
// credential HANDLE, the kit resolves it through cx-platform/secrets' one
// resolve seam for the one session, and the seam's SECRET reaches the mail
// module inside the [sasl-auth] — where cx-platform/mail consumes it at the
// wire and nothing hands it back. The handle's one value is the pair
// `user:secret`, split where it is consumed (§2.5's basic scheme, §4.2).
//
// Two things are asserted, each in one transcript compared byte for byte:
//
//   1. kind=imap — `walk` of a folder over implicit TLS against the mail
//      repository's own in-process server (`imap:serve`), authenticated by
//      the sealed pair: the page's messages by UID, the walk stopped where
//      the mailbox ends, and the one [imap] record carrying the folder and
//      never a message;
//   2. kind=smtp — `run` of one delivery over implicit TLS with AUTH PLAIN
//      from the same kind of handle: accepted, both recipients reached, and
//      the server's handler holding the message.
//
// The credential lives in the process environment behind an `env` provider —
// the development profile's provider (secrets.md §2.1), which is what a test
// is; the transcript never carries it, and each program asserts so.
//
// The TLS identity is a self-signed loopback pair generated at run time with
// the system openssl (the mail repository's tls_loopback_pair.v discipline,
// KEY-1, RULED: D59a); the kit dials it with the deployment's transport map
// saying `tls-verify: 'false'`, which is the loopback test peer's allowance
// and nothing a feature document can say.

fn login_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

// A disjoint PID + nanosecond-salted band (29200-29299), clear of the mail
// repository's (28800-28995) and of connector_mail_test.v's (29100-29199).
fn login_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 29200 + int(salt)
}

fn login_pid_alive(pid string) bool {
	if pid == '' {
		return false
	}
	return os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

fn login_wait_own_listener(pid string, port int) bool {
	deadline := time.now().add(15 * time.second)
	for time.now() < deadline {
		if !login_pid_alive(pid) {
			return false
		}
		mut c := net.dial_tcp('127.0.0.1:${port}') or {
			time.sleep(60 * time.millisecond)
			continue
		}
		c.close() or {}
		return true
	}
	return false
}

struct LoginPair {
	cert string
	key  string
}

fn login_tls_pair(dir string) LoginPair {
	openssl := os.find_abs_path_of_executable('openssl') or {
		panic('mail login step: `openssl` not found on PATH — the loopback TLS pair is generated at run time with the system openssl (RULED: D59a); this step does not skip silently')
	}
	cert := os.join_path(dir, 'login_cert.pem')
	key := os.join_path(dir, 'login_key.pem')
	res := os.execute('${openssl} req -x509 -newkey rsa:2048 -nodes -keyout ${key} -out ${cert} -days 7300 -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1')
	assert res.exit_code == 0, 'openssl req failed: ${res.output}'
	return LoginPair{cert, key}
}

struct LoginServer {
	pid  string
	log  string
	port int
}

fn login_start(dir string, name string, program string) ?LoginServer {
	cx := login_cx()
	for _ in 0 .. 6 {
		p := login_pick_port()
		srv := os.join_path(dir, '${name}_${p}.cx')
		os.write_file(srv, program.replace('@PORT@', '${p}')) or { panic('cannot write ${srv}: ${err}') }
		l := os.join_path(dir, '${name}_${p}.log')
		r := os.execute('${cx} --allow-net --allow-read --allow-write ${srv} >${l} 2>&1 </dev/null & echo \$!')
		q := r.output.trim_space()
		if login_wait_own_listener(q, p) {
			testenv.reap_with_parent(q)
			return LoginServer{q, l, p}
		}
		if q != '' {
			os.execute('kill ${q} 2>/dev/null')
		}
		time.sleep(120 * time.millisecond)
	}
	return none
}

const login_imap_server = r'
[?lib "cx-platform/imap"]
[$imap:serve "tls://127.0.0.1:@PORT@"
  [?fn ($op) [?let [= $k [$string $op@kind]]
    [?if [= $k "select"] [then [op-result [mailbox name="INBOX" uidvalidity=7 uidnext=3 highest-modseq=10 exists=2]]]
    [else [?if [= $k "fetch"] [then [op-result [msg seq=1 uid=1 size=18 modseq=7 [flag "\\Seen"]] [msg seq=2 uid=2 size=9 modseq=9]]]
    [else [?if [= $k "list"] [then [op-result [mailbox name="INBOX" delimiter="/"]]]
    [else [op-result]]]]]]]]]
  {block: true,
   policy: [imap-policy hostname="imap.test" tls=:required [credential authcid="tim" secret="tanstaaftanstaaf"]],
   tls: {cert: "@CERT@", key: "@KEY@"}}]
'

const login_smtp_server = r'
[?lib "cx-platform/smtp"]
[?lib "cx-stdlib/io" as=io]
[?lib "cx-stdlib/env" as=env]
[?lib "cx-stdlib/bytes" as=bytes]
[$smtp:serve "tls://127.0.0.1:@PORT@"
  [?fn ($d) [?let [= $w [$io:write-line [$env:stdout] [$concat "DELIVERED<" [$bytes:to-string-utf8 [$first $d/body]] ">|END|"]]]
              [smtp-verdict disposition=:accept id="q2"]]]
  {block: true,
   policy: [smtp-policy hostname="mx.test" tls=:required [credential authcid="tim" secret="tanstaaftanstaaf"]],
   tls: {cert: "@CERT@", key: "@KEY@"}}]
'

// The deployment both kit programs open: the credential a HANDLE on the
// tenant's binding, its value the env provider's, and the [authz] row
// granting the connector module `secrets:resolve` over it (§4.2, SEC-1).
const login_deployment = r"
[deployment name=mail-login
  [runtime
    [secrets [provider name=os kind=env]]
    [authz tenant=mail-login
      [delegation d-mail [tenant mail-login] [from [principal mail-operator]] [to [module 'cx-platform/connector']]
        [capabilities [secrets:resolve]] [over 'handle:os'] [assurance :t1] [signature s]]]]]
"

const login_imap_kit = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/journal' as=journal]
[?let [= $u [$audit:unbind]]
      [= $j [$journal:open 'mem://connector-mail-login' 'tenant-17']]
      [= $b [$audit:bind $j {tenant: 'tenant-17'}]]
      [= $host [host tenant=tenant-17
                 [features
                   [feature name=mailbox-feed version='1'
                     [verbs [verb name=list-mail effect=observe via=inbox
                              [summary 'Read the inbox.'] [intent [do :list-mail]]]]
                     [source
                       [gateway name=inbox kind=imap auth=basic rung=complete-ordered folders='INBOX'
                         resume=modseq items='flags,uid,modseq' peek=true
                         [paginate style=uid-range max-pages=10 size=500]]]]]
                 [connector [binding feature=mailbox-feed gateway=inbox tenant=tenant-17
                              url='imaps://127.0.0.1:@PORT@' credential='handle:os/cx-mail-login']]
                 @DEPLOYMENT@]]
      [= $h [$connector:open $host 'mailbox-feed']]
      [= $w [$connector:walk $h 'list-mail' [do 'mailbox-feed/list-mail'] {transport: {tls-verify: 'false'}}]]
      [= $q [$audit:query {module: 'connector'}]]
      [= $text [$cx:serialize ($w, $q)]]
  [imap-login
    [walk [?splice [?for [in $p $w]
                     [yield [?match $p
                              [case [err @code=$c] [refused [$string $c]]]
                              [else [page folder=$p@folder uids=[$count [?to-sequence $p/page/msg]]
                                      [?splice [?for [in $m $p/page/msg] [yield [msg uid=$m@uid]]]]]]]]]]]
    [records [?splice [?for [in $r $q/audit] [in $i $r/detail/outbound/imap]
                        [yield [imap folder=[$string $i@folder] subject=[$string $r@subject]]]]]]
    [secret-absent [not [$str-contains $text 'tanstaaf']]]]]
"

const login_smtp_kit = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-stdlib/email' as=email]
[?let [= $u [$audit:unbind]]
      [= $j [$journal:open 'mem://connector-mail-login-smtp' 'tenant-17']]
      [= $b [$audit:bind $j {tenant: 'tenant-17'}]]
      [= $host [host tenant=tenant-17
                 [features
                   [feature name=orders-mail version='1'
                     [verbs [verb name=send-confirmation effect=act via=order-mail
                              [summary 'Send one order confirmation.'] [intent [do :send-confirmation]]]]
                     [source
                       [gateway name=order-mail kind=smtp auth=basic envelope-from='ops@example.test'
                         max-rcpt=10 defer-wait='2m' tls=required
                         [paginate style=delivery max-pages=1]
                         [limits max-message-bytes=65536]]]]]
                 [connector [binding feature=orders-mail gateway=order-mail tenant=tenant-17
                              url='smtps://127.0.0.1:@PORT@' credential='handle:os/cx-mail-login']]
                 @DEPLOYMENT@]]
      [= $h [$connector:open $host 'orders-mail']]
      [= $msg [$email:build {from: 'ops@example.test', to: 'buyer@partner.example', subject: 'Order 4472 confirmed', body: 'the order is confirmed'}]]
      [= $sent [$connector:run $h 'send-confirmation'
                 [do 'orders-mail/send-confirmation'
                   [envelope [mail-from 'ops@example.test'] [rcpt-to 'buyer@partner.example'] [rcpt-to 'ap@partner.example']]
                   $msg]
                 {transport: {tls-verify: 'false'}}]]
      [= $text [$cx:serialize $sent]]
  [smtp-login
    [sent [?match $sent [case [err @code=$e] [$string $e]]
            [else [delivered accepted=$sent@accepted recipients=$sent@recipients reply=$sent/smtp-reply@code]]]]
    [secret-absent [not [$str-contains $text 'tanstaaf']]]]]
"

fn login_run(dir string, name string, program string, port int, extra string) (int, string) {
	kit := os.join_path(dir, '${name}.cx')
	os.write_file(kit, program.replace('@PORT@', '${port}').replace('@DEPLOYMENT@', login_deployment)) or {
		panic('cannot write ${kit}: ${err}')
	}
	res := os.execute('CX_MAIL_LOGIN=tim:tanstaaftanstaaf ${login_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${kit} 2>&1')
	return res.exit_code, res.output.trim_space()
}

// The record's folder is a plain string atom and renders BARE, as the page's
// folder= does; the subject quotes because a URL would otherwise not read back
// as one string.
const login_imap_expected = "[imap-login [walk [page folder=INBOX uids=2 [msg uid=1] [msg uid=2]]] [records [imap folder=INBOX subject='imaps://127.0.0.1:@PORT@/INBOX']] [secret-absent true]]"

const login_smtp_expected = "[smtp-login [sent [delivered accepted=true recipients=2 reply=250]] [secret-absent true]]"

fn test_kind_imap_walks_a_folder_logged_in_by_a_stored_credential() {
	dir := os.join_path(os.temp_dir(), 'cx-mail-login-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	pair := login_tls_pair(dir)
	srv := login_start(dir, 'imap_srv', login_imap_server.replace('@CERT@', pair.cert).replace('@KEY@',
		pair.key)) or {
		assert false, 'the in-process imap server did not start on a free port'
		return
	}
	defer {
		os.execute('kill ${srv.pid} 2>/dev/null')
	}
	code, got := login_run(dir, 'imap_kit', login_imap_kit, srv.port, '')
	want := login_imap_expected.replace('@PORT@', '${srv.port}')
	if code != 0 || got != want {
		eprintln('imap login step: exit ${code}')
		eprintln('--- expected')
		eprintln(want)
		eprintln('--- got')
		eprintln(got)
		eprintln('--- server log')
		eprintln(os.read_file(srv.log) or { '' })
	}
	assert code == 0
	assert got == want
}

fn test_kind_smtp_delivers_authenticated_by_a_stored_credential() {
	dir := os.join_path(os.temp_dir(), 'cx-mail-login-smtp-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	pair := login_tls_pair(dir)
	srv := login_start(dir, 'smtp_srv', login_smtp_server.replace('@CERT@', pair.cert).replace('@KEY@',
		pair.key)) or {
		assert false, 'the in-process smtp server did not start on a free port'
		return
	}
	defer {
		os.execute('kill ${srv.pid} 2>/dev/null')
	}
	code, got := login_run(dir, 'smtp_kit', login_smtp_kit, srv.port, '')
	if code != 0 || got != login_smtp_expected {
		eprintln('smtp login step: exit ${code}')
		eprintln('--- expected')
		eprintln(login_smtp_expected)
		eprintln('--- got')
		eprintln(got)
		eprintln('--- server log')
		eprintln(os.read_file(srv.log) or { '' })
	}
	assert code == 0
	assert got == login_smtp_expected
	time.sleep(200 * time.millisecond)
	seen := os.read_file(srv.log) or { '' }
	assert seen.count('DELIVERED<') == 1, 'the server saw ${seen.count('DELIVERED<')} deliveries, not one: ${seen}'
	assert seen.contains('Order 4472 confirmed'), 'the server never saw the message the caller built: ${seen}'
}

fn test_the_login_step_runs_this_trees_release_build() {
	want := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.exists(want) {
		eprintln('SKIP: cx binary not built')
		return
	}
	assert login_cx() == want, 'the step would run ${login_cx()}, not this tree\'s release build ${want}'
}
