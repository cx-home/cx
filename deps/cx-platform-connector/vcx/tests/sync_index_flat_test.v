module main

import os
import testenv
import time

// sync_index_flat_test.v — a SECOND sync:run over the index the first one
// committed (cx-platform-connector#75, DESIGN-75 section 4 P2 index-flat).
// Every record is re-read unchanged, so every one is suppressed and nothing is
// published; the run's cost must grow with its records, not with records x
// index. The same program runs at 2,400 and at 12,000 records (5x) against a
// python3 mock (200 a page): both runs in one process on a mem:// store, the
// bytes the collector allocated across the SECOND run read by
// `[$prof-mem-snapshot]` (gc-bytes-allocated-total) before and after it. A
// linear run reads about 5x; the bar is 5.3x.
// RED on connector main 29da298: 21.2x (397 MB at 2,400, 8.42 GB at 12,000 —
// each page re-put every suppressed identity into the run's index map, and a
// put of a present key copies the map's entries). GREEN: 4.2x.
//
// sync-l75-flat-001. The module read is CX_SYNC_LIB when set, else this
// repository's stdlib/sync.cx, its connector import pointed at this
// repository's stdlib/connector.cx (CX_CONNECTOR_LIB when set); the cx is
// CONNECTOR_CX when set. Skipped (named) without python3.

fn fl_cx() string {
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

fn fl_repo_lib(name string) string {
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', name))
}

fn fl_src() string {
	p := os.getenv('CX_SYNC_LIB')
	if p != '' {
		return os.read_file(p) or { panic('index-flat: cannot read ${p}: ${err}') }
	}
	mut conn := os.getenv('CX_CONNECTOR_LIB')
	if conn == '' {
		conn = fl_repo_lib('connector.cx')
	}
	src := os.read_file(fl_repo_lib('sync.cx')) or { panic('index-flat: cannot read sync.cx: ${err}') }
	return src.replace("[?lib 'cx-platform/connector']", "[?lib '${conn}' as=connector]")
}

// The mock serves N records, page= / per-page= (an empty page ends the walk),
// the same N records with the same versions on every read.
const fl_mock = r'
import json, sys, os, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
threading.Timer(300, lambda: os._exit(0)).start()
pf, n = sys.argv[1], int(sys.argv[2])
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        page = int(q.get("page", ["1"])[0]); per = int(q.get("per-page", ["100"])[0])
        lo = (page - 1) * per
        items = [{"id": "r-%05d" % i, "name": "record %d" % i,
                  "updated_at": "2026-09-13T09:%02d:%02dZ" % ((i // 60) % 60, i % 60)}
                 for i in range(lo, min(lo + per, n))]
        b = json.dumps({"items": items}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
s.daemon_threads = True
open(pf + ".tmp", "w").write(str(s.server_address[1]))
os.rename(pf + ".tmp", pf)
s.serve_forever()
'

const fl_program = r"
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib '@LIB@' as=sync]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=vendor version='1'
              [nouns [noun name=record [field name=id type=text] [field name=name type=text] [field name=updated_at type=text]]]
              [verbs [verb name=list-records effect=observe via=api path='/records'
                       [summary 'Read the records, a page at a time.']
                       [intent [do :list-records [since]]] [reads record]
                       [paginate style=page max-pages=100 param=page start=1 size-param=per-page size=200]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='records'
                        [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m]]]]]
      [= $dep [deployment name=vendor
                [runtime
                  [connectors
                    [connector feature=vendor
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                      [tenant name=tenant-1]]]]]]
      [= $s [$store:open 'mem://flat75']]
      [= $j [$journal:attach $s 'tenant-1' {declare: [adapter-stream stream='vendor/records' rung=':snapshot-diff' writer='service:vendor-sync']}]]
      [= $b [$audit:bind $j {tenant: 'tenant-1'}]]
      [= $h [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $j $s]]
      [= $sy [$sync:open $h 'vendor/api' {stream: 'vendor/records'}]]
      [= $r1 [$sync:run $sy]]
      [= $m0 [$prof-mem-snapshot]]
      [= $r2 [$sync:run $sy]]
      [= $m1 [$prof-mem-snapshot]]
      [= $out [?for [in $r ($r1, $r2)]
                [yield [?match $r [case [err] [$concat 'RUN err ' [$string $r@code]]]
                         [else [?str 'RUN status={$r@status} records={$r@records} {[?for [in $k $r/counts] [yield [$cx:serialize $k]]]}']]]]]]
  [?do [?to-sequence [?for [in $l $out] [yield [$env:write-line $l]]]]
       [$env:write-line [?str 'ALLOC {[- $m1@gc-bytes-allocated-total $m0@gc-bytes-allocated-total]}']]]]
"

// fl_second — the program at n records: its output, and the bytes allocated
// across the second run (-1 when the output carries no ALLOC line).
fn fl_second(lib string, n int) (string, i64) {
	dir := os.join_path(os.temp_dir(), 'cx-flat-${n}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('index-flat: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, fl_mock) or { panic(err) }
	mut srv := os.new_process('/bin/sh')
	srv.set_args(['-c', 'exec python3 "${py}" "${pf}" ${n} >"${dir}/srv.log" 2>&1'])
	srv.run()
	testenv.reap_with_parent(srv.pid.str())
	mut port := ''
	for _ in 0 .. 200 {
		time.sleep(50 * time.millisecond)
		port = (os.read_file(pf) or { '' }).trim_space()
		if port != '' {
			break
		}
	}
	assert port != '', 'index-flat: the http mock never wrote its port'
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, fl_program.replace('@LIB@', lib).replace('@PORT@', port)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${fl_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	mut alloc := i64(-1)
	for l in r.output.split_into_lines() {
		if l.starts_with('ALLOC ') {
			alloc = l[6..].trim_space().i64()
		}
	}
	return r.output, alloc
}

fn test_75_flat_001_a_suppressed_second_run_grows_with_its_records() {
	if !os.exists(fl_cx()) {
		eprintln('skip: no cx binary at ${fl_cx()}')
		return
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-flat-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'sync.cx')
	os.write_file(lib, fl_src()) or { panic(err) }
	mut allocs := []i64{}
	for n in [2400, 12000] {
		out, alloc := fl_second(lib, n)
		// the answers: the first run creates every record, the second
		// suppresses every one (no create, no change) and completes.
		assert out.contains('RUN status=complete records=${n} [counts create=${n} change=0 delete=0 refused=0]'), 'index-flat: the first run at ${n} creates ${n}: ${out}'
		assert out.contains('RUN status=complete records=${n} [counts create=0 change=0 delete=0 refused=0]'), 'index-flat: the second run at ${n} suppresses every record: ${out}'
		assert alloc > 0, 'index-flat: no gc-bytes-allocated-total read at ${n} (a cx whose prof-mem-snapshot carries it is needed): ${out}'
		allocs << alloc
	}
	ratio := f64(allocs[1]) / f64(allocs[0])
	println('index-flat: the second run allocates ${allocs[0]} B at 2,400 and ${allocs[1]} B at 12,000 = ${ratio:.2f}x (bar 5.3x)')
	assert ratio <= 5.3, 'index-flat: a suppressed second run at 12,000 allocates ${ratio:.2f}x what it does at 2,400 (bar 5.3x for 5x the records): it walks the index once a record'
}
