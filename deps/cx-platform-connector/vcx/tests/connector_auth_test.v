module main

import os
import testenv
import time

// connector_auth_test.v — RULED: SPEC-1 (2), over a real socket
// (https://github.com/cx-home/cx-platform-connector/issues/64,
// https://github.com/cx-home/cx-platform-connector/issues/72; the DESIGN:
// https://github.com/cx-home/cx-platform-connector/issues/64#issuecomment-7506162489).
//
//   (a) For every minting scheme, a 401 whose WWW-Authenticate names
//       error=invalid_token drops the cached token, mints ONCE and sends that
//       attempt again ONCE — not charged to [retry]. The vendor invalidates
//       the token at page 13 of 60: the walk reads 60 pages with 2 mints.
//   (b) A second 401 refuses CXER6313 naming the status — never an err that
//       reads as a spent budget (#64: E_CONNECTOR_BUDGET_EXHAUSTED today).
//   (c) auth=refresh-token mints through oidc:refresh from a bound refresh
//       token; the vendor rotates it on every mint (an old one is
//       invalid_grant), and the walk crosses several token lifetimes.
//   (d) A kill between the rotation and the use: the new refresh token is
//       written back to the deployment's secret binding BEFORE the new access
//       token is used, so a new process mints with the stored token.
//   (e) connector:token {force: true} mints now (a cached token is not
//       returned).
//
// The vendor is a python3 mock on an OS-chosen loopback port: a token
// endpoint (client_credentials and refresh_token grants) and one paged list.
// Tokens live 3600 s under [token skew=60s] where a row tests a mint count, not
// expiry ((a), (b), (e), (f)): their counts hold at any walk speed
// (https://github.com/cx-home/cx-platform-connector/issues/93). (c) and (d)
// cross token lifetimes on a shortened clock: expires_in=63 under the skew, so
// each token is held three seconds; 12 pages at 0.75 s give >= 9 s of walk
// (>= 3 refresh grants) and §8's five mints a minute are met only by a walk
// over 15 s, six seconds of slack past the pages' own sleep.
//
// CX_CONNECTOR_LIB / CONNECTOR_CX run it by path against an unbuilt
// connector.cx (unset in every lane). Skipped (named) without python3 / curl.

fn auth_cx() string {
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

fn auth_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

fn auth_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

// argv: portfile, pages, page-sleep (s), invalidate-at (0 = never),
// invalid-twice (0|1), stall-after-rotation (0|1: the first page after the
// 2nd refresh-token rotation stalls 20 s, and /stats says stalled=1),
// expires_in (s) of every token it mints.
// /stats: token (mint calls), cc / rt (by grant), bad_rt (an old or unknown
// refresh token presented), rows (page calls), unauth (a page whose bearer is
// not live), invalidated, stalled, rt_now.
const auth_mock = r'
import sys, json, time, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; PAGES = int(sys.argv[2]); SLEEP = float(sys.argv[3])
INV_AT = int(sys.argv[4]); INV_TWICE = sys.argv[5] == "1"; STALL = sys.argv[6] == "1"
EXP = int(sys.argv[7])
L = threading.Lock()
ST = {"token": 0, "cc": 0, "rt": 0, "bad_rt": 0, "rows": 0, "unauth": 0, "invalidated": 0, "stalled": 0, "rt_now": "rt-0"}
LIVE = set()
INV_LEFT = [2 if INV_TWICE else 1]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *x): pass
    def out(self, code, body, hdr=None):
        b = body.encode()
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
    def do_POST(self):
        u = urlparse(self.path)
        n = int(self.headers.get("Content-Length") or 0)
        form = parse_qs(self.rfile.read(n).decode()) if n else {}
        if u.path != "/oauth/token":
            return self.out(404, "{\"error\":\"not found\"}")
        g = form.get("grant_type", [""])[0]
        with L:
            ST["token"] += 1; k = ST["token"]
            if g == "refresh_token":
                ST["rt"] += 1
                if form.get("refresh_token", [""])[0] != ST["rt_now"]:
                    ST["bad_rt"] += 1
                    return self.out(400, "{\"error\":\"invalid_grant\",\"error_description\":\"refresh token is not current\"}")
                ST["rt_now"] = "rt-%d" % k
                tok = "tok-%d" % k; LIVE.add(tok)
                return self.out(200, json.dumps({"access_token": tok, "token_type": "Bearer", "expires_in": EXP, "refresh_token": ST["rt_now"]}))
            ST["cc"] += 1
            tok = "tok-%d" % k; LIVE.add(tok)
            return self.out(200, json.dumps({"access_token": tok, "token_type": "Bearer", "expires_in": EXP}))
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/stats":
            with L:
                return self.out(200, json.dumps(ST, sort_keys=True))
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        if u.path == "/rows":
            a = self.headers.get("Authorization") or ""
            with L:
                ST["rows"] += 1; r = ST["rows"]
                if INV_AT and r >= INV_AT and INV_LEFT[0] > 0:
                    INV_LEFT[0] -= 1
                    LIVE.clear(); ST["invalidated"] += 1
                    return self.out(401, "{\"error\":\"invalid_token\"}", {"WWW-Authenticate": "Bearer error=\"invalid_token\", error_description=\"the access token was revoked\""})
                ok = a.startswith("Bearer ") and a[7:] in LIVE
                stall = STALL and ST["rt"] >= 2 and ST["stalled"] == 0
                if stall:
                    ST["stalled"] = 1
            if not ok:
                with L:
                    ST["unauth"] += 1
                return self.out(401, "{\"error\":\"invalid_token\"}", {"WWW-Authenticate": "Bearer error=\"invalid_token\""})
            if stall:
                time.sleep(20)
            time.sleep(SLEEP)
            page = int(q.get("page", ["1"])[0])
            items = [{"id": "r%d" % page}] if page <= PAGES else []
            return self.out(200, json.dumps({"items": items}))
        return self.out(404, "{\"error\":\"not found\"}")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

// The connector. argv: mode (cc-walk | rt-walk | force | rt-seal), the state
// directory (the sealed secret store of the refresh-token arms).
// client-credentials reads its secret from a kind=env provider; refresh-token
// reads (and writes back) its token in a kind=sealed provider under the
// state directory, master key from CX_AUTH_TEST_KEY.
const auth_program = r"
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib 'cx-platform/secrets']
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env']
[?let [= $mode [$nth [$env:argv] 2]]
      [= $dir [$nth [$env:argv] 3]]
      [= $rt [?if [or [= $mode 'rt-walk'] [= $mode 'rt-seal']] [then true] [else false]]]
      [= $spath [$concat $dir '/vend.sealed']]
      [= $scheme [?if $rt [then 'refresh-token'] [else 'client-credentials']]]
      [= $handle [?if $rt [then 'handle:vend/refresh'] [else 'handle:os/home']]]
      [= $over [?if $rt [then 'handle:vend'] [else 'handle:os']]]
      [= $f [feature name=vendor version='1'
              [nouns [noun name=row [field name=id type=text]]]
              [verbs [verb name=list-rows effect=observe via=api path='/rows'
                       [summary 'Read the rows, one a page.']
                       [intent [do :list-rows]] [reads row]
                       [paginate style=page max-pages=100 param=page start=1 size-param=per-page size=1]]]
              [source [gateway name=api kind=http auth=provider:vendor-oauth rung=snapshot-diff doc='rows']]]]
      [= $j [$journal:open 'mem://auth64/audit' 'tenant-1']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=auth
                [runtime
                  [?if $rt
                    [then [secrets [provider name=vend kind=sealed path=$spath key-from='env:CX_AUTH_TEST_KEY']]]
                    [else [secrets [provider name=os kind=env]]]]
                  [authz tenant=auth
                    [delegation d-auth [tenant auth] [from [principal auth-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over $over] [assurance :t1] [signature s]]]
                  [connectors
                    [auth-provider name=vendor-oauth scheme=$scheme
                      token-url='http://127.0.0.1:@PORT@/oauth/token' doc='the vendor grant']
                    [connector feature=vendor
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true
                        [retry max=1 delay=10ms backoff=constant jitter=none]
                        [token skew=60s]]
                      [tenant name=tenant-1
                        [credential gateway=api handle=$handle client-id='vendor-client']]]]]]]
  [?if [= $mode 'rt-seal']
    [then [$env:write-line [$concat 'SEALED ' [$string [$secrets:put [$secrets:open $dep] 'handle:vend/refresh' 'rt-0']]]]]
    [else [?let [= $host [?element 'host' [?attr 'tenant' 'tenant-1'] [?element 'features' $f] $dep $j]]
                [= $c [$connector:open $host 'vendor' {tenant: 'tenant-1'}]]
      [?if [= $mode 'force']
        [then [?let [= $t1 [$connector:token $c 'api' {}]]
                    [= $t2 [$connector:token $c 'api' {}]]
                    [= $t3 [$connector:token $c 'api' {force: true}]]
                    [= $tag [?fn ($t) [?match $t [case [err @code=$ec] [$concat 'err:' [$string $ec]]] [else 'tokens']]]]
                [$env:write-line [$concat 'FORCE ' [$concat [$tag $t1] [$concat ' ' [$concat [$tag $t2] [$concat ' ' [$tag $t3]]]]]]]]]
        [else [?let [= $w [$connector:walk-each $c 'vendor/list-rows' [do 'vendor/list-rows']
                            [?fn ($page) [$env:write-line 'FN']]]]
          [$env:write-line [?match $w
            [case [err @code=$ec] [$concat 'WALK err code=' [$concat [$string $ec]
                                    [$concat ' status=' [$concat [$string [?else $w@status '']]
                                      [$concat ' message=' [$string [?else $w@message '']]]]]]]]
            [else [?str 'WALK {[$name $w]} pages={$w@pages} rows={$w@rows}']]]]]]]]]]]
"

const auth_key = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'

struct AuthMock {
	pid  int
	port string
	dir  string
}

fn auth_mock_up(dir string, pages int, sleep string, inv_at int, inv_twice bool, stall bool, expires int) AuthMock {
	mock := os.join_path(dir, 'mock.py')
	portfile := os.join_path(dir, 'port')
	os.write_file(mock, auth_mock) or { panic(err) }
	tw := if inv_twice { '1' } else { '0' }
	sl := if stall { '1' } else { '0' }
	res := os.execute('python3 -I ${mock} ${portfile} ${pages} ${sleep} ${inv_at} ${tw} ${sl} ${expires} >${dir}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, 'mock spawn failed: ${res.output}'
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
	prog := os.join_path(dir, 'auth.cx')
	os.write_file(prog, auth_program.replace('@LIB@', auth_lib()).replace('@PORT@', port)) or {
		panic(err)
	}
	return AuthMock{
		pid:  res.output.trim_space().int()
		port: port
		dir:  dir
	}
}

fn (m AuthMock) cmd(mode string) string {
	return 'env CX_AUTH_TEST_KEY=${auth_key} ${auth_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random --allow-net=127.0.0.1:${m.port} ${m.dir}/auth.cx ${mode} ${m.dir}'
}

fn (m AuthMock) run(mode string) string {
	return os.execute('${m.cmd(mode)} 2>&1').output
}

fn (m AuthMock) stats() string {
	return os.execute('curl -s -m 5 http://127.0.0.1:${m.port}/stats').output.trim_space()
}

fn (m AuthMock) down() {
	os.execute('curl -s -m 2 http://127.0.0.1:${m.port}/quit')
	os.execute('kill -9 ${m.pid} 2>/dev/null')
}

fn auth_line(out string, prefix string) string {
	for l in out.split_into_lines() {
		if l.starts_with(prefix) {
			return l
		}
	}
	return ''
}

fn auth_dir(tag string) string {
	d := os.join_path(os.temp_dir(), 'cx-conn-auth-${tag}-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(d) or { panic(err) }
	return d
}

// (a) client-credentials: the token is revoked at page 13 of 60 — one mint,
// one re-send, the walk reads all 60 pages with 2 mints in all.
fn test_64_a_401_invalid_token_mid_walk_mints_once_and_re_sends_once() {
	if !auth_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	dir := auth_dir('a')
	defer {
		os.rmdir_all(dir) or {}
	}
	m := auth_mock_up(dir, 60, '0', 13, false, false, 3600)
	defer {
		m.down()
	}
	out := m.run('cc-walk')
	st := m.stats()
	w := auth_line(out, 'WALK ')
	assert w.starts_with('WALK walked') && w.contains('rows=60'), 'cx-platform-connector#64 (RULED: SPEC-1 (2)): a 401 invalid_token at page 13 of 60 drops the token, mints once and re-sends once — the walk reads all 60 pages: ${w} stats=${st} ${out}'
	assert st.contains('"token": 2,'), 'cx-platform-connector#64: the walk mints exactly twice (the first token, the one after the 401): ${st}'
	// 61 = the 60 data pages + the empty stop page: connector.md §3.2, walk-each
	// hands \$fn each page as step 2 yields it, before walk-step's :stop
	// (RULED design-connector45e 00:54 ET 12-08 (i)).
	assert out.count('FN\n') == 61, 'every page reaches \$fn once (60 data pages + the stop page): ${out.count('FN\n')}'
	assert st.contains('"invalidated": 1,'), 'the mock revoked the token once: ${st}'
}

// (b) a second 401 on the re-sent attempt refuses CXER6313 naming the status;
// the err is never a spent budget.
fn test_64_a_second_401_is_refused_cxer6313_naming_the_status() {
	if !auth_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	dir := auth_dir('b')
	defer {
		os.rmdir_all(dir) or {}
	}
	m := auth_mock_up(dir, 60, '0', 13, true, false, 3600)
	defer {
		m.down()
	}
	out := m.run('cc-walk')
	st := m.stats()
	w := auth_line(out, 'WALK ')
	assert w.contains('code=cx-err:CXER6313'), 'cx-platform-connector#64: a second 401 invalid_token refuses CXER6313 (RULED: SPEC-1 (2)): ${w} ${out}'
	assert w.contains('401'), 'the CXER6313 names the status (401): ${w}'
	assert !w.contains('BUDGET') && !w.contains('CXER6307') && !w.contains('CXER0140'), 'cx-platform-connector#64: the refusal never reads as a spent budget or an exhausted retry: ${w}'
	assert st.contains('"token": 2,'), 'one re-mint only, never a loop of mints: ${st}'
	assert out.count('FN\n') == 12, 'pages 1-12 reached \$fn, nothing after the refusal: ${out.count('FN\n')}'
}

// (c) auth=refresh-token across several token lifetimes, the refresh token
// rotated on every mint: every mint presents the CURRENT refresh token.
fn test_72_refresh_token_walk_crosses_token_lifetimes_with_rotation_on_every_mint() {
	if !auth_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	dir := auth_dir('c')
	defer {
		os.rmdir_all(dir) or {}
	}
	m := auth_mock_up(dir, 12, '0.75', 0, false, false, 63)
	defer {
		m.down()
	}
	seal := m.run('rt-seal')
	assert seal.contains('SEALED '), 'the refresh token is sealed into the deployment\'s provider: ${seal}'
	out := m.run('rt-walk')
	st := m.stats()
	w := auth_line(out, 'WALK ')
	assert w.starts_with('WALK walked') && w.contains('rows=12'), 'cx-platform-connector#72 (RULED: SPEC-1 (2)): an auth=refresh-token walk over 3 s tokens (>= 9 s) completes: ${w} stats=${st} ${out}'
	assert st.contains('"bad_rt": 0,'), 'cx-platform-connector#72: every mint presents the CURRENT (rotated) refresh token — none is reused: ${st}'
	rt := st.all_after('"rt": ').all_before(',').int()
	assert rt >= 3, 'cx-platform-connector#72: the walk re-mints through oidc:refresh as tokens age (>= 3 refresh grants over >= 9 s of 3 s tokens): ${st}'
	assert st.contains('"cc": 0,'), 'a refresh-token gateway never asks for client_credentials: ${st}'
}

// (d) a kill between the rotation and the use: a NEW process mints with the
// token the binding stored — the rotated one, never the one it replaced.
fn test_72_a_kill_between_rotation_and_use_resumes_with_the_stored_refresh_token() {
	if !auth_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	dir := auth_dir('d')
	defer {
		os.rmdir_all(dir) or {}
	}
	m := auth_mock_up(dir, 12, '0.75', 0, false, true, 63)
	defer {
		m.down()
	}
	seal := m.run('rt-seal')
	assert seal.contains('SEALED '), seal
	mut p := os.new_process('/bin/sh')
	p.set_args(['-c', 'exec ${m.cmd('rt-walk')} >${dir}/p1.out 2>&1'])
	p.run()
	mut stalled := false
	for _ in 0 .. 600 {
		if m.stats().contains('"stalled": 1') {
			stalled = true
			break
		}
		time.sleep(20 * time.millisecond)
	}
	time.sleep(200 * time.millisecond)
	p.signal_kill()
	p.wait()
	p.close()
	assert stalled, 'the first process reached the second rotation (the mock stalls the page that uses it): ${m.stats()} ${os.read_file('${dir}/p1.out') or {
		''
	}}'
	before := m.stats()
	out := m.run('rt-walk')
	st := m.stats()
	w := auth_line(out, 'WALK ')
	assert st.contains('"bad_rt": 0,'), 'cx-platform-connector#72 (RULED: SPEC-1 (2)): after a kill between the rotation and the use, the new process presented a refresh token the vendor had already rotated away — the new one is written back to the binding BEFORE the access token is used: before=${before} after=${st} ${w}'
	assert w.starts_with('WALK walked') && w.contains('rows=12'), 'cx-platform-connector#72: the restarted walk completes with the stored refresh token: ${w} ${out}'
}

// (e) connector:token {force: true} mints now.
fn test_64_token_force_true_mints_now() {
	if !auth_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	dir := auth_dir('e')
	defer {
		os.rmdir_all(dir) or {}
	}
	m := auth_mock_up(dir, 1, '0', 0, false, false, 3600)
	defer {
		m.down()
	}
	out := m.run('force')
	st := m.stats()
	assert auth_line(out, 'FORCE ') == 'FORCE tokens tokens tokens', 'three token calls answer [tokens]: ${out}'
	assert st.contains('"token": 2,'), 'cx-platform-connector#64 (RULED: SPEC-1 (2)): token, token (cached), token {force: true} mints twice in all — force mints now: ${st}'
}

// (f) cx-platform-connector#58 R2 (DESIGN design-conn58a 08:54; connector.md
// §3.1 "What a handle keeps between calls"; JUDGED design-connector45k 09:34
// (4)): K, the kept call facts, holds no credential value and no token. The
// module is read through a copy whose every $session-token-put prints the
// key and value of a '#kept …' token as it is written; the client-credentials
// walk of (a) — a token minted, revoked at page 13, minted again — writes K
// for api/list-rows, and no K written carries a minted token (tok-N) or the
// credential the binding resolves (handle:os/home, the HOME the env provider
// reads).
fn auth_kept_lib(dir string) string {
	lib := auth_lib()
	src_path := if lib.ends_with('.cx') {
		lib
	} else {
		os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
	}
	src := os.read_file(src_path) or { panic('kept-lib: cannot read ${src_path}: ${err}') }
	head := "[?lib 'cx-platform/journal']\n"
	assert src.contains(head), 'kept-lib: the module imports cx-platform/journal'
	wrapped := src.replace_once(head, head + "[?lib 'cx-stdlib/env' as=zzenv]\n").replace('[\$session-token-put ',
		'[\$c--zz-kput ') + '\n[?def c--zz-kput scope=private impure [returns any] (\$a \$b \$c)\n  [?let [= \$_ [?if [\$str-starts-with [\$string \$b] "#kept "] [then [\$zzenv:write-line [\$concat "KEPTPUT " [\$concat [\$string \$b] [\$concat " " [\$str-join [\$str-split [\$cx:serialize \$c] "\\n"] " "]]]]]] [else null]]]\n    [\$session-token-put \$a \$b \$c]]]\n'
	out := os.join_path(dir, 'connector-kept.cx')
	os.write_file(out, wrapped) or { panic(err) }
	return out
}

fn test_58_r2_no_token_or_credential_value_in_a_kept_session_token() {
	if !auth_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	dir := auth_dir('f')
	defer {
		os.rmdir_all(dir) or {}
	}
	m := auth_mock_up(dir, 30, '0', 13, false, false, 3600)
	defer {
		m.down()
	}
	os.write_file(os.join_path(dir, 'auth.cx'), auth_program.replace('@LIB@', auth_kept_lib(dir)).replace('@PORT@',
		m.port)) or { panic(err) }
	out := m.run('cc-walk')
	st := m.stats()
	assert auth_line(out, 'WALK ').starts_with('WALK walked'), 'the walk reads every page: ${out}'
	assert st.contains('"token": 2,'), 'the walk mints twice (a token is live in the handle): ${st}'
	puts := out.split_into_lines().filter(it.starts_with('KEPTPUT '))
	assert puts.len >= 1 && puts[0].starts_with('KEPTPUT #kept api/list-rows [kept '), 'the walk writes K for api/list-rows: ${out}'
	home := os.getenv('HOME')
	for p in puts {
		assert !p.contains('tok-'), 'R2: no minted token in K: ${p}'
		assert home == '' || !p.contains(home), 'R2: no credential value in K: ${p}'
		assert !p.to_lower().contains('bearer'), 'R2: no Authorization value in K: ${p}'
	}
}
