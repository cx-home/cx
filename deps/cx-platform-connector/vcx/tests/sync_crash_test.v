module main

import os
import testenv
import time

// sync_crash_test.v — A RESTART AFTER A CRASH (sync.md §3.5's crash-window
// table, §4.7, §7.3; cx-platform/sync's executing half across PROCESSES).
//
//   #74  after a crash mid-append the restarted run re-appended the deltas
//        already on the journal as op=:create (3,085 of 3,085), and its counts
//        said create=12000 — sync.md §3.5: "the already-appended deltas are
//        … re-appended as `op=:change` with an address equal to the prior
//        one, and every fold is unchanged"; §4.7: "a run that crashed
//        mid-append — its whole page set, absorbed by the two rows above"
//        (https://github.com/cx-home/cx-platform-connector/issues/74).
//
// THE CRASH IS A REAL KILL AT A KNOWN POINT. The source is a kind=http
// polling-diff capture (kind=instant, since-param=, overlap=5m) over a
// python3 vendor mock on an OS-chosen loopback port; the host's store and
// journal are one file:// store. A run reads EVERY page before it appends
// (§3.1 steps 5-7), so the mock's answer to the last (empty) page is the
// moment appends begin: the test waits for that answer, then for the store's
// files to grow (the first deltas reaching them), and kills the run with SIGKILL. A reader process then counts
// the deltas on the stream (k) and reads the watermark: the trial is a
// mid-append (or after-append, before-commit) crash when 0 < k and the
// watermark is still uncommitted. A trial that missed the window is re-run
// with another delay (named in the failure if none lands).
//
// Then a NEW process runs again. The bar (#74): its counts read
// create = n − k (the k re-read identities are op=:change with address equal
// to prior, or suppressed), and over the whole stream a fold that counts
// creates reads n, never n + k; every :change on it is a change of zero.
//
// CX_SYNC_LIB, when set, is the path of a sync.cx the programs import instead
// of the built-in cx-platform/sync, and CONNECTOR_CX the cx they run under.
// Both unset in every lane. Skipped (named) when python3 or curl is absent.

fn crash_cx() string {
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

fn crash_sync_lib() string {
	p := os.getenv('CX_SYNC_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/sync'
}

fn crash_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

const crash_n = 3000

// The vendor: n records, `per-page` a page (style=page), the page past the
// last one empty. /stats: pages served and `done` (the empty page answered).
const crash_mock = r'
import sys, json, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; N = int(sys.argv[2])
L = threading.Lock()
ST = {"pages": 0, "done": 0}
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
                ST["pages"] = 0; ST["done"] = 0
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
                ST["pages"] += 1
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

// The host, built the way a deployment host builds one (the orders-db
// reference's mock/orders-host.cx shape): the feature, a binding, ONE store
// with the journal attached and the delta stream declared, the audit sink on
// that journal. Modes: run | count.
const crash_driver = r"
[?lib '@SYNC@' as=sync]
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib 'cx-stdlib/env']
[?let [= $argv [$env:argv]]
      [= $dir [$nth $argv 2]]
      [= $mode [$nth $argv 3]]
      [= $base [$nth $argv 4]]
      [= $f [feature name=vendor version='1'
              [nouns [noun name=record [field name=id type=text] [field name=name type=text] [field name=updated_at type=text]]]
              [verbs [verb name=list-records effect=observe via=api path='/records'
                       [summary 'Read the records, a page at a time.']
                       [intent [do :list-records [since]]] [reads record]
                       [paginate style=page max-pages=100 param=page start=1 size-param=per-page size=100]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='records'
                        [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m]]]]]
      [= $dep [deployment name=vendor
                [runtime
                  [connectors
                    [connector feature=vendor
                      [gateway name=api base-url=$base allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                      [tenant name=tenant-1]]]]]]
      [= $s [$store:open [$concat 'file://' [$concat $dir '/store']]]]
      [= $j [$journal:attach $s 'tenant-1'
              {declare: [adapter-stream stream='vendor/records' rung=':snapshot-diff' writer='service:vendor-sync']}]]
      [= $u [$audit:unbind]]
      [= $b [$audit:bind $j {tenant: 'tenant-1'}]]
      [= $h [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $j $s]]
      [= $sy [$sync:open $h 'vendor/api' {stream: 'vendor/records'}]]
      [= $out [?if [= $mode 'run']
        [then [?let [= $r [$sync:run $sy]]
          [?match $r
            [case [err] [$concat 'RUN err code=' [$string $r@code]]]
            [else [$concat 'RUN status=' [$concat [$string $r@status]
                    [$concat ' create=' [$concat [$string [$first [?for [in $k $r/counts] [yield $k]]]@create]
                      [$concat ' change=' [$concat [$string [$first [?for [in $k $r/counts] [yield $k]]]@change]
                        [$concat ' suppressed=' [$string [$first [?for [in $k $r/counts] [yield $k]]]@suppressed]]]]]]]]]]]]
        [else [?let [= $es [?to-sequence [$journal:since $j 1 'vendor/records']]]
                    [= $ds [?to-sequence [?for [in $e $es] [in $d [?if [= [$name $e] 'delta'] [then ($e)] [else [?to-sequence $e//delta]]]] [yield $d]]]]
                    [= $op [?fn ($d) [$str-trim-chars [$string $d@op] ':']]]
                    [= $cr [$count [?to-sequence [?for [in $d $ds] [where [= [$op $d] 'create']] [yield $d]]]]]
                    [= $cz [$count [?to-sequence [?for [in $d $ds] [where [and [= [$op $d] 'change'] [= [$string $d@address] [$string $d@prior]]]] [yield $d]]]]]
                    [= $co [$count [?to-sequence [?for [in $d $ds] [where [and [= [$op $d] 'change'] [not [= [$string $d@address] [$string $d@prior]]]]] [yield $d]]]]]
                    [= $st [$sync:status $sy]]
          [$concat 'COUNT deltas=' [$concat [$string [$count $ds]]
            [$concat ' create=' [$concat [$string $cr]
              [$concat ' change-zero=' [$concat [$string $cz]
                [$concat ' change-other=' [$concat [$string $co]
                  [$concat ' cursor=' [$concat [$string $st@cursor] [$concat ' state=' [$string $st@state]]]]]]]]]]]]]]]]
      [= $cl [$sync:close $sy]]
  [$env:write-line $out]]
"

struct CrashCount {
	deltas       int
	create       int
	change_zero  int
	change_other int
	cursor       string
	line         string
}

fn crash_field(line string, key string) string {
	for f in line.split(' ') {
		if f.starts_with(key + '=') {
			return f.all_after('=')
		}
	}
	return ''
}

fn crash_step(driver string, dir string, mode string, base string, port string) string {
	r := os.execute('${crash_cx()} --allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net=127.0.0.1:${port} ${driver} ${dir} ${mode} ${base} 2>&1')
	return r.output
}

fn crash_count(driver string, dir string, base string, port string) CrashCount {
	out := crash_step(driver, dir, 'count', base, port)
	mut line := ''
	for l in out.split_into_lines() {
		if l.starts_with('COUNT ') {
			line = l
		}
	}
	assert line != '', 'the reader process answered no COUNT line:\n${out}'
	return CrashCount{
		deltas:       crash_field(line, 'deltas').int()
		create:       crash_field(line, 'create').int()
		change_zero:  crash_field(line, 'change-zero').int()
		change_other: crash_field(line, 'change-other').int()
		cursor:       crash_field(line, 'cursor')
		line:         line
	}
}

// crash_bytes — the bytes under a directory (the file:// store), read without a
// process: the test watches it grow to see appends begin.
fn crash_bytes(p string) u64 {
	mut t := u64(0)
	for e in os.ls(p) or { []string{} } {
		fp := os.join_path(p, e)
		if os.is_dir(fp) {
			t += crash_bytes(fp)
		} else {
			t += os.file_size(fp)
		}
	}
	return t
}

fn crash_stats(port string) string {
	return os.execute('curl -s -m 2 http://127.0.0.1:${port}/stats').output.trim_space()
}

fn test_74_a_restart_after_a_crash_mid_append_re_appends_no_create() {
	if !crash_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	root := os.join_path(os.temp_dir(), 'cx-sync-crash-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	mock := os.join_path(root, 'mock.py')
	portfile := os.join_path(root, 'port')
	driver := os.join_path(root, 'crash.cx')
	os.write_file(mock, crash_mock) or { panic(err) }
	os.write_file(driver, crash_driver.replace('@SYNC@', crash_sync_lib())) or { panic(err) }
	res := os.execute('python3 -I ${mock} ${portfile} ${crash_n} >${root}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, 'mock spawn failed: ${res.output}'
	mpid := res.output.trim_space().int()
	defer {
		os.execute('kill -9 ${mpid} 2>/dev/null')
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
	assert port != '', 'mock never bound:\n${os.read_file('${root}/mock.out') or { '' }}'
	base := 'http://127.0.0.1:${port}'

	// THE CRASH: kill run one after its last page is answered, once a delta
	// is on the stream and before the watermark is committed.
	mut dir := ''
	mut k := 0
	mut tried := []string{}
	// delay -1 = kill at the store's first growth (> 2 KiB) after the last page
	// is answered — the first deltas reaching the file; then fixed delays.
	for delay in [-1, -1, 0, 50, 150, 300, 500, 700, 1000] {
		dir = os.join_path(root, 'd${delay}')
		os.mkdir_all(dir) or { panic(err) }
		os.execute('curl -s -m 2 ${base}/reset')
		mut p := os.new_process(crash_cx())
		p.set_args(['--allow-read', '--allow-write', '--allow-env', '--allow-random', '--allow-subprocess',
			'--allow-clock', '--allow-net=127.0.0.1:${port}', driver, dir, 'run', base])
		p.set_redirect_stdio()
		p.run()
		mut seen := false
		for _ in 0 .. 6000 {
			if crash_stats(port).contains('"done": 1') {
				seen = true
				break
			}
			if !p.is_alive() {
				break
			}
			time.sleep(10 * time.millisecond)
		}
		if delay < 0 {
			s0 := crash_bytes(os.join_path(dir, 'store'))
			for _ in 0 .. 2500 {
				if crash_bytes(os.join_path(dir, 'store')) > s0 + 2048 || !p.is_alive() {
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
		c := crash_count(driver, dir, base, port)
		tried << 'delay=${delay}ms last-page-seen=${seen} ${c.line}'
		if c.deltas > 0 && c.cursor == '' {
			k = c.deltas
			break
		}
	}
	assert k > 0, 'no kill landed between the first append and the commit (harness, not the bar): ${tried}'
	assert k <= crash_n, 'more deltas than records after one crashed run: ${tried}'

	// THE RESTART: a new process runs over the same store.
	two := crash_step(driver, dir, 'run', base, port)
	assert two.contains('RUN status=complete') || two.contains('RUN status=:complete'), 'the restarted run completes after a crash mid-append (sync.md §3.5): ${two} (crash: ${tried})'
	create2 := crash_field(two.trim_space().split_into_lines().filter(it.starts_with('RUN '))[0] or {
		''
	}, 'create').int()
	assert create2 == crash_n - k, 'cx-platform-connector#74: after a crash with ${k} deltas appended and no commit, the restart counts create=${create2} — sync.md §3.5: the ${k} already-appended deltas are re-appended as op=:change with address = prior (or suppressed), so create = ${crash_n} - ${k} = ${crash_n - k}: ${two} (crash: ${tried})'

	after := crash_count(driver, dir, base, port)
	assert after.create == crash_n, 'cx-platform-connector#74: a fold counting creates over the stream reads ${after.create}, not n=${crash_n} — ${k} identities were created twice (sync.md §3.5, §7.3): ${after.line} (crash: ${tried})'
	assert after.change_other == 0, 'every :change the restart wrote is a change of zero (address = prior, §4.7): ${after.line}'
	assert after.cursor != '', 'the restart committed a watermark: ${after.line}'
}
