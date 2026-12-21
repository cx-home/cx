module main

import net
import os
import testenv
import time

// xap_serve_limits_test.v — cx-platform-xap#22 slice 3: `[$xap:serve … {limits:
// …}]` takes the token buckets [?http-service]'s `[limit …]` children declare
// (http.md §14.4; xap.md §3.1). Over a limit the bridge answers 429 with
// Retry-After. The address keys are the listener's; the principal keys are the
// bridge's own check once it knows the request's principal — a request that
// proved no one counts against its peer's address.

// xl_listener_is: the listener on `port` is `pid`'s (lsof, else ss), so a
// neighbour's server is never adopted.
fn xl_listener_is(pid string, port int) bool {
	if os.execute('command -v lsof').exit_code == 0 {
		return os.execute('lsof -nP -a -p ${pid} -iTCP:${port} -sTCP:LISTEN -t').exit_code == 0
	}
	if os.execute('command -v ss').exit_code == 0 {
		return os.execute('ss -ltnpH "sport = :${port}"').output.contains('pid=${pid},')
	}
	return true
}

// xl_start serves the guestbook runtime with `limits` on a salted port of
// 28000-28099 and answers (port, pid).
fn xl_start(tag string, limits string) (int, string) {
	return xl_start_prog(tag, fn [limits] (port int) string {
		return "[?lib 'cx-platform/xap' as=xap]\n" +
			'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
			'[?let [= \$rt [\$xap:run {tenant: "demo" components: (g)}]]\n' +
			'  [\$xap:serve "http://127.0.0.1:${port}" {runtime: \$rt limits: ${limits}}]]\n'
	})
}

// xl_free_port answers a loopback port the OS has just handed out (bound to
// port 0 and closed), with its two neighbours probed free for the three-node
// fixtures; else a salted port of 28000-28099 as before.
fn xl_free_port() int {
	for _ in 0 .. 20 {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { break }
		a := l.addr() or {
			l.close() or {}
			break
		}
		l.close() or {}
		p := a.port() or { break }
		if p > 0 && p < 65000 && xl_port_free(int(p) + 1) && xl_port_free(int(p) + 2) {
			return int(p)
		}
	}
	return 28000 + int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100)
}

fn xl_port_free(p int) bool {
	mut l := net.listen_tcp(.ip, '127.0.0.1:${p}') or { return false }
	l.close() or {}
	return true
}

// xl_no_hold: nothing is held between the port pick and the start.
fn xl_no_hold(attempt int, port int) {}

// xl_start_prog runs the program `src(port)` writes and answers (port, pid)
// once it listens on `port`.
fn xl_start_prog(tag string, src fn (int) string) (int, string) {
	return xl_start_ports(tag, 0, xl_no_hold, src)
}

// xl_start_ports is xl_start_prog for a program that also serves port+1 ..
// port+extra (the three-node fixtures). `hold(attempt, port)` runs after the
// port is picked and before the program starts — a case's way to take a port
// in that window, as another process did on TRAIN 549 (cx-platform-xap#42).
fn xl_start_ports(tag string, extra int, hold fn (int, int), src fn (int) string) (int, string) {
	for attempt in 0 .. 6 {
		// FLAKE-1: a port the OS reports free (the three-node fixtures add +1/+2;
		// a bind race still retries below)
		port := xl_free_port()
		hold(attempt, port)
		prog := os.join_path(os.temp_dir(), 'xl_${tag}_${os.getpid()}.cx')
		os.write_file(prog, src(port)) or { panic(err) }
		log := os.join_path(os.temp_dir(), 'xl_${tag}_${os.getpid()}.log')
		pid := os.execute('${testenv.cx_bin()} --allow-net --allow-read --allow-write ${prog} >${log} 2>&1 & echo \$!').output.trim_space()
		deadline := time.now().add(testenv.readiness_budget_ms() * time.millisecond)
		mut taken := 0
		for time.now() < deadline {
			if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
				break
			}
			if xl_listener_is(pid, port) {
				// cx-platform-xap#42: the extra (non-blocking) listeners bind before
				// the blocking one on `port`, and a failed one leaves the program
				// running with nothing logged — so each extra port must be this
				// program's own listener too, else it is another process's and the
				// fixture starts again on new ports.
				taken = xl_first_not_owned(pid, port, extra)
				if taken == 0 {
					testenv.reap_with_parent(pid)
					return port, pid
				}
				break
			}
			time.sleep(50 * time.millisecond)
		}
		os.execute('kill ${pid} 2>/dev/null')
		if taken != 0 {
			eprintln('xap limits fixture: port ${taken} is not the served program\'s listener (attempt ${attempt}) — new ports')
			continue
		}
		if !(os.read_file(log) or { '' }).contains('socket error: 48') {
			assert false, 'xap limits fixture server failed to start: ${os.read_file(log) or { '' }}'
		}
	}
	assert false, 'xap limits fixture found no free port'
	return 0, ''
}

// xl_first_not_owned answers the first of port+1 .. port+extra that is not
// `pid`'s listener within a short grace, or 0 when every one is.
fn xl_first_not_owned(pid string, port int, extra int) int {
	for k in 1 .. extra + 1 {
		mut owned := false
		for _ in 0 .. 20 {
			if xl_listener_is(pid, port + k) {
				owned = true
				break
			}
			time.sleep(50 * time.millisecond)
		}
		if !owned {
			return port + k
		}
	}
	return 0
}

// xl_get answers (status, Retry-After or '') for one GET.
fn xl_get(port int, path string) (int, string) {
	r := os.execute('curl -s -i --max-time 20 http://127.0.0.1:${port}${path}')
	head := r.output.all_before('\r\n\r\n')
	lines := head.split('\r\n')
	status := if lines.len > 0 { lines[0].all_after(' ').all_before(' ').int() } else { 0 }
	mut retry := ''
	for l in lines {
		if l.to_lower().starts_with('retry-after:') {
			retry = l.all_after(':').trim_space()
		}
	}
	return status, retry
}

fn test_an_ip_limit_on_the_bridge_answers_429() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid := xl_start('ip', '[limit key=ip rate=2 per=60s]')
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut got := []int{}
	mut retry := ''
	for _ in 0 .. 3 {
		st, ra := xl_get(port, '/surface')
		got << st
		if st == 429 {
			retry = ra
		}
	}
	assert got == [200, 200, 429], 'rate=2 per=60s from one address on [\$xap:serve]: ${got}'
	assert retry.int() >= 1, 'Retry-After names the seconds until a token: `${retry}`'
}

// key=principal is never checked by the listener (it waits for the principal);
// a 429 here is the bridge's own check, counting the anonymous requests
// against their address.
fn test_a_principal_limit_on_the_bridge_counts_the_anonymous_by_address() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid := xl_start('principal', "([limit key=principal rate=2 per=60s], [limit key=route route='/never' rate=1 per=60s])")
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	a, _ := xl_get(port, '/surface')
	b, _ := xl_get(port, '/g')
	c, ra := xl_get(port, '/surface')
	assert [a, b, c] == [200, 200, 429], 'rate=2 per principal, the anonymous by address, across routes: ${[a, b, c]}'
	assert ra.int() >= 1, 'Retry-After: `${ra}`'
}

// cx-platform-xap#22 slice 5 (xap.md §3.1, distribution spec §6.3.1): a hosted
// XAP declares its limits as DATA, `[runtime [limits [limit …]]]`, and the
// host's listener enforces them as serve's does.
fn test_a_hosted_xap_enforces_its_documents_limits() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	port, pid := xl_start_prog('host', fn (port int) string {
		return "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
			'[?let [= \$s [\$store:open "mem://xl-host-limits"]]\n' +
			'  [\$xap:host [xap name=lim [runtime [limits [limit key=ip rate=2 per=60s]]]] {url: "http://127.0.0.1:${port}" store: \$s}]]\n'
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	mut got := []int{}
	for _ in 0 .. 3 {
		st, _ := xl_get(port, '/surface')
		got << st
	}
	assert got[0] != 429 && got[1] != 429 && got[2] == 429, 'rate=2 per=60s from one address on [\$xap:host]: ${got}'
}

// The limits have one hosted spelling: an empty block, or `limits:` in the host's
// opts, refuses the boot before anything binds.
fn test_hosted_limits_refuse_an_empty_block_and_the_opts_spelling() {
	for tag, pair in {
		'empty': ['[xap name=lim [runtime [limits]]]', '', 'declares no [limit']
		'opts':  ['[xap name=lim]', ' limits: [limit key=ip rate=2]', 'E_XAP_HOST_BINDING_MISPLACED']
		// cx-platform-xap#27: the hosted share needs the deployment's journal
		'share': ['[xap name=lim [runtime [limits share=1s [limit key=ip rate=2]]]]', '', 'needs a [runtime [journal']
	} {
		prog := os.join_path(os.temp_dir(), 'xl_refuse_${tag}_${os.getpid()}.cx')
		os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n[?lib 'cx-platform/store' as=store]\n" +
			'[?let [= \$s [\$store:open "mem://xl-host-refuse"]]\n' +
			'  [\$xap:host ${pair[0]} {url: "http://127.0.0.1:1" store: \$s${pair[1]}}]]\n') or {
			panic(err)
		}
		r := os.execute('${testenv.cx_bin()} --allow-read ${prog}')
		assert r.output.contains(pair[2]), '${tag}: ${r.output}'
	}
}

// cx-platform-xap#22 slice 6 (xap.md §3.1, `limits-share`): three nodes of one
// deployment (one tenant, one journal stream) share a route bucket of 6 — the
// requests spread over the three listeners with a pause longer than the sync
// interval between nodes, so the declared tolerance is zero here: 6 admitted in
// all, then 429 on every node. Unshared, each node would admit its own 6.
fn test_three_nodes_share_one_route_bucket() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	jdir := os.join_path(os.temp_dir(), 'xl_share_${os.getpid()}')
	os.mkdir_all(jdir) or {}
	defer {
		os.rmdir_all(jdir) or {}
	}
	port, pid := xl_start_ports('share', 2, xl_no_hold, xl_share_src(jdir))
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	xl_assert_one_bucket(port)
}

// xl_share_src: three [$xap:serve] nodes sharing one route bucket through the
// journal under `jdir` — two non-blocking on port+1, port+2, the blocking last
// one on port.
fn xl_share_src(jdir string) fn (int) string {
	lim := "[limit key=route route='/surface' rate=1 per=60s burst=6]"
	return fn [jdir, lim] (p int) string {
		mut s := "[?lib 'cx-platform/xap' as=xap]\n" +
			'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
			'[?let [= \$j {url: "file://${jdir}/journal" stream: "acts"}]\n'
		for n in ['a', 'b', 'c'] {
			s += '      [= \$${n} [\$xap:run {tenant: "demo" components: (g) journal: \$j}]]\n'
		}
		s += "  ([\$xap:serve 'http://127.0.0.1:${p + 1}' {runtime: \$a block: false session: {store: 'mem://xl-share-sess' login: '/auth/login'} limits: ${lim} limits-share: {sync: 100ms}}],\n" +
			"   [\$xap:serve 'http://127.0.0.1:${p + 2}' {runtime: \$b block: false session: {store: 'mem://xl-share-sess' login: '/auth/login'} limits: ${lim} limits-share: {sync: 100ms}}],\n" +
			"   [\$xap:serve 'http://127.0.0.1:${p}' {runtime: \$c block: true session: {store: 'mem://xl-share-sess' login: '/auth/login'} limits: ${lim} limits-share: {sync: 100ms}}])]\n"
		return s
	}
}

// xl_assert_one_bucket: three GETs on each node (port+1, port+2, then port)
// spend one bucket of 6.
fn xl_assert_one_bucket(port int) {
	ports := [port + 1, port + 2, port]
	mut got := []int{}
	for i, p in ports {
		if i > 0 {
			time.sleep(600 * time.millisecond)
		}
		for _ in 0 .. 3 {
			st, _ := xl_get(p, '/surface')
			got << st
		}
	}
	assert got == [200, 200, 200, 200, 200, 200, 429, 429, 429], 'one bucket of 6 across three nodes: ${got}'
}

// xl_hold_port starts ANOTHER cx process listening on `p` (an http-service with
// no /surface, so a GET there answers 404, TRAIN 549's reading) and records its
// pid and port under `dir` (held.pid, held.port).
fn xl_hold_port(dir string, p int) {
	prog := os.join_path(dir, 'holder.cx')
	os.write_file(prog, "[?http-service on=http port=${p} name=holder [bind-host '127.0.0.1'] [block true]\n" +
		"  [resource [get '/other'] [response status=200 [body \"other\"]]]]\n") or { panic(err) }
	hpid := os.execute('${testenv.cx_bin()} --allow-net --allow-read ${prog} >${dir}/holder.log 2>&1 & echo \$!').output.trim_space()
	os.write_file(os.join_path(dir, 'held.pid'), hpid) or {}
	os.write_file(os.join_path(dir, 'held.port'), '${p}') or {}
	deadline := time.now().add(testenv.readiness_budget_ms() * time.millisecond)
	for time.now() < deadline {
		if xl_listener_is(hpid, p) {
			testenv.reap_with_parent(hpid)
			return
		}
		time.sleep(50 * time.millisecond)
	}
	assert false, 'the holder never listened on ${p}: ${os.read_file('${dir}/holder.log') or { '' }}'
}

// cx-platform-xap#42: another process takes port+1 after the probe and before
// the served program binds it. The non-blocking node's bind fails, the program
// runs on, and the fixture must not hand back a port set it does not own — it
// starts again on new ports (TRAIN 549 read the holder's 404s instead).
fn test_three_nodes_step_around_a_taken_extra_port() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	jdir := os.join_path(os.temp_dir(), 'xl_held_${os.getpid()}')
	os.rmdir_all(jdir) or {}
	os.mkdir_all(jdir) or {}
	defer {
		hp := os.read_file(os.join_path(jdir, 'held.pid')) or { '' }
		if hp != '' {
			os.execute('kill ${hp} 2>/dev/null')
		}
		os.rmdir_all(jdir) or {}
	}
	port, pid := xl_start_ports('held', 2, fn [jdir] (attempt int, p int) {
		if attempt == 0 {
			xl_hold_port(jdir, p + 1)
		}
	}, xl_share_src(jdir))
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	held := (os.read_file(os.join_path(jdir, 'held.port')) or { '0' }).int()
	assert held > 0, 'the hold ran'
	for p in [port + 1, port + 2, port] {
		assert xl_listener_is(pid, p), 'port ${p} is not the served program\'s listener (held ${held}, ports ${port}..${port + 2})'
	}
	xl_assert_one_bucket(port)
}

// limits-share: needs limits: and a journal-bound runtime — refused before anything binds.
fn test_limits_share_refuses_without_limits_or_a_journal() {
	for tag, pair in {
		'nolimits':  ['journal: {url: "mem://xl-share-refuse" stream: "acts"}', '', 'there is no limits: to share']
		'nojournal': ['', " limits: [limit key=ip rate=2]", 'needs a journal-bound runtime']
		'badsync':   ['journal: {url: "mem://xl-share-refuse2" stream: "acts"}', " limits: [limit key=ip rate=2]", 'sync: is 50ms..60s']
	} {
		sync := if tag == 'badsync' { '10ms' } else { '1s' }
		prog := os.join_path(os.temp_dir(), 'xl_share_refuse_${tag}_${os.getpid()}.cx')
		os.write_file(prog, "[?lib 'cx-platform/xap' as=xap]\n" +
			'[\$xap:component g {bind: "/g" view: [?fn (\$s) [panel [text "hi"]]]}]\n' +
			'[?let [= \$rt [\$xap:run {tenant: "demo" components: (g) ${pair[0]}}]]\n' +
			"  [\$xap:serve 'http://127.0.0.1:1' {runtime: \$rt block: false session: {store: 'mem://xl-share-sess' login: '/auth/login'}${pair[1]} limits-share: {sync: ${sync}}}]]\n") or {
			panic(err)
		}
		r := os.execute('${testenv.cx_bin()} --allow-read ${prog}')
		assert r.output.contains(pair[2]), '${tag}: ${r.output}'
	}
}

// cx-platform-xap#27 (http.md §14.4): a [?http-service]'s own refusal journal.
// `[limits-journal url= stream=]` records each bucket's refusal EPISODE on
// `<stream>.limits`, authority `http:limits` — 50 refusals are 2 records (the
// first refusal, and the clearing with refused=50 once the bucket admits again
// or refills idle), never one per request.
fn test_an_http_service_journals_its_refusal_episodes() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	jdir := os.join_path(os.temp_dir(), 'xl_hsj_${os.getpid()}')
	os.rmdir_all(jdir) or {}
	os.mkdir_all(jdir) or {}
	defer {
		os.rmdir_all(jdir) or {}
	}
	port, pid := xl_start_prog('hsj', fn [jdir] (p int) string {
		return '[?http-service on=http port=${p} name=api\n' +
			"  [bind-host '127.0.0.1'] [block true]\n" +
			"  [limit key=route route='/x' rate=2 per=4s burst=2]\n" +
			"  [limits-journal url='file://${jdir}/j' stream='api']\n" +
			"  [resource [get '/x'] [response status=200 [body \"ok\"]]]]\n"
	})
	// FLAKE-1 (the loop's 1f8b54212 red at load 30-40): 52 curl processes one
	// after another outlasted a refill of the old rate=1 per=1s bucket, so it
	// admitted mid-burst. The burst is now ONE curl on one keep-alive
	// connection (52 requests in well under a second on a loaded box), and the
	// next token comes 2 s after the first take (rate=2 per=4s): the burst is
	// bounded far below the refill interval, so the bucket of 2 cannot refill
	// inside it. The elapsed time is in the message should that bound ever fail.
	t0 := time.now()
	r := os.execute('curl -s --max-time 20 -w "\\nCODE=%{http_code}\\n" "http://127.0.0.1:${port}/x?n=[1-52]"')
	burst := time.since(t0)
	mut got := []int{}
	for line in r.output.split_into_lines() {
		if line.starts_with('CODE=') {
			got << line.all_after('CODE=').int()
		}
	}
	assert got.len == 52 && got[..2] == [200, 200] && got[2..].all(it == 429), 'a bucket of 2, then 50 refusals (burst ${burst.milliseconds()} ms, bound 2000 ms): ${got}'
	// the bucket refills idle in 4 s; the drain (once a second) closes the
	// episode and publishes both records
	time.sleep(5500 * time.millisecond)
	os.execute('kill ${pid} 2>/dev/null')
	time.sleep(300 * time.millisecond)
	rd := os.join_path(os.temp_dir(), 'xl_hsj_rd_${os.getpid()}.cx')
	os.write_file(rd, "[?lib 'cx-platform/journal']\n" +
		'[?let [= \$j [\$journal:open "file://${jdir}/j" "api"]]\n' +
		'  [wrap [?splice [\$journal:since \$j 0 "api.limits" {}]]]]\n') or { panic(err) }
	out := os.execute('${testenv.cx_bin()} --allow-read --allow-write ${rd}').output
	assert out.count('[limit-refused ') == 1, 'one record at the first refusal: ${out}'
	assert out.count('[limit-cleared ') == 1, 'one record when the episode ends: ${out}'
	assert out.contains("refused='50'") || out.contains('refused=50'), 'the clearing record counts the episode: ${out}'
	assert out.contains('authority=http:limits'), 'the records are the service limits authority: ${out}'
}

// cx-platform-xap#27 (http.md §14.4): three [?http-service] nodes of one
// deployment (one journal, one stream, one tenant) share a route bucket of 6
// with `share=` — the requests spread over the three listeners with a pause
// longer than the share period between nodes, so the tolerance is zero here:
// 6 admitted in all, then 429 on every node. Unshared, each admits its own 6.
fn test_three_http_service_nodes_share_one_route_bucket() {
	if os.execute('which curl').exit_code != 0 {
		testenv.skip_lane('curl not available')
		return
	}
	jdir := os.join_path(os.temp_dir(), 'xl_hss_${os.getpid()}')
	os.rmdir_all(jdir) or {}
	os.mkdir_all(jdir) or {}
	defer {
		os.rmdir_all(jdir) or {}
	}
	port, pid := xl_start_ports('hss', 2, xl_no_hold, fn [jdir] (p int) string {
		mut s := ''
		for i, n in ['a', 'b', 'c'] {
			pp := if i == 2 { p } else { p + i + 1 }
			blk := if i == 2 { 'true' } else { 'false' }
			s += '[?http-service on=http port=${pp} name=api-${n}\n' +
				"  [bind-host '127.0.0.1'] [block ${blk}]\n" +
				"  [limit key=route route='/surface' rate=1 per=60s burst=6]\n" +
				"  [limits-journal url='file://${jdir}/j' stream='api' tenant='api' share=100ms]\n" +
				"  [resource [get '/surface'] [response status=200 [body \"ok\"]]]]\n"
		}
		return s
	})
	defer {
		os.execute('kill ${pid} 2>/dev/null')
	}
	ports := [port + 1, port + 2, port]
	mut got := []int{}
	for i, p in ports {
		if i > 0 {
			time.sleep(600 * time.millisecond)
		}
		for _ in 0 .. 3 {
			st, _ := xl_get(p, '/surface')
			got << st
		}
	}
	assert got == [200, 200, 200, 200, 200, 200, 429, 429, 429], 'one bucket of 6 across three nodes: ${got}'
}

// [limits-journal] journals the [limit] buckets: refused without one, without
// url=, with an unknown attribute or a share= outside 50ms..60s (CXER0001,
// before the socket binds).
fn test_an_http_service_limits_journal_refuses_a_malformed_binding() {
	for tag, pair in {
		'nolimit': ["[limits-journal url='file:///tmp/x' stream='api']", 'declares no [limit]']
		'nourl':   ["[limit key=ip rate=2] [limits-journal stream='api']", 'needs url=']
		'unknown': ["[limit key=ip rate=2] [limits-journal url='file:///tmp/x' every=1s]", 'takes url=, stream=, tenant= and share=']
		'badshare': ["[limit key=ip rate=2] [limits-journal url='file:///tmp/x' share=10ms]", 'share= is 50ms..60s']
	} {
		prog := os.join_path(os.temp_dir(), 'xl_hsj_refuse_${tag}_${os.getpid()}.cx')
		os.write_file(prog, '[?http-service on=http port=1 name=api [bind-host \'127.0.0.1\'] ${pair[0]}\n' +
			"  [resource [get '/x'] [response status=200 [body \"ok\"]]]]\n") or { panic(err) }
		r := os.execute('${testenv.cx_bin()} --allow-net --allow-read --allow-write ${prog}')
		assert r.output.contains('CXER0001') && r.output.contains(pair[1]), '${tag}: ${r.output}'
	}
}
