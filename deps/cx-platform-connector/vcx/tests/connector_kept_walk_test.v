module main

import os
import testenv
import time

// connector_kept_walk_test.v — the PIN for cx-platform-connector#58's kept
// page loop (RULED design-connector45j 08:13 / JUDGED 08:22 (4)): a walk
// decides once what does not change between its pages, and every answer a
// served kind=http walk-each gives stays exactly what it was. Green on trunk
// 18c2f58 BEFORE the cut, unchanged after it.
//
// connector-58-kept-001  three cursor pages of two rows, against a python3
//   mock on an OS-chosen loopback port:
//   (a) plain           $fn gets pages 1..3 (status, rows, the resume token of
//                       pages 1 and 2 — the next walk-state — none on the last); the answer is
//                       [walked pages=3 rows=6]; ONE audit record:
//                       decision=:announced, attempts=3 pages=3, the last
//                       page's status=200 bytes=156.
//   (b) 429 on page 2   the gateway's [retry] re-sends it inside the walk:
//                       the same pages and answer, attempts=4.
//   (c) max-pages=2     $fn gets pages 1..2, the answer is CXER6302 with
//                       pages=2 (the bound stop), never [walked].
//
// CX_CONNECTOR_LIB / CONNECTOR_CX run it by path against an unbuilt
// connector.cx (unset in every lane). Skipped (named) without python3.
//
// What a handle keeps between calls, and what still runs every page, is
// connector.md §3.1 (cx-platform-connector 3209581; RULING (DISPATCHER,
// DECIDE-1) 09:12 ET 12-08 (2): cited by P1's tests).

fn kw_cx() string {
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

fn kw_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

const kw_mock = r'
import json, sys, os, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
threading.Timer(60, lambda: os._exit(0)).start()
pf, mode = sys.argv[1], sys.argv[2]
pages = {"": ("c2", ["r1", "r2"]), "c2": ("c3", ["r3", "r4"]), "c3": (None, ["r5", "r6"])}
tries = {}
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        cur = q.get("cursor", [""])[0]
        tries[cur] = tries.get(cur, 0) + 1
        if mode == "r429" and cur == "c2" and tries[cur] == 1:
            b = b"{\"error\":\"slow down\"}"
            self.send_response(429)
            self.send_header("Retry-After", "0")
        elif cur not in pages:
            b = b"{\"error\":\"bad cursor\"}"
            self.send_response(400)
        else:
            nx, ids = pages[cur]
            b = json.dumps({"data": [{"id": i} for i in ids], "next": nx}).encode()
            self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(pf, "w").write(str(s.server_address[1]))
s.serve_forever()
'

const kw_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/json']
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=rows version='1'
              [nouns [noun name=row [field name=id type=text]]]
              [verbs [verb name=list-rows effect=observe via=api path='/rows'
                       [summary 'Read the rows, two a page, by cursor.']
                       [intent [do :list-rows]] [reads row]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff
                        [paginate style=cursor max-pages=@MP@ path='/next' param=cursor]]]]]
      [= $j [$journal:open 'mem://kept58/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=rows
                [runtime
                  [connectors
                    [connector feature=rows
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=2 delay=10ms backoff=exponential jitter=none]]
                      [tenant name=tenant-17]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'rows' {tenant: 'tenant-17'}]]
      [= $w [$connector:walk-each $c 'rows/list-rows' [do 'rows/list-rows']
              [?fn ($page)
                [?let [= $b [$first [?to-sequence [?for [in $n $page/body/node()] [yield $n]]]]]
                      [= $d [$json:parse [$bytes-to-string-utf8-lossy $b]]]
                      [= $ids [$str-join [?to-sequence [?for [in $r [$map-get $d 'data']] [yield [$map-get $r 'id']]]] ',']]
                  [$env:write-line [?str 'FN status={$page@status} ids={$ids} resume={[$string $page/resume@at]}']]]]]]
      [= $recs [?to-sequence [?for [in $e [$journal:since $j 0 'cx:audit']] [yield [$cx:serialize $e]]]]]
  [?do [$env:write-line [?str 'WALK {[$cx:serialize $w]}']]
       [?to-sequence [?for [in $r $recs] [yield [$env:write-line [?str 'REC {$r}']]]]]]]
"

fn kw_walk(tag string, mode string, max_pages int) string {
	dir := os.join_path(os.temp_dir(), 'cx-kw-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('kept-walk ${tag}: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, kw_mock) or { panic(err) }
	mut srv := os.new_process('/bin/sh')
	srv.set_args(['-c', 'exec python3 "${py}" "${pf}" ${mode} >"${dir}/srv.log" 2>&1'])
	srv.run()
	testenv.reap_with_parent(srv.pid.str())
	mut port := ''
	for _ in 0 .. 100 {
		time.sleep(50 * time.millisecond)
		port = (os.read_file(pf) or { '' }).trim_space()
		if port != '' {
			break
		}
	}
	assert port != '', 'kept-walk ${tag}: the http mock never wrote its port: ${os.read_file(os.join_path(dir,
		'srv.log')) or { '' }}'
	prog := os.join_path(dir, 'walk.cx')
	os.write_file(prog, kw_program.replace('@LIB@', kw_lib()).replace('@PORT@', port).replace('@MP@',
		max_pages.str())) or { panic(err) }
	r := os.execute('${kw_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	return r.output.replace('127.0.0.1:${port}', '127.0.0.1:PORT')
}

fn kw_tools() bool {
	if !os.exists(kw_cx()) {
		eprintln('skip: no cx binary at ${kw_cx()}')
		return false
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return false
	}
	return true
}

const kw_pages_lines = [
	'FN status=200 ids=r1,r2 resume=[walk-state page=2 cursor=c2\n  [request method=GET url=http://127.0.0.1:PORT/rows?cursor=c2',
	'FN status=200 ids=r3,r4 resume=[walk-state page=3 cursor=c3\n  [request method=GET url=http://127.0.0.1:PORT/rows?cursor=c3',
	'FN status=200 ids=r5,r6 resume=\n',
]

fn kw_assert_three_pages(out string, attempts int, what string) {
	assert out.count('FN ') == 3, '${what}: \$fn gets each of the three pages once: ${out}'
	for l in kw_pages_lines {
		assert out.contains(l), '${what}: a page handed to \$fn reads `${l}`: ${out}'
	}
	assert out.index(kw_pages_lines[0]) or { -1 } < out.index(kw_pages_lines[1]) or { -1 }
		&& out.index(kw_pages_lines[1]) or { -1 } < out.index(kw_pages_lines[2]) or { -1 }, '${what}: the pages reach \$fn in order: ${out}'
	assert out.contains('WALK [walked pages=3 rows=6]'), '${what}: the answer is [walked pages=3 rows=6]: ${out}'
	assert out.count('REC ') == 1, '${what}: ONE audit record for the walk: ${out}'
	assert out.contains('action=:outbound actor=service:rows-connector authority=binding:api/tenant-17 subject=http://127.0.0.1:PORT/rows decision=:announced'), '${what}: the record is the walk call, announced: ${out}'
	assert out.contains('[outbound gateway=api verb=list-rows attempts=${attempts} pages=3 tenant=tenant-17'), '${what}: the record counts attempts=${attempts} pages=3: ${out}'
	assert out.contains('[http method=GET status=200 bytes=156]'), '${what}: the record carries the last page status=200 bytes=156: ${out}'
}

fn test_58_kept_001_a_three_page_cursor_walk_answers_as_before() {
	if !kw_tools() {
		return
	}
	out := kw_walk('plain', 'plain', 5)
	kw_assert_three_pages(out, 3, 'connector-58-kept-001 (a)')
}

fn test_58_kept_001_a_429_on_page_two_is_re_sent_inside_the_walk() {
	if !kw_tools() {
		return
	}
	out := kw_walk('r429', 'r429', 5)
	kw_assert_three_pages(out, 4, 'connector-58-kept-001 (b)')
}

fn test_58_kept_001_max_pages_two_stops_with_the_bound_err() {
	if !kw_tools() {
		return
	}
	out := kw_walk('mp2', 'plain', 2)
	assert out.count('FN ') == 2, 'connector-58-kept-001 (c): \$fn gets pages 1..2 only: ${out}'
	assert out.contains(kw_pages_lines[0]), 'connector-58-kept-001 (c): page 1 as in (a): ${out}'
	assert out.contains('FN status=200 ids=r3,r4 resume=\n'), 'connector-58-kept-001 (c): page 2 is the last handed, no resume: ${out}'
	assert out.contains('[err code=cx-err:CXER6302 ') && out.contains(' pages=2]'), 'connector-58-kept-001 (c): the answer is CXER6302 pages=2: ${out}'
	assert !out.contains('WALK [walked'), 'connector-58-kept-001 (c): never [walked]: ${out}'
}
