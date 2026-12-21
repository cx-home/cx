module main

import os
import testenv
import time

// connector_http_policy_test.v — THE DECLARED ATTEMPT POLICY over a real
// socket (connector.md §3.1 step 5, §3.3, §4.6, §6.4, §7.5, §8; TABLE 23:07
// cause 8: c--send's attempt loop honours the policy the deployment and the
// verb declare, and hands the declared transport to the http client the
// attempt uses).
//
// Each case boots its own small vendor mock (python3, an OS-chosen loopback
// port, so no band is shared with any other suite) that COUNTS what reached
// it, drives ONE connector call through `cx`, and asserts both the answer and
// the mock's count — the count is the half a hermetic fixture cannot see: a
// record written twice is visible only on the vendor's side.
//
// Skipped (named) when python3 or curl is absent.

fn pol_cx() string {
	p := os.getenv('CONNECTOR_CX')
	if p != '' {
		return p
	}
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

// CX_CONNECTOR_LIB, when set, is the path of a connector.cx the program
// imports instead of the built-in cx-platform/connector, and CONNECTOR_CX the
// cx it runs under — an unbuilt connector.cx graded by these same assertions,
// as connector_auth_test.v / connector_styles_test.v do. Unset in every lane.
fn pol_program_text() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p == '' {
		return pol_program
	}
	return pol_program.replace("[?lib 'cx-platform/connector' as=connector]", "[?lib '${p}' as=connector]")
}

fn pol_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

// The vendor. Every route counts its requests; GET /stats answers the counts.
const pol_mock = r'
import sys, json, time, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]
FLAGS = sys.argv[2:]
L = threading.Lock()
ST = {}
def bump(k):
    with L:
        ST[k] = ST.get(k, 0) + 1
        return ST[k]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *x): pass
    def out(self, code, body, hdr=None):
        b = body if isinstance(body, bytes) else body.encode()
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(b)))
            for k, v in (hdr or {}).items():
                self.send_header(k, v)
            self.end_headers()
            self.wfile.write(b)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if self.path.startswith("http://"):
            bump("proxied")
        if u.path == "/ping":
            return self.out(200, "{}")
        if u.path == "/stats":
            with L:
                return self.out(200, json.dumps(ST, sort_keys=True))
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        if u.path == "/big":
            bump("big")
            n = int(q["bytes"][0]); pre = b"{\"data\":\""; suf = b"\"}"
            return self.out(200, pre + b"x" * max(0, n - len(pre) - len(suf)) + suf)
        if u.path == "/stall":
            k = bump("stall")
            if k == 1 or q.get("every", ["0"])[0] == "1":
                time.sleep(float(q["secs"][0]))
            return self.out(200, "{\"data\":\"ok\"}")
        if u.path == "/unauth":
            bump("unauth")
            return self.out(401, "{\"error\":\"invalid_token\",\"error_description\":\"the access token expired\"}", {"WWW-Authenticate": "Bearer error=\"invalid_token\""})
        if u.path == "/ua":
            bump("ua")
            with L:
                ST["ua_seen"] = self.headers.get("User-Agent") or ""
            return self.out(200, "{\"data\":\"ok\"}")
        return self.out(404, "{\"error\":\"not found\"}")
    def do_POST(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        n = int(self.headers.get("Content-Length") or 0)
        if n:
            self.rfile.read(n)
        if u.path == "/batch":
            k = bump("batch"); bump("applied")
            if k == 1:
                return self.out(int(q.get("fail", ["500"])[0]), "{\"error\":\"internal\"}")
            return self.out(200, "{\"ok\":true}")
        if u.path == "/oauth/token":
            k = bump("mint")
            code = int(q.get("fail", ["0"])[0])
            if code and (k == 1 or q.get("always", ["0"])[0] == "1"):
                if code in (400, 401):
                    return self.out(code, "{\"error\":\"invalid_client\",\"error_description\":\"unknown client\"}")
                return self.out(code, "{\"error\":\"temporarily_unavailable\"}", {"Retry-After": "0"})
            return self.out(200, "{\"access_token\":\"tok-%d\",\"token_type\":\"Bearer\",\"expires_in\":3600}" % k)
        if u.path == "/act":
            k = bump("act")
            if k == 1:
                return self.out(int(q.get("code", ["429"])[0]), "{\"error\":\"busy\"}", {"Retry-After": "0"})
            bump("applied")
            return self.out(200, "{\"ok\":true}")
        return self.out(404, "{\"error\":\"not found\"}")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

// The connector, written as a client writes one. Modes name the verb; the
// deployment declares [retry max=3] and [timeout per-attempt=1s] (30 s where a
// transport timeout is the bound under test; 300 s for the 64 MiB body, whose
// one read takes far longer than 1 s and is bounded by the body bound itself).
const pol_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]

[?let [= $mode [$nth [$env:argv] 2]]
      [= $base [$nth [$env:argv] 3]]
      [= $arg [?if [> [$count [$env:argv]] 3] [then [$nth [$env:argv] 4]] [else '']]]
      [= $oauth [$str-starts-with $mode 'mint']]
      [= $t0 [$time:monotonic-now]]
      [= $f [feature name=vendor version='1'
              [nouns [noun name=record [field name=id type=text]]]
              [verbs
                [verb name=post-ni effect=act scope=shared consequence=reversible idempotent=false
                      via=api path='/batch' body-slot=payload
                  [summary 'Create a record; no idempotency documented.'] [intent [do :post-ni [fail] [payload]]] [writes record]]
                [verb name=post-i effect=act scope=shared consequence=reversible idempotent=true
                      via=api path='/batch' body-slot=payload
                  [summary 'Upsert a record by id.'] [intent [do :post-i [fail] [payload]]] [writes record]]
                [verb name=post-nd effect=act scope=shared consequence=reversible
                      via=api path='/batch' body-slot=payload
                  [summary 'Create a record; idempotent= not declared.'] [intent [do :post-nd [fail] [payload]]] [writes record]]
                [verb name=act-ni effect=act scope=shared consequence=reversible idempotent=false
                      via=api path='/act' body-slot=payload
                  [summary 'Create; the server refuses before processing.'] [intent [do :act-ni [code] [payload]]] [writes record]]
                [verb name=get-big effect=observe via=api path='/big'
                  [summary 'One large body.'] [intent [do :get-big [bytes]]] [reads record]]
                [verb name=get-stall effect=observe via=api path='/stall'
                  [summary 'A page that stalls.'] [intent [do :get-stall [secs] [every]]] [reads record]]
                [verb name=get-unauth effect=observe via=api path='/unauth'
                  [summary 'A token the vendor invalidated.'] [intent [do :get-unauth]] [reads record]]
                [verb name=get-ua effect=observe via=api path='/ua'
                  [summary 'Echo the user agent.'] [intent [do :get-ua]] [reads record]]]
              [source [gateway name=api kind=http auth=[?if $oauth [then 'provider:vendor-oauth'] [else 'none']]]]]]
      [= $j [$journal:open 'mem://policy/audit' 'tenant-1']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=policy
                [runtime
                  [secrets [provider name=vendor kind=env]]
                  [authz tenant=tenant-1
                    [delegation d-policy [tenant tenant-1] [from [principal policy-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:vendor'] [assurance :t1] [signature s]]]
                  [connectors
                    [auth-provider name=vendor-oauth scheme=client-credentials
                      token-url=[$concat $base [?if [= $mode 'mint401'] [then '/oauth/token?fail=401&always=1'] [else [?if [= $mode 'mint429'] [then '/oauth/token?fail=429'] [else '/oauth/token?fail=503']]]]]]
                    [connector feature=vendor
                      [gateway name=api base-url=$base allow-insecure=true
                        [retry max=3 delay=10ms backoff=constant jitter=none]
                        [timeout per-attempt=[?if [or [= $mode 'stall-t'] [= $mode 'stall-c']] [then '30s']
                                               [else [?if [= $mode 'big'] [then '300s'] [else '1s']]]]]
                        [?if [= $mode 'big-1m'] [then [bounds body-bytes=1048576]] [else ()]]]
                      [?if $oauth
                        [then [tenant name=tenant-1 [credential gateway=api handle='handle:vendor/client-secret' client-id='policy-client']]]
                        [else [tenant name=tenant-1]]]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-1'] [?element 'features' $f] $dep $j]]
      [= $c [?if [or [= $mode 'stall-t'] [or [= $mode 'ua'] [= $mode 'ua-call']]]
               [then [$connector:open $host 'vendor' {tenant: 'tenant-1', transport: {timeout: [$cx:parse '1s'], user-agent: 'policy-test/1.0'}}]]
               [else [?if [= $mode 'proxy']
                 [then [$connector:open $host 'vendor' {tenant: 'tenant-1', transport: {proxy: $base}}]]
                 [else [$connector:open $host 'vendor' {tenant: 'tenant-1'}]]]]]]
      [= $ans [?match $mode
        [case 'post-ni' [$connector:run $c 'vendor/post-ni' [do 'vendor/post-ni' [fail $arg] [payload '{}']]]]
        [case 'post-i' [$connector:run $c 'vendor/post-i' [do 'vendor/post-i' [fail $arg] [payload '{}']]]]
        [case 'post-nd' [$connector:run $c 'vendor/post-nd' [do 'vendor/post-nd' [fail $arg] [payload '{}']]]]
        [case 'act-ni' [$connector:run $c 'vendor/act-ni' [do 'vendor/act-ni' [code $arg] [payload '{}']]]]
        [case 'big' [$connector:run $c 'vendor/get-big' [do 'vendor/get-big' [bytes $arg]]]]
        [case 'big-1m' [$connector:run $c 'vendor/get-big' [do 'vendor/get-big' [bytes $arg]]]]
        [case 'stall' [$connector:run $c 'vendor/get-stall' [do 'vendor/get-stall' [secs '5'] [every $arg]]]]
        [case 'stall-t' [$connector:run $c 'vendor/get-stall' [do 'vendor/get-stall' [secs '5'] [every $arg]]]]
        [case 'ua' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua']]]
        [case 'unauth' [$connector:run $c 'vendor/get-unauth' [do 'vendor/get-unauth']]]
        [case 'mint503' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua']]]
        [case 'mint429' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua']]]
        [case 'mint401' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua']]]
        [case 'ua-call' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua'] {transport: {user-agent: 'per-call/2.0'}}]]
        [case 'proxy' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua']]]
        [case 'proxy-call' [$connector:run $c 'vendor/get-ua' [do 'vendor/get-ua'] {transport: {proxy: $base}}]]
        [case 'stall-c' [$connector:run $c 'vendor/get-stall' [do 'vendor/get-stall' [secs '5'] [every $arg]] {transport: {timeout: [$cx:parse '1s']}}]]
        [else [err code='usage' message=[$concat 'unknown mode ' $mode]]]]]
      [= $q [$audit:query {module: 'connector'}]]
      [= $recs [?to-sequence $q/audit]]
  [$env:write-line [$concat 'answer='
    [$concat [?match $ans
               [case [err @code=$ec]
                 [$concat '[err code=' [$concat [$string $ec]
                   [$concat ' status=' [$concat [$string [?else $ans@status '']]
                     [$concat ' retryable=' [$concat [$string [?else $ans@retryable '']]
                       [$concat ' message=' [$concat [$string [?else $ans@message '']] ']']]]]]]]]]
               [else [$concat '[response status=' [$concat [$string $ans/@status] ']']]]]
      [$concat ' records=' [$concat [$string [$count $recs]]
        [$concat ' record-attempts=' [$concat [$str-join [?to-sequence [?for [in $r $recs] [in $o $r//outbound] [yield [$string [?else $o@attempts '-']]]]] ',']
          [$concat ' ms=' [$string [/ [- [$time:monotonic-now] $t0] 1000000]]]]]]]]]]]
"

struct PolRun {
	answer string // the driver's answer= line
	stats  string // the mock's /stats JSON
	ms     i64    // wall time of the cx call, measured here
}

// pol_drive boots a fresh mock, drives ONE call, reads the mock's counts.
fn pol_drive(mode string, arg string) PolRun {
	dir := os.join_path(os.temp_dir(), 'cx-conn-policy-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mock := os.join_path(dir, 'mock.py')
	prog := os.join_path(dir, 'policy.cx')
	portfile := os.join_path(dir, 'port')
	os.write_file(mock, pol_mock) or { panic(err) }
	os.write_file(prog, pol_program_text()) or { panic(err) }
	res := os.execute('python3 -I ${mock} ${portfile} >${dir}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, 'mock spawn failed: ${res.output}'
	pid := res.output.trim_space().int()
	defer {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
	mut port := ''
	for _ in 0 .. 100 {
		if os.exists(portfile) {
			port = (os.read_file(portfile) or { '' }).trim_space()
			if port != '' {
				break
			}
		}
		time.sleep(50 * time.millisecond)
	}
	assert port != '', 'mock never bound:\n${os.read_file('${dir}/mock.out') or { '' }}'
	base := 'http://127.0.0.1:${port}'
	sw := time.new_stopwatch()
	r := os.execute('CLIENT_SECRET=s ${pol_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random --allow-net=127.0.0.1:${port} ${prog} ${mode} ${base} ${arg} 2>&1')
	ms := sw.elapsed().milliseconds()
	mut answer := ''
	for l in r.output.split_into_lines() {
		if l.starts_with('answer=') {
			answer = l
		}
	}
	assert answer != '', 'no answer line (exit ${r.exit_code}):\n${r.output}'
	st := os.execute('curl -s -m 5 ${base}/stats')
	os.execute('curl -s -m 2 ${base}/quit')
	return PolRun{
		answer: answer
		stats:  st.output.trim_space()
		ms:     ms
	}
}

// ── #69: §7.5 — a verb whose author did not declare idempotent=true is
// re-sent only for the classes the server states it did not process ──────

fn test_act_not_idempotent_500_is_sent_once_and_answers_the_500() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('post-ni', '500')
	// The mock APPLIED the record and then answered 500: re-sending it writes it twice.
	assert r.stats.contains('"batch": 1'), 'idempotent=false re-sent on a 500 (§7.5): ${r.stats} answer=${r.answer}'
	assert r.stats.contains('"applied": 1'), r.stats
	assert r.answer.contains('cx-err:CXER6307'), r.answer
	assert r.answer.contains('status=500'), r.answer
	// §4.4: the call's ONE record counts the attempts the envelope made.
	assert r.answer.contains('records=1 record-attempts=1 '), r.answer
	assert r.answer.contains('retryable=false'), r.answer
	assert !r.answer.contains('[response status=200]'), r.answer
}

fn test_act_idempotent_undeclared_500_is_sent_once() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('post-nd', '500')
	assert r.stats.contains('"batch": 1'), 'an act verb with no idempotent= re-sent on a 500 (§5.4, §7.5): ${r.stats} answer=${r.answer}'
	assert r.answer.contains('status=500'), r.answer
}

fn test_act_not_idempotent_502_is_sent_once() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('post-ni', '502')
	assert r.stats.contains('"batch": 1'), 'idempotent=false re-sent on a 502: ${r.stats} answer=${r.answer}'
	assert r.answer.contains('status=502'), r.answer
}

fn test_act_idempotent_true_500_is_resent_and_succeeds() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('post-i', '500')
	assert r.stats.contains('"batch": 2'), 'idempotent=true must be re-sent on a 500: ${r.stats} answer=${r.answer}'
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.answer.contains('records=1 record-attempts=2 '), r.answer
}

fn test_act_not_idempotent_429_and_503_are_resent() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	for code in ['429', '503'] {
		r := pol_drive('act-ni', code)
		// The server refused BEFORE processing (§7.5): the re-send is safe, and it writes once.
		assert r.stats.contains('"act": 2'), '${code} must be re-sent for idempotent=false: ${r.stats} answer=${r.answer}'
		assert r.stats.contains('"applied": 1'), r.stats
		assert r.answer.contains('[response status=200]'), r.answer
	}
}

// ── #67: §8 — a response body over its bound is a REFUSAL naming the bound
// (CXER6323), answered after ONE attempt: the same request returns the same
// body, so re-sending it only downloads it again ──────────────────────────

fn test_body_one_byte_over_64mib_is_refused_cxer6323_after_one_attempt() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('big', '67108865')
	assert r.stats.contains('"big": 1'), 'a body over the 64 MiB bound was downloaded more than once: ${r.stats} answer=${r.answer}'
	assert r.answer.contains('[err code=cx-err:CXER6323 '), 'a body over the bound must answer CXER6323 (§8), not retry-exhausted: ${r.answer}'
	assert r.answer.contains('retryable=false'), r.answer
	assert r.answer.contains('67108864'), 'the refusal names the bound (§8): ${r.answer}'
	assert r.answer.contains('records=1 record-attempts=1 '), r.answer
}

fn test_body_over_a_tightened_bound_is_refused_after_one_attempt() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('big-1m', '1048577')
	assert r.stats.contains('"big": 1'), 'a body over the deployment bound (1 MiB) was downloaded more than once: ${r.stats} answer=${r.answer}'
	assert r.answer.contains('[err code=cx-err:CXER6323 '), r.answer
	assert r.answer.contains('retryable=false'), r.answer
	assert r.answer.contains('records=1 record-attempts=1 '), r.answer
}

fn test_body_exactly_at_a_tightened_bound_succeeds() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('big-1m', '1048576')
	assert r.answer.contains('[response status=200]'), 'a body AT the bound is inside it: ${r.answer}'
	assert r.stats.contains('"big": 1'), r.stats
}

// ── #77 + #63: §6.4 — the transport map set on open is recorded on the
// handle and overridable key by key per call, and it reaches the http client
// every attempt uses; §3.1 step 5 + §4.6 — [timeout per-attempt=] bounds EACH
// attempt (http's own whole-request deadline, the one that cuts a real-time
// block), and a timed-out attempt is retried by the declared [retry] ─────

fn test_transport_user_agent_set_on_open_reaches_the_request() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('ua', '')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"ua_seen": "policy-test/1.0"'), 'the open transport user-agent never reached the wire (§6.4): ${r.stats}'
}

fn test_transport_user_agent_set_per_call_overrides_the_open_one() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('ua-call', '')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"ua_seen": "per-call/2.0"'), 'the per-call transport user-agent never reached the wire (§6.4): ${r.stats}'
}

fn test_transport_proxy_set_on_open_routes_through_the_proxy() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	// The mock is its own forward proxy: a request it receives in absolute form came through it AS a proxy.
	r := pol_drive('proxy', '')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"proxied": 1'), 'the open transport proxy was not used (§6.4): ${r.stats}'
}

fn test_transport_proxy_set_per_call_routes_through_the_proxy() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	// Opened with no transport; the call's own transport names the proxy (§6.4: a per-call map overrides the open one).
	r := pol_drive('proxy-call', '')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"proxied": 1'), 'the per-call transport proxy was not used (§6.4): ${r.stats}'
}

fn test_per_attempt_timeout_cuts_a_stalled_attempt_and_the_retry_fetches_the_page() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	// [timeout per-attempt=1s] + [retry max=3]: the first attempt stalls 5 s.
	r := pol_drive('stall', '0')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"stall": 2'), 'the stalled attempt was not cut and retried: ${r.stats} answer=${r.answer}'
	assert r.answer.contains('records=1 record-attempts=2 '), r.answer
	assert r.ms < 4000, 'the stalled attempt was waited out (${r.ms} ms), not cut at ~1 s'
}

fn test_per_attempt_timeout_on_every_attempt_answers_the_timeout_after_max_attempts() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('stall', '1')
	assert r.answer.contains('[err '), r.answer
	assert r.stats.contains('"stall": 3'), 'max=3 attempts, each cut at ~1 s: ${r.stats} answer=${r.answer}'
	assert r.ms < 6000, 'three ~1 s attempts, never the 5 s stall: ${r.ms} ms'
}

fn test_transport_timeout_set_on_open_bounds_an_attempt() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	// [timeout per-attempt=30s]; the open transport says timeout: 1s.
	r := pol_drive('stall-t', '0')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"stall": 2'), r.stats
	assert r.ms < 4000, 'the open transport timeout did not bound the attempt: ${r.ms} ms'
}

fn test_transport_timeout_set_per_call_bounds_an_attempt() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('stall-c', '0')
	assert r.answer.contains('[response status=200]'), r.answer
	assert r.stats.contains('"stall": 2'), r.stats
	assert r.ms < 4000, 'the per-call transport timeout did not bound the attempt: ${r.ms} ms'
}

// ── #79: the token MINT goes through the same declared attempt policy —
// a token endpoint's transient answer (503 / 429 with Retry-After) is retried
// within the gateway's [retry]; invalid_client is refused at once ────────

fn test_mint_answered_503_once_is_retried_and_the_call_succeeds() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	for mode in ['mint503', 'mint429'] {
		r := pol_drive(mode, '')
		assert r.answer.contains('[response status=200]'), '${mode}: a transient token-endpoint answer ended the call: ${r.answer} ${r.stats}'
		assert r.stats.contains('"mint": 2'), '${mode}: the mint was not retried: ${r.stats}'
		assert r.stats.contains('"ua": 1'), r.stats
	}
}

fn test_mint_answered_invalid_client_is_refused_at_once() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('mint401', '')
	assert r.answer.contains('[err code=cx-err:CXER6313 '), r.answer
	assert r.stats.contains('"mint": 1'), 'invalid_client must not be re-minted: ${r.stats}'
	assert !r.stats.contains('"ua"'), r.stats
}

// ── #64 (its code half): a remote refusal is named for what it is — a 401
// is not a spent budget (§4.7 row 8: an operator reading the record is sent
// to the cause) ──────────────────────────────────────────────────────────

fn test_a_401_is_named_by_its_status_never_as_a_spent_budget() {
	if !pol_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := pol_drive('unauth', '')
	assert r.answer.contains('status=401'), r.answer
	assert r.answer.contains('retryable=false'), r.answer
	assert r.answer.contains('401'), r.answer
	assert !r.answer.contains('BUDGET_EXHAUSTED'), 'a 401 answered as a spent budget (#64): ${r.answer}'
	assert r.stats.contains('"unauth": 1'), r.stats
}
