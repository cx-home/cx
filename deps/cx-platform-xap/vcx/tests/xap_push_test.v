module main

import cxnet
import encoding.base64
import net
import os
import sync
import testenv
import time

// xap_push_test.v — cx-platform-xap#21 slice 1: [$xap:push-send] against a
// local push service (an ephemeral port of this process, never a fixture
// port): the RFC 8030 POST carries TTL / Urgency / Topic, Content-Encoding
// aes128gcm and an RFC 8292 vapid Authorization that verifies for the
// endpoint's origin; the body decrypts with the subscription's own key (RFC
// 8291); a 201 answers [push-sent location=…], a 410 [push-expired], a 429
// [push-failed retry-after=…].

struct PushSeen {
mut:
	reqs []string
	body [][]u8
}

// ps_serve answers each connection with the next canned reply, recording the
// request head and body.
fn ps_serve(mut l net.TcpListener, replies []string, mut seen PushSeen, mu &sync.Mutex) {
	l.set_accept_timeout(60 * time.second)
	for r in replies {
		mut c := l.accept() or { return }
		c.set_read_timeout(20 * time.second)
		mut raw := []u8{}
		mut buf := []u8{len: 8192}
		for {
			n := c.read(mut buf) or { break }
			if n <= 0 {
				break
			}
			raw << buf[..n]
			s := raw.bytestr()
			if s.contains('\r\n\r\n') {
				head := s.all_before('\r\n\r\n')
				mut cl := 0
				for line in head.split('\r\n') {
					if line.to_lower().starts_with('content-length:') {
						cl = line.all_after(':').trim_space().int()
					}
				}
				if raw.len >= head.len + 4 + cl {
					mu.lock()
					seen.reqs << head
					seen.body << raw[head.len + 4..head.len + 4 + cl].clone()
					mu.unlock()
					break
				}
			}
		}
		c.write_string(r) or {}
		c.close() or {}
	}
}

fn ps_header(head string, name string) string {
	for line in head.split('\r\n') {
		if line.to_lower().starts_with(name.to_lower() + ':') {
			return line.all_after(':').trim_space()
		}
	}
	return ''
}

fn test_push_send_delivers_an_rfc_8291_message_and_reads_the_replies() {
	ua := cxnet.webpush_keypair()!
	auth := [u8(9), 8, 7, 6, 5, 4, 3, 2, 1, 0, 1, 2, 3, 4, 5, 6]
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	port := l.addr()!.port()!
	replies := [
		'HTTP/1.1 201 Created\r\nLocation: http://127.0.0.1:${port}/m/1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 410 Gone\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 7\r\nContent-Length: 4\r\nConnection: close\r\n\r\nslow',
	]
	mut seen := &PushSeen{}
	mu := sync.new_mutex()
	th := spawn ps_serve(mut l, replies, mut seen, mu)
	endpoint := 'http://127.0.0.1:${port}/push/sub-1'
	prog := os.join_path(os.temp_dir(), 'xap_push_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n" +
		"[?let [= \$sub {endpoint: '${endpoint}' keys: {p256dh: '${base64.url_encode(ua.q)}' auth: '${base64.url_encode(auth)}'}}]\n" +
		'      [= \$k [\$xap:push-keypair]]\n' +
		"      [= \$o {vapid-key: \$k subject: 'mailto:ops@example.com' ttl: 600 urgency: :high topic: 'goal'}]\n" +
		"  ([\$xap:push-send \$sub 'goal scored' \$o], [\$xap:push-send \$sub 'again' \$o], [\$xap:push-send \$sub 'third' \$o])]\n")!
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1:${port} --allow-clock --allow-random --allow-read ${prog}')
	th.wait()
	l.close() or {}
	out := r.output
	assert out.contains('[push-sent status=201 endpoint=\'${endpoint}\' location=\'http://127.0.0.1:${port}/m/1\']')
		|| out.contains('[push-sent status=201 endpoint=${endpoint} location=http://127.0.0.1:${port}/m/1]'), out
	assert out.contains('[push-expired status=410'), out
	assert out.contains('[push-failed status=429') && (out.contains('retry-after=7') || out.contains("retry-after='7'")), out
	assert seen.reqs.len == 3, '${seen.reqs}'
	head := seen.reqs[0]
	assert head.starts_with('POST /push/sub-1 '), head
	assert ps_header(head, 'TTL') == '600', head
	assert ps_header(head, 'Urgency') == 'high', head
	assert ps_header(head, 'Topic') == 'goal', head
	assert ps_header(head, 'Content-Encoding') == 'aes128gcm', head
	claims := cxnet.webpush_vapid_verify(ps_header(head, 'Authorization'))!
	assert claims.contains('"aud":"http://127.0.0.1:${port}"'), claims
	assert claims.contains('"sub":"mailto:ops@example.com"'), claims
	assert cxnet.webpush_decrypt(ua.d, ua.q, auth, seen.body[0])!.bytestr() == 'goal scored'
	assert cxnet.webpush_decrypt(ua.d, ua.q, auth, seen.body[1])!.bytestr() == 'again'
	assert seen.body[0][21..86] != seen.body[1][21..86], 'a fresh sender key per message'
}

fn test_push_send_without_the_net_grant_refuses_and_sends_nothing() {
	prog := os.join_path(os.temp_dir(), 'xap_push_deny_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n" +
		"[?let [= \$k [\$xap:push-keypair]]\n" +
		"  [\$xap:push-send {endpoint: 'https://push.example.net/p/1' keys: {p256dh: '${base64.url_encode(cxnet.webpush_keypair()!.q)}' auth: 'AAAAAAAAAAAAAAAAAAAAAA'}} 'x' {vapid-key: \$k subject: 'mailto:a@b.c'}]]\n")!
	r := os.execute('${testenv.cx_bin()} --allow-clock --allow-random --allow-read ${prog}')
	assert r.output.contains('CXER0271'), r.output
}

// xp_free_port answers a port the kernel just handed out (ephemeral; the
// listener is closed before the cx server binds it).
fn xp_free_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
	port := l.addr() or { panic(err) }.port() or { panic(err) }
	l.close() or {}
	return port
}

// slice 2 (xap.md §29.1): [$xap:serve … {push: …}] serves the browser half and
// keeps the subscription; [$xap:push-notify] delivers to it, and forgets it
// once the push service answers 410.
fn test_the_bridge_keeps_a_subscription_and_push_notify_delivers_and_forgets() {
	ua := cxnet.webpush_keypair()!
	auth := [u8(0), 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	pport := l.addr()!.port()!
	replies := [
		'HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 410 Gone\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
	]
	mut seen := &PushSeen{}
	mu := sync.new_mutex()
	th := spawn ps_serve(mut l, replies, mut seen, mu)
	sport := xp_free_port()
	base := 'http://127.0.0.1:${sport}'
	sub := '{"endpoint":"http://127.0.0.1:${pport}/push/a","keys":{"p256dh":"${base64.url_encode(ua.q)}","auth":"${base64.url_encode(auth)}"}}'
	prog := os.join_path(os.temp_dir(), 'xap_push_serve_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-stdlib/http-client' as=hc]\n" +
		'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
		'[?let [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' +
		'      [= \$k [\$xap:push-keypair]]\n' +
		"      [= \$srv [\$xap:serve '${base}' {runtime: \$rt block: false push: {vapid-key: \$k subject: 'mailto:ops@example.com'}}]]\n" +
		"      [= \$sub '${sub}']\n" +
		"  ([\$hc:body-text [\$hc:post '${base}/push/subscribe' \$sub {headers: {'Content-Type': 'application/json'}}]],\n" +
		"   [\$hc:body-text [\$hc:get '${base}/push/key']],\n" +
		"   [\$hc:get '${base}/xap-push-sw.js']@status,\n" +
		"   [\$hc:body-text [\$hc:get '${base}/']],\n" +
		"   [\$xap:push-notify \$rt 'anonymous' '{\"title\":\"goal\"}' {ttl: 60}],\n" +
		"   [\$xap:push-notify \$rt 'anonymous' 'second'],\n" +
		"   [\$xap:push-notify \$rt 'anonymous' 'third'])]\n")!
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-random --allow-read ${prog}')
	th.wait()
	l.close() or {}
	out := r.output
	assert out.contains("'subscribed\\n'"), out
	assert out.contains('applicationServerKey'), out
	assert out.contains(', 200, '), out
	assert out.contains('/xap-push.js'), 'the fallback page carries the subscription flow: ${out}'
	assert out.contains('[push-notified principal=anonymous sent=1 expired=0 failed=0'), out
	assert out.contains('[push-notified principal=anonymous sent=0 expired=1 failed=0'), out
	assert out.contains('[push-notified principal=anonymous sent=0 expired=0 failed=0 retried=0]'), 'the expired subscription is forgotten: ${out}'
	assert seen.body.len == 2, '${seen.reqs}'
	assert ps_header(seen.reqs[0], 'TTL') == '60'
	assert cxnet.webpush_decrypt(ua.d, ua.q, auth, seen.body[0])!.bytestr() == '{"title":"goal"}'
	assert cxnet.webpush_decrypt(ua.d, ua.q, auth, seen.body[1])!.bytestr() == 'second'
}

// the fan-out (xap.md §29.1): :all over three subscriptions on a pool of two,
// a 429 retried after its Retry-After; the answer counts, it does not list sent pushes.
fn test_push_notify_fans_out_on_a_bounded_pool_and_retries_a_429() {
	auth := []u8{len: 16, init: 3}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	pport := l.addr()!.port()!
	replies := [
		'HTTP/1.1 429 Too Many Requests\r\nRetry-After: 1\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
	]
	mut seen := &PushSeen{}
	mu := sync.new_mutex()
	th := spawn ps_serve(mut l, replies, mut seen, mu)
	sport := xp_free_port()
	base := 'http://127.0.0.1:${sport}'
	mut posts := []string{}
	for i in 0 .. 3 {
		k := cxnet.webpush_keypair()!
		sub := '{"endpoint":"http://127.0.0.1:${pport}/push/f${i}","keys":{"p256dh":"${base64.url_encode(k.q)}","auth":"${base64.url_encode(auth)}"}}'
		posts << "   [\$hc:post '${base}/push/subscribe' '${sub}' {headers: {'Content-Type': 'application/json'}}]@status,\n"
	}
	prog := os.join_path(os.temp_dir(), 'xap_push_fan_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-stdlib/http-client' as=hc]\n" +
		'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
		'[?let [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' +
		'      [= \$k [\$xap:push-keypair]]\n' +
		"      [= \$srv [\$xap:serve '${base}' {runtime: \$rt block: false push: {vapid-key: \$k subject: 'mailto:ops@example.com'}}]]\n" +
		'  (\n' + posts.join('') +
		"   [\$xap:push-notify \$rt :all 'fan' {concurrency: 2 retries: 1}])]\n")!
	r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-random --allow-read ${prog}')
	th.wait()
	l.close() or {}
	out := r.output
	assert out.contains('(201, 201, 201, '), out
	assert out.contains("[push-notified principal=':all' sent=3 expired=0 failed=0 retried=1]"), out
	assert seen.body.len == 4, '${seen.reqs}'
	// the pool and retry bounds are a closed range: 0 or 257 workers, 11 retries refuse
	for opt, msg in {
		'{concurrency: 0}':   'concurrency: is 1..256'
		'{concurrency: 257}': 'concurrency: is 1..256'
		'{retries: 11}':      'retries: is 0..10'
	} {
		bport := xp_free_port()
		bprog := os.join_path(os.temp_dir(), 'xap_push_fan_bound_${os.getpid()}.cx')
		os.write_file(bprog, "[?lib 'cx-platform/xap' as=xap]\n" +
			'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
			'[?let [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' +
			'      [= \$k [\$xap:push-keypair]]\n' +
			"      [= \$srv [\$xap:serve 'http://127.0.0.1:${bport}' {runtime: \$rt block: false push: {vapid-key: \$k subject: 'mailto:ops@example.com'}}]]\n" +
			"  [\$xap:push-notify \$rt :all 'fan' ${opt}]]\n")!
		br := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-random --allow-read ${bprog}')
		assert br.output.contains(msg), '${opt}: ${br.output}'
	}
}

// §29.2: push: {from: …} — a fabric consumer drives push-notify from a stream,
// so a delivery outlives the request that queued it. A producer publishes
// [notify …] events and returns; the bridge's consumer delivers each one to
// the subscriptions it names, skips (and acknowledges) an entry that is not a
// [notify], and acknowledges the batch once its notifies answered: the group
// has nothing left to receive.
fn test_a_fabric_consumer_delivers_published_notify_events() {
	ua := cxnet.webpush_keypair()!
	auth := []u8{len: 16, init: 7}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	pport := l.addr()!.port()!
	replies := [
		'HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
		'HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n',
	]
	mut seen := &PushSeen{}
	mu := sync.new_mutex()
	th := spawn ps_serve(mut l, replies, mut seen, mu)
	sport := xp_free_port()
	base := 'http://127.0.0.1:${sport}'
	sub := '{"endpoint":"http://127.0.0.1:${pport}/push/c","keys":{"p256dh":"${base64.url_encode(ua.q)}","auth":"${base64.url_encode(auth)}"}}'
	prog := os.join_path(os.temp_dir(), 'xap_push_consume_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-stdlib/http-client' as=hc]\n" +
		"[?lib 'cx-platform/fabric' as=fabric]\n[?lib 'cx-platform/journal' as=journal]\n" +
		'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' + '[?let [= \$j [\$journal:open "mem://push-consume" "demo"]]\n' + '      [= \$f [\$fabric:open \$j]]\n' + '      [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' + '      [= \$k [\$xap:push-keypair]]\n' + "      [= \$srv [\$xap:serve '${base}' {runtime: \$rt block: false push: {vapid-key: \$k subject: 'mailto:ops@example.com' from: {fabric: \$f stream: \"notify\" group: \"push\" concurrency: 2}}}]]\n" + "      [= \$s1 [\$hc:post '${base}/push/subscribe' '${sub}' {headers: {'Content-Type': 'application/json'}}]@status]\n" + '      [= \$p1 [\$fabric:publish \$f "notify" [notify to="anonymous" title="Goal" body="1-0" ttl=60] {actor: "feed" authority: "sim"}]]\n' + '      [= \$p2 [\$fabric:publish \$f "notify" [bogus] {actor: "feed" authority: "sim"}]]\n' + '      [= \$p3 [\$fabric:publish \$f "notify" [notify to=":all" [payload "raw"]] {actor: "feed" authority: "sim"}]]\n' + '      [= \$w [?sleep 4s]]\n' + '      [= \$g [\$fabric:subscribe \$f "notify" "*" {group: "push"}]]\n' + '      [= \$left [?receive from=\$g max=32]]\n' + '  (\$s1, [\$count \$left])]\n')!
	r :=
		os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-random --allow-read ${prog}')
	th.wait()
	l.close() or {}
	out := r.output
	assert out.contains('(201, 0)'), 'the consumer acknowledged every entry: ${out}'
	assert out.contains('seq 2 skipped and acked: not a [notify …] event (got bogus)'), out
	assert seen.body.len == 2, '${seen.reqs} ${out}'
	assert ps_header(seen.reqs[0], 'TTL') == '60'
	assert cxnet.webpush_decrypt(ua.d, ua.q, auth, seen.body[0])!.bytestr() == '{"title":"Goal","body":"1-0"}'
	assert cxnet.webpush_decrypt(ua.d, ua.q, auth, seen.body[1])!.bytestr() == 'raw'
	// a from: without its group refuses the serve before anything binds
	bport := xp_free_port()
	bprog := os.join_path(os.temp_dir(), 'xap_push_consume_bad_${os.getpid()}.cx')
	os.write_file(bprog, "[?lib 'cx-platform/xap' as=xap]\n" +
		'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' + '[?let [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' + '      [= \$k [\$xap:push-keypair]]\n' + "  [\$xap:serve 'http://127.0.0.1:${bport}' {runtime: \$rt block: false push: {vapid-key: \$k subject: 'mailto:ops@example.com' from: {fabric: \"mem://x\" stream: \"notify\"}}}]]\n")!
	br :=
		os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-random --allow-read ${bprog}')
	assert br.output.contains('serve push: from: needs group:'), br.output
}

// §29.2: a notify whose pushes still fail after their retries is recorded as
// [push-undelivered …] and named on stderr — status, reason and the push
// service's host, never the endpoint's path (the subscription's capability), so
// whoever runs the bridge sees why a live delivery did not arrive.
fn test_a_fabric_consumer_names_an_undelivered_push_on_stderr() {
	ua := cxnet.webpush_keypair()!
	auth := []u8{len: 16, init: 9}
	mut l := net.listen_tcp(.ip, '127.0.0.1:0')!
	pport := l.addr()!.port()!
	replies := [
		'HTTP/1.1 403 Forbidden\r\nContent-Length: 11\r\nConnection: close\r\n\r\nBadJwtToken',
	]
	mut seen := &PushSeen{}
	mu := sync.new_mutex()
	th := spawn ps_serve(mut l, replies, mut seen, mu)
	sport := xp_free_port()
	base := 'http://127.0.0.1:${sport}'
	sub := '{"endpoint":"http://127.0.0.1:${pport}/push/secret-path","keys":{"p256dh":"${base64.url_encode(ua.q)}","auth":"${base64.url_encode(auth)}"}}'
	prog := os.join_path(os.temp_dir(), 'xap_push_undelivered_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-stdlib/http-client' as=hc]\n" +
		"[?lib 'cx-platform/fabric' as=fabric]\n[?lib 'cx-platform/journal' as=journal]\n" +
		'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
		'[?let [= \$j [\$journal:open "mem://push-undelivered" "demo"]]\n' +
		'      [= \$f [\$fabric:open \$j]]\n' +
		'      [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' +
		'      [= \$k [\$xap:push-keypair]]\n' +
		"      [= \$srv [\$xap:serve '${base}' {runtime: \$rt block: false push: {vapid-key: \$k subject: 'mailto:ops@example.com' from: {fabric: \$f stream: \"notify\" group: \"push\" retries: 0}}}]]\n" +
		"      [= \$s1 [\$hc:post '${base}/push/subscribe' '${sub}' {headers: {'Content-Type': 'application/json'}}]@status]\n" +
		'      [= \$p1 [\$fabric:publish \$f "notify" [notify to="anonymous" title="Goal"] {actor: "feed" authority: "sim"}]]\n' +
		'      [= \$w [?sleep 3s]]\n' + '  \$s1]\n')!
	r :=
		os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 --allow-clock --allow-random --allow-read ${prog}')
	th.wait()
	l.close() or {}
	out := r.output
	assert seen.body.len == 1, '${seen.reqs} ${out}'
	assert out.contains('push consumer "notify" seq 1 undelivered: 1 failed: status=403 BadJwtToken (127.0.0.1:${pport})'), out
	assert !out.contains('secret-path'), out
}
