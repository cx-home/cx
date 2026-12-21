module main

import os
import testenv
import time

// connector_kept_walk_r7_test.v — rule R7 of the kept page loop
// (cx-platform-connector#58, DESIGN design-conn58a 08:54 section 2): every
// fast path of the walk page has a case that leaves it on page 2 or later. A
// kind=http cursor walk whose page 2 hands back a continuation the walk must
// refuse, or a page it must refuse, is read three ways — `walk` (the pages
// and then the err), `walk-each` (the err is its answer) and `walk-each`
// resumed `{from:}` page 1's resume value — and each answers exactly what
// trunk f8485d0 answers (expected values taken there, before the cut), with
// ONE audit record per call:
//   lf      a cursor carrying LF            CXER6311, pages=2 attempts=2
//   host    a cursor URL on another origin  CXER6319
//   cycle   page 2's cursor repeats         CXER6303
//   obj     the cursor path names an object CXER6304
//   items   page 2 over items-per-page=3    CXER6324
//   big     page 2 over body-bytes=1000     CXER6323, decision=:refused
//   empty3  page 3 empty, no next           [walked pages=3 rows=4]
//   plain   {from:} page 1's resume         pages 2..3, [walked pages=2 rows=4]
// connector-58-kept-002. CX_CONNECTOR_LIB / CONNECTOR_CX run it by path
// against an unbuilt connector.cx (unset in every lane). Skipped (named)
// without python3.

fn r7_cx() string {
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

fn r7_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

const r7_mock = r'# srv2.py <portfile> <mode> — 3 cursor pages of 2 rows; page 2 ("c2") varies by mode. Ends itself after 40 s.
import json, sys, os, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
threading.Timer(60, lambda: os._exit(0)).start()
pf, mode = sys.argv[1], sys.argv[2]
nx2 = {"lf": "c3\nX", "host": "http://evil.example:1/rows?cursor=c3", "cycle": "c2", "obj": {"a": 1}, "empty3": "c3"}.get(mode, "c3")
ids2 = ["r3", "r4", "r4b", "r4c", "r4d"] if mode == "items" else ["r3", "r4"]
pad2 = "x" * 3000 if mode == "big" else ""
pages = {"": ("c2", ["r1", "r2"], ""), "c2": (nx2, ids2, pad2), "c3": (None, [] if mode == "empty3" else ["r5", "r6"], "")}
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        cur = q.get("cursor", [""])[0]
        if cur not in pages:
            b = b"{\"error\":\"bad cursor\"}"; self.send_response(400)
        else:
            nx, ids, pad = pages[cur]
            d = {"data": [{"id": i} for i in ids], "next": nx}
            if pad: d["pad"] = pad
            b = json.dumps(d).encode(); self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(pf, "w").write(str(s.server_address[1]))
s.serve_forever()
'

const r7_program = r"[?lib 'cx-platform/journal' as=journal]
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
                        [paginate style=cursor max-pages=5 @MI@ path='/next' param=cursor]]]]]
      [= $j [$journal:open 'mem://edge58/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=rows
                [runtime
                  [connectors
                    [connector feature=rows
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=2 delay=10ms backoff=exponential jitter=none] @BOUNDS@]
                      [tenant name=tenant-17]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'rows' {tenant: 'tenant-17'}]]
      [= $show [?fn ($page)
                 [?let [= $b [$first [?to-sequence [?for [in $n $page/body/node()] [yield $n]]]]]
                       [= $d [$json:parse [$bytes-to-string-utf8-lossy $b]]]
                       [= $ids [$str-join [?to-sequence [?for [in $r [$map-get $d 'data']] [yield [$map-get $r 'id']]]] ',']]
                   [?str 'status={$page@status} ids={$ids} resume={[$string $page/resume@at]}']]]]
      [= $all [?match [$connector:walk $c 'rows/list-rows' [do 'rows/list-rows']] [case [err @code=$ec @message=$em] ([?str 'ERR {$ec} {$em}'])] [case $v $v]]]
      [= $w [?match [$connector:walk-each $c 'rows/list-rows' [do 'rows/list-rows'] [?fn ($page) [$env:write-line [?str 'FN {[$show $page]}']]]] [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']] [case $v $v]]]
      [= $p1 [?to-sequence [?for [in $x [?to-sequence $all]] [where [?match $x [case [response] true] [else false]]] [yield $x]]]]
      [= $from [?if [> [$count $p1] 0] [then [$first $p1]/resume] [else ()]]]
      [= $w2 [?if [> [$count [?to-sequence $from]] 0]
               [then [?match [$connector:walk-each $c 'rows/list-rows' [do 'rows/list-rows'] [?fn ($page) [$env:write-line [?str 'FROM {[$show $page]}']]] {from: [$first [?to-sequence $from]]}] [case [err @code=$ec @message=$em] [?str 'ERR {$ec} {$em}']] [case $v $v]]]
               [else 'no-from']]]
      [= $recs [?to-sequence [?for [in $e [$journal:since $j 0 'cx:audit']] [yield [$cx:serialize $e]]]]]
  [?do [?to-sequence [?for [in $x [?to-sequence $all]] [yield [$env:write-line [?str 'ALL {[?match $x [case [err @code=$ec @message=$em] [?str 'ERR-ITEM {$ec} {$em}']] [case [response] [$show $x]] [case $s::string $s] [else [$cx:serialize $x]]]}']]]]]
       [$env:write-line [?str 'WALK {[$cx:serialize $w]}']]
       [$env:write-line [?str 'W2 {[$cx:serialize $w2]}']]
       [?to-sequence [?for [in $r $recs] [yield [$env:write-line [?str 'REC {$r}']]]]]]]
"

fn r7_walk(mode string) string {
	return r7_walk_with(mode, '')
}

// r7_walk_with — the same walk with `extra` declared beside the binding's
// bounds (a tenant [limits] takes the walk off the no-limits lane).
fn r7_walk_with(mode string, extra string) string {
	dir := os.join_path(os.temp_dir(), 'cx-r7-${mode}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('kept-walk r7 ${mode}: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, r7_mock) or { panic(err) }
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
	assert port != '', 'kept-walk r7 ${mode}: the http mock never wrote its port'
	bounds := if mode == 'items' {
		'[bounds items-per-page=3]'
	} else if mode == 'big' {
		'[bounds body-bytes=1000]'
	} else {
		''
	}
	prog := os.join_path(dir, 'walk.cx')
	os.write_file(prog, r7_program.replace('@LIB@', r7_lib()).replace('@PORT@', port).replace('@MI@',
		'').replace('@BOUNDS@', bounds + ' ' + extra)) or { panic(err) }
	r := os.execute('${r7_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	return r.output.replace('127.0.0.1:${port}', '127.0.0.1:PORT')
}

fn r7_tools() bool {
	if !os.exists(r7_cx()) {
		eprintln('skip: no cx binary at ${r7_cx()}')
		return false
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return false
	}
	return true
}

const r7_page1 = 'status=200 ids=r1,r2 resume=[walk-state page=2 cursor=c2\n  [request method=GET url=http://127.0.0.1:PORT/rows?cursor=c2'

// r7_refused — page 2 is refused with `code`: walk hands page 1 then the err,
// walk-each hands page 1 to $fn and answers the err, the resumed walk-each
// answers it at once; three records, the two full walks pages=2 attempts=2,
// the resumed one pages=1 attempts=1, each decision=:<dec>.
fn r7_refused(mode string, code string, msg string, dec string) {
	if !r7_tools() {
		return
	}
	out := r7_walk(mode)
	what := 'connector-58-kept-002 ${mode}'
	assert out.count('FN ') == 1 && out.contains('FN ${r7_page1}'), '${what}: walk-each hands page 1 alone to \$fn: ${out}'
	assert out.count('FROM ') == 0, '${what}: the resumed walk-each hands nothing to \$fn: ${out}'
	assert out.contains('ALL ${r7_page1}') && out.contains('ALL ERR-ITEM ${code} ${msg}'), '${what}: walk answers page 1 and then the err ${code}: ${out}'
	assert out.contains('WALK ') && (out.all_after('WALK ').starts_with("'ERR ${code} ${msg}")
		|| out.all_after('WALK ').starts_with('"ERR ${code} ${msg}')),'${what}: walk-each answers ${code}: ${out}'
	assert out.all_after('W2 ').starts_with("'ERR ${code} ${msg}") || out.all_after('W2 ').starts_with('"ERR ${code} ${msg}'), '${what}: the resumed walk-each answers ${code}: ${out}'
	assert out.count('REC ') == 3, '${what}: ONE record per call: ${out}'
	assert out.count('decision=:${dec}') == 3, '${what}: each record decision=:${dec}: ${out}'
	assert out.count('[outbound gateway=api verb=list-rows attempts=2 pages=2 tenant=tenant-17') == 2, '${what}: walk and walk-each record pages=2 attempts=2: ${out}'
	assert out.count('[outbound gateway=api verb=list-rows attempts=1 pages=1 tenant=tenant-17') == 1, '${what}: the resumed walk records pages=1 attempts=1: ${out}'
}

fn test_58_kept_002_a_cursor_carrying_lf_on_page_two_is_refused() {
	r7_refused('lf', 'cx-err:CXER6311', 'E_CONNECTOR_HEADER_INJECTION: the cursor carries CR, LF or NUL', 'announced')
}

fn test_58_kept_002_a_cursor_url_on_another_origin_on_page_two_is_refused() {
	r7_refused('host', 'cx-err:CXER6319', 'E_CONNECTOR_HOST_ESCAPE: the cursor resolves onto http://evil.example:1, not the gateway', 'announced')
}

fn test_58_kept_002_a_repeated_cursor_on_page_two_is_a_cycle() {
	r7_refused('cycle', 'cx-err:CXER6303', 'E_CONNECTOR_WALK_CYCLE: the continuation c2 repeats', 'announced')
}

fn test_58_kept_002_a_cursor_path_naming_an_object_on_page_two_is_refused() {
	r7_refused('obj', 'cx-err:CXER6304', 'E_CONNECTOR_WALK_RESPONSE: the declared path= yields a node that is not a scalar', 'announced')
}

fn test_58_kept_002_page_two_over_the_item_bound_is_refused() {
	r7_refused('items', 'cx-err:CXER6324', 'E_CONNECTOR_PAGE_BOUND: the page carries 5 items, over the declared bound', 'announced')
}

fn test_58_kept_002_page_two_over_the_body_bound_is_refused() {
	if !r7_tools() {
		return
	}
	r7_refused('big', 'cx-err:CXER6323', 'E_CONNECTOR_BODY_BOUND: the response body is over the byte bound', 'refused')
	out := r7_walk('big')
	assert out.count('[http method=GET status=0 bytes=52]') == 2, 'connector-58-kept-002 big: the full walks record page 1 bytes=52, status=0: ${out}'
}

fn test_58_kept_002_an_empty_last_page_ends_the_walk() {
	if !r7_tools() {
		return
	}
	out := r7_walk('empty3')
	assert out.contains('FN status=200 ids= resume=\n') && out.count('FN ') == 3, 'connector-58-kept-002 empty3: page 3 (no items, no next) is handed on as the last page: ${out}'
	assert out.contains('WALK [walked pages=3 rows=4]') && out.contains('W2 [walked pages=2 rows=2]'), 'connector-58-kept-002 empty3: the walks count the rows before it: ${out}'
	assert out.count('ALL ') == 3, 'connector-58-kept-002 empty3: walk answers the three pages: ${out}'
}

fn test_58_kept_002_walk_each_resumed_from_page_one_reads_pages_two_and_three() {
	if !r7_tools() {
		return
	}
	out := r7_walk('plain')
	assert out.contains('FROM status=200 ids=r3,r4 resume=[walk-state page=3 cursor=c3') && out.contains('FROM status=200 ids=r5,r6 resume=\n') && out.count('FROM ') == 2, 'connector-58-kept-002 from: {from:} page 1 resume reads pages 2 and 3: ${out}'
	assert out.contains('W2 [walked pages=2 rows=4]'), 'connector-58-kept-002 from: [walked pages=2 rows=4]: ${out}'
	assert out.contains('WALK [walked pages=3 rows=6]') && out.count('ALL status=200') == 3, 'connector-58-kept-002 from: walk and walk-each read the three pages: ${out}'
	assert out.count('[outbound gateway=api verb=list-rows attempts=3 pages=3 tenant=tenant-17') == 2 && out.count('[outbound gateway=api verb=list-rows attempts=2 pages=2 tenant=tenant-17') == 1, 'connector-58-kept-002 from: the records count pages=3 / pages=3 / pages=2: ${out}'
	assert out.count('[http method=GET status=200 bytes=104]') == 1, 'connector-58-kept-002 from: the resumed record carries the last page bytes=104: ${out}'
}

// R1 (JUDGED design-connector45k 10:21 (3)): a walk whose binding declares a
// tenant [limits] is admitted and spent a page as the DESIGN's admit row says
// (not the no-limits lane), and decides each page's continuation by the same
// def — c--walk-step-cursor — as the no-limits walk: every one of the eight
// page-2 cases answers the pages, the errs and walk-each's answers exactly as
// the walk with no [limits] does (the records, read before, differ only by the
// window's facts, and are not compared here).
fn test_58_kept_002_a_walk_with_limits_answers_every_case_as_the_walk_without() {
	if !r7_tools() {
		return
	}
	for mode in ['lf', 'host', 'cycle', 'obj', 'items', 'big', 'empty3', 'plain'] {
		a := r7_walk(mode).all_before('REC ')
		b := r7_walk_with(mode, "[limits max=1000 per='60s' scope=tenant]").all_before('REC ')
		assert a.contains('WALK '), 'connector-58-kept-002 ${mode}: the walk with no [limits] answers: ${a}'
		assert a == b, 'connector-58-kept-002 ${mode}: a walk with a tenant [limits] answers as the walk without:\n--- no limits\n${a}\n--- limits\n${b}'
	}
}
