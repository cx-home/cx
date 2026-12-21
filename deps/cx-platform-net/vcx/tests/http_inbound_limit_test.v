// http_inbound_limit_test.v — cx-platform-xap#22 slice 2 (http.md §14.4): the
// `[limit …]` children of [?http-service] are token buckets checked before the
// handler runs. Over the limit the server answers 429 with Retry-After and the
// handler never runs; a bucket refills at rate/per; a route limit counts only
// its route; a malformed limit refuses the declaration.
module main

import net
import os
import time
import testenv

fn il_write(name string, content string) string {
	p := os.join_path(os.temp_dir(), '${name}_${os.getpid()}')
	os.write_file(p, content) or { panic(err) }
	return p
}

fn il_alive(pid string) bool {
	return pid != '' && os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
}

// il_listener_is: the listener on `port` is `pid`'s (lsof, else ss), so a
// neighbour's server on an overlapping band is never adopted (net#18/#19).
fn il_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

// il_start runs `src(port)` on a salted port of 43300-43599 (retrying a lost
// bind) and returns the port, the pid and the log path.
fn il_start(tag string, src fn (int) string) (int, string, string) {
	for _ in 0 .. 6 {
		salt := int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 300)
		port := 43300 + salt
		prog := il_write('il_${tag}.cx', src(port))
		log := os.join_path(os.temp_dir(), 'il_${tag}_${os.getpid()}.log')
		pid := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${prog} >${log} 2>&1 & echo \$!').output.trim_space()
		deadline := time.now().add(testenv.readiness_budget_ms() * time.millisecond)
		for time.now() < deadline {
			if !il_alive(pid) {
				break
			}
			mut c := net.dial_tcp('127.0.0.1:${port}') or {
				time.sleep(50 * time.millisecond)
				continue
			}
			c.close() or {}
			if !il_listener_is(pid, port) {
				time.sleep(50 * time.millisecond)
				continue
			}
			testenv.reap_with_parent(pid)
			return port, pid, log
		}
		os.execute('kill ${pid} 2>/dev/null')
		if !(os.read_file(log) or { '' }).contains('socket error: 48') {
			assert false, 'inbound-limit fixture server failed to start: ${os.read_file(log) or { '' }}'
		}
	}
	assert false, 'inbound-limit fixture found no free port'
	return 0, '', ''
}

// il_get answers (status, Retry-After header or '', body) for one GET.
fn il_get(port int, path string) (int, string, string) {
	r := os.execute('curl -s -i --max-time 20 http://127.0.0.1:${port}${path}')
	head := r.output.all_before('\r\n\r\n')
	body := r.output.all_after('\r\n\r\n')
	lines := head.split('\r\n')
	status := if lines.len > 0 { lines[0].all_after(' ').all_before(' ').int() } else { 0 }
	mut retry := ''
	for l in lines {
		if l.to_lower().starts_with('retry-after:') {
			retry = l.all_after(':').trim_space()
		}
	}
	return status, retry, body
}

fn il_svc(port int, limits string) string {
	return il_svc_b(port, limits, true)
}

fn il_svc_b(port int, limits string, block bool) string {
	return "[?http-service on=http port=${port} name=il
  [bind-host '127.0.0.1'] [block ${block}]
  ${limits}
  [resource [get '/a'] [response status=200 [body \"a\"]]]
  [resource [get '/slow'] [response status=200 [body \"slow\"]]]
  [resource [get '/fast'] [response status=200 [body \"fast\"]]]]
"
}

fn test_an_ip_over_its_limit_is_answered_429_with_retry_after() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid, _ := il_start('ip', fn (port int) string {
		return il_svc(port, '[limit key=ip rate=3 per=60s]')
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut got := []int{}
	mut retry := ''
	mut body := ''
	for _ in 0 .. 5 {
		st, ra, b := il_get(port, '/a')
		got << st
		if st == 429 {
			retry = ra
			body = b
		}
	}
	assert got == [200, 200, 200, 429, 429], 'rate=3 per=60s from one address: ${got}'
	assert retry.int() >= 1 && retry.int() <= 60, 'Retry-After names the seconds until a token: `${retry}`'
	assert body.contains('too many requests'), body
}

fn test_a_route_limit_counts_only_its_route() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid, _ := il_start('route', fn (port int) string {
		return il_svc(port, "[limit key=route route='/slow' rate=1 per=60s]")
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	s1, _, _ := il_get(port, '/slow')
	s2, _, _ := il_get(port, '/slow?x=1')
	f1, _, _ := il_get(port, '/fast')
	f2, _, _ := il_get(port, '/fast')
	assert [s1, s2, f1, f2] == [200, 429, 200, 200], '/slow is limited to 1 a minute and /fast is not: ${[s1, s2, f1, f2]}'
}

fn test_a_bucket_refills_at_its_rate() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid, _ := il_start('refill', fn (port int) string {
		return il_svc(port, '[limit key=ip rate=1 per=1s burst=1]')
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	a, _, _ := il_get(port, '/a')
	mut b := 0
	mut ra := ''
	// the second request must find the bucket empty: retry until two land
	// inside one second (a loaded box can space two curls a second apart)
	for _ in 0 .. 5 {
		b, ra, _ = il_get(port, '/a')
		if b == 429 {
			break
		}
	}
	assert a == 200 && b == 429, 'burst=1: ${a} then ${b}'
	assert ra == '1', 'a 1/s bucket is one second from its next token: Retry-After `${ra}`'
	time.sleep(1100 * time.millisecond)
	c, _, _ := il_get(port, '/a')
	assert c == 200, 'after a second the bucket holds a token again: ${c}'
}

// slice 3: key=principal counts per authenticated principal, checked after
// [auth …]; a request that proved no one (no [auth] on its resource) counts
// against its peer's ip. Here each resource's [auth] answers a fixed principal.
fn test_a_principal_limit_counts_per_authenticated_principal() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid, _ := il_start('principal', fn (port int) string {
		return "[?http-service on=http port=${port} name=ilp
  [bind-host '127.0.0.1'] [block true]
  [limit key=principal rate=2 per=60s]
  [resource [get '/alice'] [auth [?fn \$req 'alice']] [response status=200 [body \"a\"]]]
  [resource [get '/alice2'] [auth [?fn \$req [principal id='alice']]] [response status=200 [body \"a2\"]]]
  [resource [get '/bob'] [auth [?fn \$req 'bob']] [response status=200 [body \"b\"]]]
  [resource [get '/anon'] [response status=200 [body \"n\"]]]]
"
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	a1, _, _ := il_get(port, '/alice')
	a2, _, _ := il_get(port, '/alice2')
	a3, ra, _ := il_get(port, '/alice')
	b1, _, _ := il_get(port, '/bob')
	n1, _, _ := il_get(port, '/anon')
	n2, _, _ := il_get(port, '/anon')
	n3, _, _ := il_get(port, '/anon')
	got := [a1, a2, a3, b1, n1, n2, n3]
	assert got == [200, 200, 429, 200, 200, 200, 429], 'rate=2 per principal (alice by text and by id=, bob apart, the unauthenticated by ip): ${got}'
	assert ra.int() >= 1, 'a principal over its limit is told when to retry: `${ra}`'
}

fn test_a_malformed_limit_refuses_the_service() {
	for lim in ['[limit key=bogus rate=1]', '[limit key=ip rate=0]', '[limit key=route rate=1]',
		'[limit key=principal-route rate=1]',
		'[limit key=ip rate=1 per=soon]', '[limit key=ip rate=1 every=1s]'] {
		// [block false]: a limit that were (wrongly) accepted serves and exits,
		// and the assertion below says so instead of the test hanging
		p := il_write('il_bad.cx', il_svc_b(43299, lim, false))
		r := os.execute('${testenv.cx_bin()} --allow-net=127.0.0.1 ${p}')
		assert r.exit_code != 0 && r.output.contains('[limit'), '${lim} must refuse the declaration: ${r.output}'
	}
}
