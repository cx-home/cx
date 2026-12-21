module main

import code
import encoding.hex
import net
import os
import testenv
import time

// sync_served_test.v — A SYNC INTO A STORE SERVED OVER THE WIRE
// (sync.md §3.1, §3.5; https://github.com/cx-home/cx-platform-connector/issues/75 P5,
// https://github.com/cx-home/cx-platform-store/issues/175 step 2, https://github.com/cx-home/cx-platform-store/issues/188).
//
// A daemon (`cx store-serve`) serves one file:// mount on the XSP store profile.
// The host holds the store at its cx-store+xsp:// URL, so sync:open attaches the
// journal itself (s--open-bound). A daemon that confirms store-journal-served
// runs a journal opened with lane "run" on its own mount: each page's
// append-all is one request AND one durable write on the daemon's run lane.
// Without the lane the page is still one request, but the daemon writes it in
// the documents form, a document and an alias an event (the served arm's
// 163 s at 12,000 records). So the rows count the page requests that carry
// lane="run", at a proxy that reads every frame the client sends the daemon.
//
//   (a) a first sync:run of 12,000 records at 200 a page sends 60 laned page
//       appends (and the watermark's one), none unlaned; a second sync:run
//       from a fresh process suppresses all 12,000;
//   (b) the crash-window rows of §3.5 on the served store: a kill before any
//       append, and a kill between the first append and the commit, each
//       restarted in a new process (as sync_crash_test.v reads them on file://);
//   (c) a stream synced locally (file://, the run lane), then served: a host
//       that holds a journal attached without the lane answers CXER5029 over
//       the wire and writes nothing (store#188's refusal); a host that holds
//       the store reads the one history through the daemon and suppresses
//       every record — never a second seq 1.
//
//   (d) a daemon that does not confirm store-journal-served (an older cx):
//       the lane is refused at attach, sync attaches again without it, and
//       the run completes in the documents form.
//   (e) cx-platform-store#175 lever (P): the pages go PIPELINED — with the
//       proxy holding each daemon answer 30 ms, every page after the second
//       reaches the daemon before the page before it was answered (one at a
//       time: none does), and the run still lands every record once.
//
// CX_SYNC_LIB, when set, is the path of a sync.cx the programs import, and
// CONNECTOR_CX the cx the programs and the daemon run under. Row (d) runs
// over this tree's daemon with store-journal-served withheld from its offer
// (cx-platform-store#204), or over CONNECTOR_OLD_DAEMON_CX when that names a cx
// whose daemon predates cx-platform-store#175 step 2. Skipped (named) without
// python3 / curl.

fn srv_cx() string {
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

fn srv_sync_lib() string {
	p := os.getenv('CX_SYNC_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/sync'
}

fn srv_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

const srv_seed = '4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb'

fn srv_port() int {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0 }
	a := l.addr() or { return 0 }
	p := int(a.port() or { 0 })
	l.close() or {}
	return p
}

fn srv_wait_file(p string) string {
	for _ in 0 .. 200 {
		if os.exists(p) {
			s := (os.read_file(p) or { '' }).trim_space()
			if s != '' {
				return s
			}
		}
		time.sleep(50 * time.millisecond)
	}
	return ''
}

// The vendor: n records (argv 2), `per-page` a page (style=page), the page past
// the last one empty. /stats: pages served and `done` (the empty page answered).
const srv_mock = r'
import sys, json, threading, time
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; N = int(sys.argv[2])
L = threading.Lock()
ST = {"pages": 0, "done": 0}
STALL = [0]
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *x): pass
    def out(self, code, body):
        b = body.encode()
        try:
            self.send_response(code)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(b)))
            self.end_headers()
            self.wfile.write(b)
        except (BrokenPipeError, ConnectionResetError):
            pass
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/stats":
            with L:
                return self.out(200, json.dumps(ST, sort_keys=True))
        if u.path == "/reset":
            with L:
                ST["pages"] = 0; ST["done"] = 0; STALL[0] = int(q.get("stall", ["0"])[0])
            return self.out(200, "{}")
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        if u.path == "/records":
            page = int(q.get("page", ["1"])[0]); per = int(q.get("per-page", ["100"])[0])
            lo = (page - 1) * per
            items = [{"id": "r-%05d" % i, "name": "record %d" % i,
                      "updated_at": "2026-09-13T09:%02d:%02dZ" % ((i // 60) % 60, i % 60)}
                     for i in range(lo, min(lo + per, N))]
            body = json.dumps({"items": items})
            with L:
                ST["pages"] += 1; k = ST["pages"]; s = STALL[0]
            if s and k > s:
                time.sleep(10)
            self.out(200, body)
            if not items:
                with L:
                    ST["done"] += 1
            return
        return self.out(404, "{\"error\":\"not found\"}")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

// The proxy in front of the daemon: every byte passes through unchanged; each
// whole XSP frame the CLIENT sends (version 1, type 1, stream 8, flags 1,
// principal length 2, the principal, payload length 4, the payload) is logged
// as `<verb> <lane> <payload bytes>` — the verb the payload's first element
// names, lane `run` when the request carries lane="run", else `-` — and a
// fourth field `audit` when it carries reserved="audit" (an audit:emit appended
// through the daemon, cx-platform-store#203).
const srv_proxy = r'
import sys, socket, threading, re, time
PORTFILE = sys.argv[1]; TARGET = int(sys.argv[2]); LOG = sys.argv[3]
DELAY = (int(sys.argv[4]) if len(sys.argv) > 4 else 0) / 1000.0
LK = threading.Lock()
def tlog(line):
    with LK:
        with open(LOG + ".t", "a") as f:
            f.write("%.6f %s\n" % (time.time(), line))
VERB = re.compile(rb"\[([a-z][a-z0-9-]*)")
def log(line):
    with LK:
        with open(LOG, "a") as f:
            f.write(line + "\n")
def down(src, dst):
    buf = b""
    try:
        while True:
            b = src.recv(65536)
            if not b:
                break
            buf += b
            while len(buf) >= 13:
                plen = (buf[11] << 8) | buf[12]
                if len(buf) < 17 + plen:
                    break
                n = int.from_bytes(buf[13 + plen:17 + plen], "big")
                if len(buf) < 17 + plen + n:
                    break
                fr = buf[:17 + plen + n]
                buf = buf[17 + plen + n:]
                if DELAY > 0:
                    time.sleep(DELAY)
                dst.sendall(fr)
                tlog("< %d" % int.from_bytes(fr[2:10], "big"))
        if buf:
            dst.sendall(buf)
    except OSError:
        pass
    for s in (src, dst):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
def up(src, dst):
    buf = b""
    try:
        while True:
            b = src.recv(65536)
            if not b:
                break
            dst.sendall(b)
            buf += b
            while len(buf) >= 13:
                plen = (buf[11] << 8) | buf[12]
                if len(buf) < 17 + plen:
                    break
                n = int.from_bytes(buf[13 + plen:17 + plen], "big")
                if len(buf) < 17 + plen + n:
                    break
                pay = buf[17 + plen:17 + plen + n]
                pay_stream = buf[2:10]
                buf = buf[17 + plen + n:]
                m = VERB.search(pay[:256])
                lane = "run" if b"lane=\"run\"" in pay[:1024] else "-"
                aud = " audit" if b"reserved=\"audit\"" in pay[:1024] else ""
                log("%s %s %d%s" % (m.group(1).decode() if m else "?", lane, n, aud))
                tlog("> %d %s %d" % (int.from_bytes(pay_stream, "big"), m.group(1).decode() if m else "?", n))
    except OSError:
        pass
    for s in (src, dst):
        try: s.shutdown(socket.SHUT_RDWR)
        except OSError: pass
def serve(c):
    d = socket.create_connection(("127.0.0.1", TARGET))
    threading.Thread(target=up, args=(c, d), daemon=True).start()
    threading.Thread(target=down, args=(d, c), daemon=True).start()
L = socket.socket(); L.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
L.bind(("127.0.0.1", 0)); L.listen(64)
open(PORTFILE + ".tmp", "w").write(str(L.getsockname()[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
while True:
    c, _ = L.accept()
    threading.Thread(target=serve, args=(c,), daemon=True).start()
'

// The host: the feature, a binding, and the store at argv 2. argv 3 `store`:
// the host holds the store alone and sync:open attaches the journal; the audit
// sink is bound on a journal of the program's own (lane "run" over the wire,
// without it when the daemon refuses the lane).
// `journal`: the host also holds that journal, attached WITHOUT a lane (the
// documents form). argv 6 is the page size. Modes: run | count (count reads
// the stream with journal:source, which a served session answers from the
// daemon's own handle).
const srv_driver = r"
[?lib '@SYNC@' as=sync]
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib 'cx-stdlib/env']
[?let [= $argv [$env:argv]]
      [= $url [$nth $argv 2]]
      [= $held [$nth $argv 3]]
      [= $mode [$nth $argv 4]]
      [= $base [$nth $argv 5]]
      [= $size [$str-to-int [$nth $argv 6]]]
      [= $wire [$str-starts-with $url 'cx-store+xsp://']]
      [= $f [feature name=vendor version='1'
              [nouns [noun name=record [field name=id type=text] [field name=name type=text] [field name=updated_at type=text]]]
              [verbs [verb name=list-records effect=observe via=api path='/records'
                       [summary 'Read the records, a page at a time.']
                       [intent [do :list-records [since]]] [reads record]
                       [paginate style=page max-pages=100 param=page start=1 size-param=per-page size=$size]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='records'
                        [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m]]]]]
      [= $dep [deployment name=vendor
                [runtime
                  [connectors
                    [connector feature=vendor
                      [gateway name=api base-url=$base allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                      [tenant name=tenant-1]]]]]]
      [= $s [$store:open $url]]
      [= $decl [adapter-stream stream='vendor/records' rung=':snapshot-diff' writer='service:vendor-sync']]
      [= $jl [?if [and $wire [not [= $held 'journal']]]
               [then [$journal:attach $s 'tenant-1' {declare: $decl lane: 'run'}]]
               [else [$journal:attach $s 'tenant-1' {declare: $decl}]]]]
      [= $j [?match $jl [case [err] [$journal:attach $s 'tenant-1' {declare: $decl}]] [else $jl]]]
      [= $u [$audit:unbind]]
      [= $b [$audit:bind $j {tenant: 'tenant-1'}]]
      [= $h [?if [= $held 'journal']
              [then [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $j $s]]
              [else [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $s]]]]
      [= $sy [$sync:open $h 'vendor/api' {stream: 'vendor/records'}]]
      [= $out [?match $sy
        [case [err] [$concat 'OPEN err code=' [$string $sy@code]]]
        [else [?if [= $mode 'run']
        [then [?let [= $r [$sync:run $sy]]
          [?match $r
            [case [err] [$concat 'RUN err code=' [$string $r@code]]]
            [else [$concat 'RUN status=' [$concat [$string $r@status]
                    [$concat ' create=' [$concat [$string [$first [?for [in $k $r/counts] [yield $k]]]@create]
                      [$concat ' change=' [$concat [$string [$first [?for [in $k $r/counts] [yield $k]]]@change]
                        [$concat ' suppressed=' [$string $r@suppressed]]]]]]]]]]]]
        [else [?let [= $es [?to-sequence [$journal:source $j 'vendor/records']]]
                    [= $ds [?to-sequence [?for [in $e $es] [in $d [?if [= [$name $e] 'delta'] [then ($e)] [else [?to-sequence $e//delta]]]] [yield $d]]]]
                    [= $seqs [?to-sequence [?for [in $e $es] [yield [$string $e@seq]]]]]
                    [= $ones [$count [?to-sequence [?for [in $q $seqs] [where [= $q '1']] [yield $q]]]]]
                    [= $op [?fn ($d) [$str-trim-chars [$string $d@op] ':']]]
                    [= $cr [$count [?to-sequence [?for [in $d $ds] [where [= [$op $d] 'create']] [yield $d]]]]]
                    [= $cz [$count [?to-sequence [?for [in $d $ds] [where [and [= [$op $d] 'change'] [= [$string $d@address] [$string $d@prior]]]] [yield $d]]]]]
                    [= $co [$count [?to-sequence [?for [in $d $ds] [where [and [= [$op $d] 'change'] [not [= [$string $d@address] [$string $d@prior]]]]] [yield $d]]]]]
                    [= $st [$sync:status $sy]]
          [$concat 'COUNT deltas=' [$concat [$string [$count $ds]]
            [$concat ' create=' [$concat [$string $cr]
              [$concat ' change-zero=' [$concat [$string $cz]
                [$concat ' change-other=' [$concat [$string $co]
                  [$concat ' seq1=' [$concat [$string $ones]
                    [$concat ' cursor=' [$concat [$string $st@cursor] [$concat ' state=' [$string $st@state]]]]]]]]]]]]]]]]]]]]
      [= $cl [?match $sy [case [err] ()] [else [$sync:close $sy]]]]
  [$env:write-line $out]]
"

struct SrvEnv {
mut:
	delay    int    // ms the proxy holds each daemon frame (0: none)
	withhold string // offer tokens the daemon leaves out ([xsp [offer withhold=…]], cx-platform-store#204)
	root     string
	driver   string
	base     string
	mport    string
	pids     []int
}

fn (mut e SrvEnv) down() {
	for p in e.pids {
		os.execute('kill -9 ${p} 2>/dev/null')
	}
	e.pids = []
}

fn srv_env(tag string, n int) SrvEnv {
	root := os.join_path(os.temp_dir(), 'cx-sync-served-${tag}-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	mock := os.join_path(root, 'mock.py')
	driver := os.join_path(root, 'served.cx')
	os.write_file(mock, srv_mock) or { panic(err) }
	os.write_file(driver, srv_driver.replace('@SYNC@', srv_sync_lib())) or { panic(err) }
	res := os.execute('python3 -I ${mock} ${root}/mport ${n} >${root}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, 'mock spawn failed: ${res.output}'
	mut e := SrvEnv{
		root:   root
		driver: driver
		pids:   [res.output.trim_space().int()]
	}
	e.mport = srv_wait_file('${root}/mport')
	assert e.mport != '', 'mock never bound:\n${os.read_file('${root}/mock.out') or { '' }}'
	e.base = 'http://127.0.0.1:${e.mport}'
	return e
}

// srv_serve: a daemon serving `file://<dir>` as mount s75 (floor guest), and the
// counting proxy before it; answers the url the client dials, the daemon's pid
// and the proxy's log file.
fn (mut e SrvEnv) serve(dir string, tag string) (string, int, string) {
	return e.serve_with(srv_cx(), dir, tag)
}

fn (mut e SrvEnv) serve_with(daemon_cx string, dir string, tag string) (string, int, string) {
	xp := srv_port()
	bp := srv_port()
	assert xp != 0 && bp != 0, 'no free port'
	did := code.did_key_from_seed(hex.decode(srv_seed) or { panic(err) }) or { panic(err) }
	cfg := os.join_path(e.root, 'svc-${tag}.cx')
	offer := if e.withhold == '' { '' } else { ' [offer withhold="${e.withhold}"]' }
	os.write_file(cfg, '[cxstore-service [bind addr="127.0.0.1:${bp}"] [stores [store name="s75" url="file://${dir}"]] [xsp enabled=true addr="127.0.0.1:${xp}" [identity did="${did}" seed-env="CX_SYNC_SERVED_SEED"] [policy mode=floor floor="guest"]${offer}]]\n') or {
		panic(err)
	}
	os.setenv('CX_SYNC_SERVED_SEED', srv_seed, true)
	r := os.execute('${daemon_cx} store-serve --config ${cfg} --allow-env --allow-read --allow-write --allow-clock --allow-net=127.0.0.1:${bp} --allow-net=127.0.0.1:${xp} >${e.root}/serve-${tag}.log 2>&1 </dev/null & echo \$!')
	dpid := r.output.trim_space().int()
	e.pids << dpid
	mut up := false
	for _ in 0 .. 200 {
		mut c := net.dial_tcp('127.0.0.1:${xp}') or {
			time.sleep(50 * time.millisecond)
			continue
		}
		c.close() or {}
		up = true
		break
	}
	assert up, 'the daemon never listened: ${os.read_file('${e.root}/serve-${tag}.log') or { '' }}'
	plog := os.join_path(e.root, 'proxy-${tag}.log')
	proxy := os.join_path(e.root, 'proxy.py')
	os.write_file(proxy, srv_proxy) or { panic(err) }
	p := os.execute('python3 -I ${proxy} ${e.root}/pport-${tag} ${xp} ${plog} ${e.delay} >${e.root}/proxy-${tag}.out 2>&1 </dev/null & echo \$!')
	e.pids << p.output.trim_space().int()
	pport := srv_wait_file('${e.root}/pport-${tag}')
	assert pport != '', 'the proxy never bound: ${os.read_file('${e.root}/proxy-${tag}.out') or { '' }}'
	return 'cx-store+xsp://127.0.0.1:${pport}/s75/', dpid, plog
}

fn (e SrvEnv) args(url string, held string, mode string, size int) []string {
	return ['--allow-read', '--allow-write', '--allow-env', '--allow-random', '--allow-subprocess',
		'--allow-clock', '--allow-net=127.0.0.1', e.driver, url, held, mode, e.base, '${size}']
}

fn (e SrvEnv) step(url string, held string, mode string, size int) string {
	return os.execute('${srv_cx()} ${e.args(url, held, mode, size).join(' ')} 2>&1').output
}

fn srv_line(out string, prefix string) string {
	for l in out.split_into_lines() {
		if l.starts_with(prefix) {
			return l
		}
	}
	return ''
}

fn srv_field(line string, key string) string {
	for f in line.split(' ') {
		if f.starts_with(key + '=') {
			return f.all_after('=')
		}
	}
	return ''
}

struct SrvReqs {
	laned_pages int // journal-append-all with lane="run" and a payload over 4 KiB (a page)
	laned       int // every journal-append-all with lane="run"
	audit       int // the laned ones that carry reserved="audit" (a run's audit row, store#203)
	unlaned     int // journal-append-all without the lane
	appends     int // single journal-append requests (the object wire's)
	total       int
}

fn srv_reqs(plog string) SrvReqs {
	mut lp, mut l, mut u, mut a, mut t, mut au := 0, 0, 0, 0, 0, 0
	for line in (os.read_file(plog) or { '' }).split_into_lines() {
		f := line.split(' ')
		if f.len < 3 {
			continue
		}
		t++
		if f[0] == 'journal-append-all' {
			if f[1] == 'run' {
				l++
				if f.len > 3 && f[3] == 'audit' {
					au++
				} else if f[2].int() > 4096 {
					lp++
				}
			} else {
				u++
			}
		} else if f[0] == 'journal-append' {
			a++
		}
	}
	return SrvReqs{
		laned_pages: lp
		laned:       l
		audit:       au
		unlaned:     u
		appends:     a
		total:       t
	}
}

fn srv_bytes(p string) u64 {
	mut t := u64(0)
	for x in os.ls(p) or { []string{} } {
		fp := os.join_path(p, x)
		if os.is_dir(fp) {
			t += srv_bytes(fp)
		} else {
			t += os.file_size(fp)
		}
	}
	return t
}

fn (e SrvEnv) stats() string {
	return os.execute('curl -s -m 2 ${e.base}/stats').output.trim_space()
}

// (a) 60 laned page appends for 12,000 records at 200 a page; a fresh second
// session suppresses all 12,000.
fn test_75_served_a_first_run_sends_one_laned_append_a_page_and_a_fresh_session_suppresses_all() {
	if !srv_tools() || !os.exists(srv_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	n := 12000
	mut e := srv_env('a', n)
	defer {
		e.down()
		os.rmdir_all(e.root) or {}
	}
	url, _, plog := e.serve(os.join_path(e.root, 'store'), 'a')
	one := e.step(url, 'store', 'run', 200)
	r1 := srv_line(one, 'RUN ')
	assert r1.contains('status=complete') || r1.contains('status=:complete'), 'the first sync:run into the served store completes: ${one}'
	assert srv_field(r1, 'create') == '${n}', 'the first run creates every record: ${one}'
	q := srv_reqs(plog)
	assert q.laned_pages == n / 200, 'cx-platform-connector#75: a first sync:run of ${n} records at 200 a page into a served file:// store sends ${n / 200} page appends on the daemon\'s run lane (lane="run"), read ${q.laned_pages} (laned ${q.laned}, unlaned ${q.unlaned}, single appends ${q.appends}, ${q.total} requests) — sync:run attaches a wire-mounted store with lane "run" (store#175 step 2)'
	assert q.unlaned == 0, 'no page goes in the documents form: ${q}'
	assert q.audit == 2, 'a run\'s audit rows are TWO laned appends a run, never one a page: sync:run\'s one record (sync.md §4.4, s--record) and the source walk\'s one (connector §4.4), each journal-append-all reserved="audit" since cx-platform-store#203: ${q}'
	assert q.laned - q.audit <= n / 200 + 2, 'one laned append a page and the watermark\'s, the audit row apart: ${q}'
	os.write_file(plog, '') or {}
	two := e.step(url, 'store', 'run', 200)
	r2 := srv_line(two, 'RUN ')
	assert r2.contains('status=complete') || r2.contains('status=:complete'), 'a second sync:run from a fresh process completes: ${two}'
	assert srv_field(r2, 'create') == '0' && srv_field(r2, 'change') == '0', 'a fresh session emits nothing for records it holds: ${two}'
	assert srv_field(r2, 'suppressed') == '${n}', 'cx-platform-connector#75: a second sync:run from a fresh session opens the same journal and suppresses all ${n}: ${two}'
	c := srv_line(e.step(url, 'store', 'count', 200), 'COUNT ')
	assert srv_field(c, 'deltas') == '${n}' && srv_field(c, 'create') == '${n}', 'the stream holds each record once: ${c}'
	assert srv_field(c, 'seq1') == '1', 'one history — one seq 1: ${c}'
}

// (b) §3.5's crash window on the served store: a kill before any append, and a
// kill between the first append and the commit; each restarted in a new process.
fn test_75_served_b_the_crash_window_rows_hold_on_the_served_store() {
	if !srv_tools() || !os.exists(srv_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	n := 3000
	mut e := srv_env('b', n)
	defer {
		e.down()
		os.rmdir_all(e.root) or {}
	}
	// BEFORE ANY APPEND: killed while it reads (a run reads every page first).
	{
		dir := os.join_path(e.root, 'pre')
		url, _, _ := e.serve(dir, 'pre')
		// The mock holds every page after the 3rd for 10 s (/reset?stall=3), so
		// the kill lands inside the walk at any walk speed: a poll that matched
		// '"pages": 3' could miss page 3 on a fast walk and match "pages": 30 at
		// the walk's end, killing the publish instead
		// (https://github.com/cx-home/cx-platform-connector/issues/90).
		os.execute("curl -s -m 2 '${e.base}/reset?stall=3'")
		mut p := os.new_process(srv_cx())
		p.set_args(e.args(url, 'store', 'run', 100))
		p.set_redirect_stdio()
		p.run()
		for _ in 0 .. 6000 {
			if e.stats().all_after('"pages": ').all_before('}').trim_space().int() >= 3 || !p.is_alive() {
				break
			}
			time.sleep(5 * time.millisecond)
		}
		p.signal_kill()
		p.wait()
		p.close()
		os.execute('curl -s -m 2 ${e.base}/reset')
		c0 := srv_line(e.step(url, 'store', 'count', 100), 'COUNT ')
		assert srv_field(c0, 'deltas') == '0' && srv_field(c0, 'cursor') == '', 'harness: the kill before any append left no delta and no watermark: ${c0}'
		two := e.step(url, 'store', 'run', 100)
		assert srv_field(srv_line(two, 'RUN '), 'create') == '${n}', 'sync.md §3.5 (before any append) on the served store: the restart re-reads and creates every record once: ${two}'
		c1 := srv_line(e.step(url, 'store', 'count', 100), 'COUNT ')
		assert srv_field(c1, 'create') == '${n}' && srv_field(c1, 'seq1') == '1', 'nothing emitted twice: ${c1}'
	}
	// MID-APPEND / AFTER APPEND, BEFORE COMMIT.
	mut k := 0
	mut url := ''
	mut tried := []string{}
	for delay in [-1, -1, 0, 50, 150, 300, 500, 700, 1000] {
		dir := os.join_path(e.root, 'd${tried.len}')
		url, _, _ = e.serve(dir, 'd${tried.len}')
		os.execute('curl -s -m 2 ${e.base}/reset')
		mut p := os.new_process(srv_cx())
		p.set_args(e.args(url, 'store', 'run', 100))
		p.set_redirect_stdio()
		p.run()
		for _ in 0 .. 6000 {
			if e.stats().contains('"done": 1') || !p.is_alive() {
				break
			}
			time.sleep(10 * time.millisecond)
		}
		if delay < 0 {
			s0 := srv_bytes(dir)
			for _ in 0 .. 2500 {
				if srv_bytes(dir) > s0 + 2048 || !p.is_alive() {
					break
				}
				time.sleep(2 * time.millisecond)
			}
		} else {
			time.sleep(delay * time.millisecond)
		}
		p.signal_kill()
		p.wait()
		p.close()
		c := srv_line(e.step(url, 'store', 'count', 100), 'COUNT ')
		tried << 'delay=${delay}ms ${c}'
		if srv_field(c, 'deltas').int() > 0 && srv_field(c, 'cursor') == '' {
			k = srv_field(c, 'deltas').int()
			break
		}
	}
	assert k > 0, 'no kill landed between the first append and the commit (harness, not the bar): ${tried}'
	two := e.step(url, 'store', 'run', 100)
	r2 := srv_line(two, 'RUN ')
	assert r2.contains('status=complete') || r2.contains('status=:complete'), 'the restarted run completes after a crash mid-append on the served store (sync.md §3.5): ${two} (crash: ${tried})'
	assert srv_field(r2, 'create').int() == n - k, 'sync.md §3.5 on the served store: after a crash with ${k} deltas appended and no commit, the restart creates n - k = ${n - k}: ${two} (crash: ${tried})'
	after := srv_line(e.step(url, 'store', 'count', 100), 'COUNT ')
	assert srv_field(after, 'create') == '${n}', 'a fold counting creates reads n=${n} on the served store, never n + k: ${after} (crash: ${tried})'
	assert srv_field(after, 'change-other') == '0', 'every :change the restart wrote is a change of zero (§4.7): ${after}'
	assert srv_field(after, 'cursor') != '', 'the restart committed a watermark: ${after}'
	assert srv_field(after, 'seq1') == '1', 'one history: ${after}'
}

// (c) a stream synced locally, then served: a host holding a journal attached
// without the lane is refused CXER5029 over the wire and writes nothing; a host
// holding the store reads the one history through the daemon and suppresses all.
fn test_75_served_c_a_stream_synced_locally_then_served_never_forks() {
	if !srv_tools() || !os.exists(srv_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	n := 3000
	mut e := srv_env('c', n)
	defer {
		e.down()
		os.rmdir_all(e.root) or {}
	}
	dir := os.join_path(e.root, 'store')
	local := 'file://${dir}'
	one := e.step(local, 'store', 'run', 100)
	assert srv_field(srv_line(one, 'RUN '), 'create') == '${n}', 'the local sync: ${one}'
	c0 := srv_line(e.step(local, 'store', 'count', 100), 'COUNT ')
	assert srv_field(c0, 'deltas') == '${n}' && srv_field(c0, 'cursor') != '', 'the local stream: ${c0}'

	url, dpid, plog := e.serve(dir, 'c')
	// the documents form (a host-held journal, no lane): store#188's refusal
	doc := e.step(url, 'journal', 'run', 100)
	assert doc.contains('CXER5029'), 'cx-platform-store#188 (owed to cx-platform-connector#75): a stream synced locally, then served, then sync:run over the wire on a journal without the lane answers CXER5029: ${doc}'
	assert srv_reqs(plog).laned + srv_reqs(plog).unlaned == 0, 'the refused run appends no page: ${srv_reqs(plog)}'
	// sync attaches the served store itself: lane "run", the daemon's one history
	ran := e.step(url, 'store', 'run', 100)
	rr := srv_line(ran, 'RUN ')
	assert rr.contains('status=complete') || rr.contains('status=:complete'), 'cx-platform-connector#75: sync:run over the wire on a stream synced locally reads its history through the daemon (lane "run"): ${ran}'
	assert srv_field(rr, 'create') == '0' && srv_field(rr, 'change') == '0' && srv_field(rr, 'suppressed') == '${n}', 'every record the local run wrote is suppressed — never re-created on a second history: ${ran}'
	os.execute('kill -9 ${dpid} 2>/dev/null')
	time.sleep(300 * time.millisecond)
	c1 := srv_line(e.step(local, 'store', 'count', 100), 'COUNT ')
	assert srv_field(c1, 'deltas') == '${n}' && srv_field(c1, 'create') == '${n}' && srv_field(c1, 'seq1') == '1', 'the file:// store reads one history after the served runs (store#188: never a second seq 1): ${c1}'
	assert srv_field(c1, 'cursor') != '', 'its watermark: ${c1}'
}

// (d) an older daemon: no store-journal-served, so the lane is refused CXER4610
// at attach; sync attaches again without it and the run completes, unlaned.
// The older daemon is this tree's own, started with `[xsp [offer
// withhold="store-journal-served"]]` (cx-platform-store#204: it then serves as
// a daemon that predates #175 step 2 does), or — when CONNECTOR_OLD_DAEMON_CX
// names one — a cx built before that step, as it is.
fn test_75_served_d_a_daemon_without_the_served_journal_keeps_todays_attach() {
	old := os.getenv('CONNECTOR_OLD_DAEMON_CX')
	if !srv_tools() || !os.exists(srv_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	n := 2000
	mut e := srv_env('d', n)
	defer {
		e.down()
		os.rmdir_all(e.root) or {}
	}
	daemon := if old != '' && os.exists(old) { old } else { srv_cx() }
	if daemon == srv_cx() {
		e.withhold = 'store-journal-served'
	}
	url, _, plog := e.serve_with(daemon, os.join_path(e.root, 'store'), 'd')
	one := e.step(url, 'store', 'run', 200)
	r1 := srv_line(one, 'RUN ')
	assert r1.contains('status=complete') || r1.contains('status=:complete'), 'cx-platform-connector#75: over a daemon that does not confirm store-journal-served, sync:run attaches without the lane and completes: ${one}'
	assert srv_field(r1, 'create') == '${n}', 'every record created once: ${one}'
	q := srv_reqs(plog)
	assert q.laned == 0, 'no request carries the lane the daemon did not confirm: ${q}'
	two := e.step(url, 'store', 'run', 200)
	assert srv_field(srv_line(two, 'RUN '), 'suppressed') == '${n}', 'a fresh session over the older daemon suppresses all ${n}: ${two}'
}

// (e) pipelined pages (cx-platform-store#175 lever (P), journal.md §3.2 `pipeline: true`):
// the proxy holds every daemon answer 30 ms; a page frame that reaches the proxy before the
// answer of the page before it was forwarded was sent without waiting on it.
fn test_75_served_e_a_run_sends_its_pages_pipelined() {
	if !srv_tools() || !os.exists(srv_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	n := 2000
	mut e := srv_env('e', n)
	e.delay = 30
	defer {
		e.down()
		os.rmdir_all(e.root) or {}
	}
	dir := os.join_path(e.root, 'store')
	url, dpid, plog := e.serve(dir, 'e')
	one := e.step(url, 'store', 'run', 200)
	r1 := srv_line(one, 'RUN ')
	assert r1.contains('status=complete') || r1.contains('status=:complete'), 'the pipelined sync:run completes: ${one}'
	assert srv_field(r1, 'create') == '${n}', 'every record created once: ${one}'
	mut answered := map[string]bool{}
	mut prev := ''
	mut pages := 0
	mut ahead := 0
	for line in (os.read_file(plog + '.t') or { '' }).split_into_lines() {
		f := line.split(' ')
		if f.len >= 3 && f[1] == '<' {
			answered[f[2]] = true
		} else if f.len >= 5 && f[1] == '>' && f[3] == 'journal-append-all' && f[4].int() > 4096 {
			pages++
			if prev != '' && !answered[prev] {
				ahead++
			}
			prev = f[2]
		}
	}
	assert pages == n / 200, 'one page frame a page: ${pages}'
	assert ahead >= pages - 2, 'cx-platform-store#175 lever (P): every page after the second goes before the page before it is answered (pipeline: true), read ${ahead} of ${pages}'
	// read on the daemon's own file:// mount (the delaying proxy would hold each of its answers)
	os.execute('kill -9 ${dpid} 2>/dev/null')
	time.sleep(300 * time.millisecond)
	c := srv_line(e.step('file://${dir}', 'store', 'count', 200), 'COUNT ')
	assert srv_field(c, 'deltas') == '${n}' && srv_field(c, 'create') == '${n}', 'the stream holds every record once: ${c}'
}
