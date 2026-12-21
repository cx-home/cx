module main

import net
import os
import testenv
import time

// connector_mail_test.v — THE REAL-SOCKET STEP for the connector kit's MAIL
// SINK (spec/03-approved/platform/connector.md §3.17; cx-private #1462,
// RULED: 1430-e, 1430-d, 1430-g).
//
// Every DECISION a delivery takes is already graded hermetically by
// connector-1100 … 1149: the one-page walk and its stop reasons, the reply
// classification and its two waits, the five confinement refusals, the record
// that carries the recipient DOMAIN and never an address, the declaration's
// refusals, EHLO discovery and the ingest. What this file adds is the WIRE:
// the kit's executing half submitting through `cx-platform/smtp`'s `submit`
// to the mail repository's own in-process server (`smtp:serve`) on loopback,
// in two real processes, so the planned call, the dialogue and the recorded
// acknowledgement compose into the answers §3.17 says they do.
//
// Four things are asserted, in one transcript compared byte for byte:
//
//   1. a delivery of one message to two recipients through `run` answers the
//      server's 250 2.0.0 with both recipients reached and a queue identifier
//      answered, and the server's handler received the message the caller
//      built (its subject in the body);
//   2. a delivery whose envelope sender is not the gateway's declared
//      envelope-from= is refused CXER6327 at plan and never reaches the wire
//      (the server's log shows ONE delivery, not two);
//   3. `describe` answers the server's EHLO extensions as schema nodes;
//   4. one [smtp] record per call lands on the audit sink — the delivery with
//      the recipient DOMAIN, the count and the reply, the refusal :refused —
//      and neither carries an address.
//
// THE GATEWAY IS UNAUTHENTICATED (`auth=none`) AND CLEARTEXT (`tls=none`) on
// purpose, and that is stated rather than implied: the server is our own on
// 127.0.0.1, and this file grades the plain submission. A STORED credential
// reaching AUTH — and the kind=imap half, which has no unauthenticated path at
// all — is connector_mail_login_test.v (cx-platform-connector#13).
//
// The programs are written into a temp directory at run time rather than
// checked in — test material for one step, removed with the run (#1511).

// mail_cx is the RELEASE binary the build that compiled this test produced
// (the connector_bus_test.v shape, #1682): a real-socket step graded against a
// stale binary proves nothing about this tree.
fn mail_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

// A disjoint PID + nanosecond-salted band (29100-29199), clear of the mail
// repository's own (28800-28895) and of the other connector steps'.
fn mail_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 29100 + int(salt)
}

fn mail_pid_alive(pid string) bool {
	if pid == '' {
		return false
	}
	return os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

// The spawned pid must be ALIVE at every poll: listening-but-dead is someone
// else's process on our port.
fn mail_wait_own_listener(pid string, port int) bool {
	deadline := time.now().add(15 * time.second)
	for time.now() < deadline {
		if !mail_pid_alive(pid) {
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

const mail_server_program = r'
[?lib "cx-platform/smtp"]
[?lib "cx-stdlib/io" as=io]
[?lib "cx-stdlib/env" as=env]
[?lib "cx-stdlib/bytes" as=bytes]
[$smtp:serve "tcp://127.0.0.1:@PORT@"
  [?fn ($d) [?let [= $w [$io:write-line [$env:stdout] [$concat "DELIVERED<" [$bytes:to-string-utf8 [$first $d/body]] ">|END|"]]]
              [smtp-verdict disposition=:accept id="q1"]]]
  {block: true, policy: [smtp-policy hostname="mx.test" tls=:none]}]
'

const mail_kit_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-stdlib/email' as=email]
[?let [= $u [$audit:unbind]]
      [= $j [$journal:open 'mem://connector-mail' 'tenant-17']]
      [= $b [$audit:bind $j {tenant: 'tenant-17'}]]
      [= $host [host tenant=tenant-17
                 [features
                   [feature name=orders-mail version='1'
                     [verbs [verb name=send-confirmation effect=act via=order-mail
                              [summary 'Send one order confirmation.'] [intent [do :send-confirmation]]]]
                     [source
                       [gateway name=order-mail kind=smtp auth=none envelope-from='ops@example.test'
                         max-rcpt=10 defer-wait='2m' tls=none
                         [paginate style=delivery max-pages=1]
                         [limits max-message-bytes=65536]]]]]
                 [connector [binding feature=orders-mail gateway=order-mail tenant=tenant-17 url='smtp://127.0.0.1:@PORT@']]
                 [deployment name=orders]]]
      [= $h [$connector:open $host 'orders-mail']]
      [= $msg [$email:build {from: 'ops@example.test', to: 'buyer@partner.example', subject: 'Order 4471 confirmed', body: 'the order is confirmed'}]]
      [= $sent [$connector:run $h 'send-confirmation'
                 [do 'orders-mail/send-confirmation'
                   [envelope [mail-from 'ops@example.test'] [rcpt-to 'buyer@partner.example'] [rcpt-to 'ap@partner.example']]
                   $msg]]]
      [= $spoof [$connector:run $h 'send-confirmation'
                  [do 'orders-mail/send-confirmation'
                    [envelope [mail-from 'ceo@example.test'] [rcpt-to 'buyer@partner.example']]
                    $msg]]]
      [= $caps [$connector:describe $h 'order-mail']]
      [= $q [$audit:query {module: 'connector'}]]
  [run
    [sent [?match $sent [case [err @code=$e] [$string $e]]
            [else [delivered accepted=$sent@accepted recipients=$sent@recipients queued=$sent@queued reply=$sent/smtp-reply@code enhanced=$sent/smtp-reply@enhanced]]]]
    [spoof [?match $spoof [case [err @code=$e] [$string $e]] [else 'sent']]]
    [describe [?splice [?for [in $n $caps/node] [yield [$string $n@name]]]]]
    [audit records=[$count [?to-sequence $q/audit]]
      [?splice [?for [in $r $q/audit] [in $s $r/detail/outbound/smtp]
                 [yield [smtp domains=$s@recipient-domains recipients=$s@recipients reply=[?else $s@reply '-'] enhanced=[?else $s@enhanced '-'] queued=$s@queued outcome=$s@outcome addresses=[$count [?to-sequence $r//rcpt-to]]]]]]]]]
"

const mail_expected = r"
[run [sent [delivered accepted=true recipients=2 queued=true reply=250 enhanced='2.0.0']] [spoof cx-err:CXER6327] [describe 'PIPELINING' 'SIZE' '8BITMIME' 'SMTPUTF8' 'CHUNKING' 'DSN' 'ENHANCEDSTATUSCODES'] [audit records=2 [smtp domains='partner.example' recipients=2 reply=250 enhanced='2.0.0' queued=true outcome=:completed addresses=0] [smtp domains='' recipients=0 reply='-' enhanced='-' queued=false outcome=:refused addresses=0]]]
"

fn test_connector_mail_delivers_through_the_in_process_server() {
	cx := mail_cx()
	dir := os.join_path(os.temp_dir(), 'cx-mail-step-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('mail step: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	mut port := 0
	mut pid := ''
	mut log := ''
	for _ in 0 .. 6 {
		p := mail_pick_port()
		srv := os.join_path(dir, 'mail_srv_${p}.cx')
		os.write_file(srv, mail_server_program.replace('@PORT@', '${p}')) or {
			panic('mail step: cannot write the server: ${err}')
		}
		l := os.join_path(dir, 'mail_srv_${p}.log')
		r := os.execute('${cx} --allow-net --allow-write ${srv} >${l} 2>&1 </dev/null & echo \$!')
		q := r.output.trim_space()
		if mail_wait_own_listener(q, p) {
			testenv.reap_with_parent(q)
			port, pid, log = p, q, l
			break
		}
		if q != '' {
			os.execute('kill ${q} 2>/dev/null')
		}
		time.sleep(120 * time.millisecond)
	}
	assert port > 0, 'the in-process smtp server did not start on a free port'
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	kit := os.join_path(dir, 'mail_kit.cx')
	os.write_file(kit, mail_kit_program.replace('@PORT@', '${port}')) or {
		panic('mail step: cannot write the kit program: ${err}')
	}
	res := os.execute('${cx} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${kit} 2>&1')
	got := res.output.trim_space()
	want := mail_expected.trim_space()
	if res.exit_code != 0 || got != want {
		eprintln('mail step: exit ${res.exit_code}')
		eprintln('--- expected')
		eprintln(want)
		eprintln('--- got')
		eprintln(got)
	}
	assert res.exit_code == 0
	assert got == want
	time.sleep(200 * time.millisecond)
	seen := os.read_file(log) or { '' }
	assert seen.count('DELIVERED<') == 1, 'the server saw ${seen.count('DELIVERED<')} deliveries, not one: ${seen}'
	assert seen.contains('subject: Order 4471 confirmed'), 'the server never saw the message the caller built: ${seen}'
}

// ── the binary the step grades (#1682, RULED: CXF-8) ─────────────────────
fn test_the_mail_step_runs_this_trees_release_build() {
	want := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.exists(want) {
		eprintln('SKIP: cx binary not built')
		return
	}
	assert mail_cx() == want, 'the step would run ${mail_cx()}, not this tree\'s release build ${want}'
}
