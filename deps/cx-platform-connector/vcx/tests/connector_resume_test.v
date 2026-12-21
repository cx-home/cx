module main

import os
import testenv
import time

// connector_resume_test.v — RULED: SPEC-1 (4): a resume point on every
// walked page (https://github.com/cx-home/cx-platform-connector/issues/66;
// the DESIGN: https://github.com/cx-home/cx-platform-connector/issues/66#issuecomment-7506163308,
// the value's shape DESIGN-70 §4.6).
//
// Every page walk / walk-each yields carries [resume at=<opaque>] — the state
// of the NEXT request, for every style — and walk / walk-each take
// {from: <resume>} to start there. The case, for each style (cursor, offset,
// page, link on kind=http; the keyset cursor on kind=db): a first process
// walks 60 one-item pages and its caller stops after committing page 20 — it
// writes page 20's [resume] (serialized, as a caller persists it) and its
// $fn answers an err, which stops the walk before page 21 is requested
// (connector.md §3.2) — so the process ends at the page boundary a kill
// would leave. A SECOND process reads the value back and walks {from: …}: it
// reads 40 pages, re-reads 0 (the vendor mock counts every page request) and
// hands 0 twice ($fn sees pages 21-60 only).
//
// CX_CONNECTOR_LIB / CONNECTOR_CX run it by path against an unbuilt
// connector.cx (unset in every lane). Skipped (named) without python3 / curl.

fn rs_cx() string {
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

fn rs_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

fn rs_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

// The vendor: 60 one-item pages in each http style; /stats = the requests per
// style per item number ("c": {"1": 1, ...}).
const rs_mock = r'
import sys, json, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; N = 60
L = threading.Lock()
REQ = {"c": {}, "p": {}, "o": {}, "l": {}}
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
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query)
        if u.path == "/stats":
            with L:
                return self.out(200, json.dumps(REQ, sort_keys=True))
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        s = u.path.strip("/")
        if s not in REQ:
            return self.out(404, "{\"error\":\"not found\"}")
        if s == "c":
            c = q.get("cursor", [""])[0]; k = int(c[4:]) if c.startswith("cur-") else 1
        elif s == "p":
            k = int(q.get("page", ["1"])[0])
        elif s == "o":
            k = int(q.get("offset", ["0"])[0]) + 1
        else:
            k = int(q.get("k", ["1"])[0])
        with L:
            REQ[s][str(k)] = REQ[s].get(str(k), 0) + 1
        items = [{"id": "i-%04d" % k}] if k <= N else []
        body = {"items": items}; hdr = {}
        if s == "c" and k < N:
            body["next_cursor"] = "cur-%04d" % (k + 1)
        if s == "l" and k < N:
            hdr["Link"] = "<http://127.0.0.1:%d/l?k=%d>; rel=\"next\"" % (self.server.server_address[1], k + 1)
        return self.out(200, json.dumps(body), hdr)
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

// argv: style (cursor | page | offset | link | db), phase (first | resume |
// badfrom: {from:} a value that is no resume | awayfrom: page 20's value with
// its at= edited from 127.0.0.1 onto localhost),
// the state directory. The first phase writes page n's [resume] to
// <dir>/resume.cx and stops after page 20; the resume phase walks from it.
const rs_program = r"
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env']
[?lib 'cx-stdlib/io']
[?let [= $style [$nth [$env:argv] 2]]
      [= $phase [$nth [$env:argv] 3]]
      [= $dir [$nth [$env:argv] 4]]
      [= $rf [$concat $dir '/resume.cx']]
      [= $cf [$concat $dir [$concat '/count-' $phase]]]
      [= $src [$concat $dir '/src.db']]
      [= $isdb [= $style 'db']]
      [= $seed [?if $isdb
                 [then [?let [= $h [$sql-open [$concat 'sqlite://' $src]]]
                             [= $mk [$sql-exec $h 'CREATE TABLE IF NOT EXISTS src (id INTEGER PRIMARY KEY, k INTEGER)']]
                             [= $ins [?for [in $i [$range 1 60]] [yield [$sql-exec $h 'INSERT OR REPLACE INTO src VALUES (?, ?)' $i $i]]]]
                         [$sql-close $h]]]
                 [else null]]]
      [= $vpath [?match $style [case 'cursor' '/c'] [case 'page' '/p'] [case 'offset' '/o'] [else '/l']]]
      [= $pg [?match $style
               [case 'cursor' [paginate style=cursor max-pages=100 path='/next_cursor' param=cursor]]
               [case 'page' [paginate style=page max-pages=100 param=page start=1 size-param=per-page size=1]]
               [case 'offset' [paginate style=offset max-pages=100 param=offset size-param=limit size=1]]
               [else [paginate style=link max-pages=100]]]]
      [= $f [?if $isdb
              [then [feature name=vendor version='1'
                      [nouns [noun name=row [field name=id type=int]]]
                      [verbs [verb name=list-rows effect=observe via=src statement=list-rows target='main.src'
                               [summary 'Read the source table by key, one row a page.']
                               [intent [do :list-rows [after]]] [reads row]]]
                      [source [gateway name=src kind=db backend=sqlite isolation=serializable schema=main rung=snapshot-diff
                                [paginate style=cursor max-pages=100 path=id param=after size=1]
                                [statement name=list-rows op=read sql='SELECT id, k FROM src WHERE id > :after ORDER BY id LIMIT 1']]]]]
              [else [feature name=vendor version='1'
                      [nouns [noun name=row [field name=id type=text]]]
                      [verbs [verb name=list-rows effect=observe via=api path=$vpath
                               [summary 'Read the items, one a page.']
                               [intent [do :list-rows]] [reads row] $pg]]
                      [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='items']]]]]]
      [= $j [$journal:open 'mem://resume66/audit' 'tenant-1']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [?if $isdb
                [then [deployment name=vendor
                        [runtime
                          [secrets [provider name=copy kind=env]]
                          [authz tenant=tenant-1
                            [delegation d-copy [tenant tenant-1] [from [principal copy-operator]] [to [module 'cx-platform/connector']]
                              [capabilities [secrets:resolve]] [over 'handle:copy'] [assurance :t1] [signature s]]]
                          [connectors
                            [connector feature=vendor
                              [gateway name=src schema=main [retry max=1 delay=10ms backoff=exponential jitter=none]]
                              [tenant name=tenant-1 [credential gateway=src handle='handle:copy/src-url']]]]]]]
                [else [deployment name=vendor
                        [runtime
                          [connectors
                            [connector feature=vendor
                              [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                              [tenant name=tenant-1]]]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-1'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'vendor' {tenant: 'tenant-1'}]]
      [= $intent [?if $isdb [then [do 'vendor/list-rows' [after '0']]] [else [do 'vendor/list-rows']]]]
      [= $fn [?fn ($page)
               [?let [= $a [$io:append-file $cf 'p']]
                     [= $n [$str-length-bytes [$io:read-file $cf]]]
                     [= $ids [$str-join [?to-sequence [?for [in $r $page/rows/row] [yield [$string $r/id]]]] ',']]
                     [= $r [$first [?for [in $x $page/resume] [yield $x]]]]
                     [= $w [?if [$present $r] [then [$io:write-file $rf [$cx:serialize $r]]] [else [$io:write-file $rf '']]]]
                     [= $l [$env:write-line [$concat 'FN ' $ids]]]
                 [?if [and [= $phase 'first'] [= $n 20]] [then [err code='stop-after-20' message='the caller stops after committing page 20']] [else null]]]]]
      [= $w [?if [= $phase 'first']
              [then [$connector:walk-each $c 'vendor/list-rows' $intent $fn]]
              [else [?let [= $txt [?if [= $phase 'awayfrom'] [then [$str-replace [$io:read-file $rf] '127.0.0.1' 'localhost']] [else [$io:read-file $rf]]]]
                          [= $from [?if [= $phase 'badfrom'] [then 'not a resume value'] [else [$first [?for [in $x [$cx:parse $txt]//resume] [yield $x]]]]]]
                      [$connector:walk-each $c 'vendor/list-rows' $intent $fn {from: $from}]]]]]
  [$env:write-line [?match $w
    [case [err @code=$ec] [$concat 'WALK err code=' [$string $ec]]]
    [else [?str 'WALK {[$name $w]} pages={$w@pages} rows={$w@rows}']]]]]
"

// rs_counts — the mock's request count per item number for one style.
fn rs_counts(stats string, key string) map[int]int {
	mut m := map[int]int{}
	body := stats.all_after('"${key}": {').all_before('}')
	for kv in body.split(',') {
		if kv.trim_space() == '' {
			continue
		}
		k := kv.all_before(':').trim_space().trim('"').int()
		m[k] = kv.all_after(':').trim_space().int()
	}
	return m
}

fn rs_case(style string) {
	dir := os.join_path(os.temp_dir(), 'cx-conn-resume-${style}-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mock := os.join_path(dir, 'mock.py')
	portfile := os.join_path(dir, 'port')
	os.write_file(mock, rs_mock) or { panic(err) }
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
	prog := os.join_path(dir, 'prog.cx')
	os.write_file(prog, rs_program.replace('@LIB@', rs_lib()).replace('@PORT@', port)) or {
		panic(err)
	}
	cmd := 'SRC_URL=sqlite://${dir}/src.db ${rs_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random --allow-net=127.0.0.1:${port} ${prog} ${style}'
	one := os.execute('${cmd} first ${dir} 2>&1').output
	saved := os.read_file(os.join_path(dir, 'resume.cx')) or { '' }
	assert one.count('FN ') == 20 && one.contains('WALK err code=stop-after-20'), 'the first process walks 20 pages and its caller stops (${style}): ${one}'
	assert saved.contains('[resume') && saved.contains('at='), 'cx-platform-connector#66 (RULED: SPEC-1 (4)): page 20 of a ${style} walk carries [resume at=<opaque>] (DESIGN-70 §4.6 shape): saved=${saved} ${one}'
	two := os.execute('${cmd} resume ${dir} 2>&1').output
	// A page / offset / keyset walk has no ABSENT signal: it ends on page 61,
	// the EMPTY page the stop rule reads (connector.md §2.2 (2)), which §3.2
	// step 2 yields like every page — an uninterrupted walk of this mock hands
	// it too. So the resumed walk hands the 40 pages after page 20 plus that
	// one terminal empty page (RULED design-connector45g 04:00 (a)).
	after := if style in ['page', 'offset', 'db'] { 41 } else { 40 }
	assert two.count('FN ') == after, 'cx-platform-connector#66: a ${style} walk resumed {from: page 20\'s [resume]} reads exactly the ${after} pages after it (40 with items, + the terminal empty page of a page / offset / db walk): ${two.count('FN ')} pages: ${two}'
	assert two.contains('WALK walked'), 'the resumed ${style} walk completes: ${two}'
	if style == 'db' {
		// only the pages that carry items: the terminal empty page has no id
		for l in two.split_into_lines().filter(it.starts_with('FN ') && it.all_after('FN ').trim_space() != '') {
			id := l.all_after('FN ').trim_space().int()
			assert id > 20, 'cx-platform-connector#66: the resumed db walk handed row ${id} again (page <= 20): ${two}'
		}
		ids := two.split_into_lines().filter(it.starts_with('FN ')).map(it.all_after('FN ').trim_space()).filter(it != '')
		assert ids.len == 40 && ids[0] == '21' && ids[39] == '60', 'the resumed db walk reads rows 21-60 in order: ${ids}'
	} else {
		st := os.execute('curl -s -m 5 http://127.0.0.1:${port}/stats').output.trim_space()
		key := style[..1]
		counts := rs_counts(st, key)
		for k in 1 .. 61 {
			assert counts[k] == 1, 'cx-platform-connector#66: page ${k} of the ${style} walk was requested ${counts[k]} time(s) over both processes — a resumed walk re-reads 0 and skips 0: ${st}'
		}
	}
	os.execute('curl -s -m 2 http://127.0.0.1:${port}/quit')
}

fn test_66_a_cursor_walk_resumes_from_page_20s_resume_value() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_case('cursor')
}

fn test_66_an_offset_walk_resumes_from_page_20s_resume_value() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_case('offset')
}

fn test_66_a_page_walk_resumes_from_page_20s_resume_value() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_case('page')
}

fn test_66_a_link_walk_resumes_from_page_20s_resume_value() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_case('link')
}

fn test_66_a_db_keyset_walk_resumes_from_page_20s_resume_value() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_case('db')
}

// rs_refused — §3.2's two refusals of {from:}: a value that does not parse to a
// walk-state refuses CXER6301, and a resume whose at= was edited onto another
// origin is confined beneath the walk's planned first request and refused
// CXER6319 — in both, NOTHING is sent: the mock's count after the refused walk
// is the first process's 20 (JUDGED design-connector45h 04:15).
fn rs_refused(phase string, code string) {
	dir := os.join_path(os.temp_dir(), 'cx-conn-resume-${phase}-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mock := os.join_path(dir, 'mock.py')
	portfile := os.join_path(dir, 'port')
	os.write_file(mock, rs_mock) or { panic(err) }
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
	prog := os.join_path(dir, 'prog.cx')
	os.write_file(prog, rs_program.replace('@LIB@', rs_lib()).replace('@PORT@', port)) or {
		panic(err)
	}
	cmd := '${rs_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random --allow-net=127.0.0.1:${port} ${prog} cursor'
	one := os.execute('${cmd} first ${dir} 2>&1').output
	assert one.count('FN ') == 20, 'the first process walks 20 pages: ${one}'
	two := os.execute('${cmd} ${phase} ${dir} 2>&1').output
	assert two.contains('WALK err code=${code}'), 'cx-platform-connector#66 (RULED: SPEC-1 (4)): a walk {from:} ${phase} is refused ${code}: ${two}'
	assert two.count('FN ') == 0, 'the refused walk hands no page: ${two}'
	st := os.execute('curl -s -m 5 http://127.0.0.1:${port}/stats').output.trim_space()
	counts := rs_counts(st, 'c')
	mut total := 0
	for _, v in counts {
		total += v
	}
	assert total == 20, 'cx-platform-connector#66: the refused {from:} walk sends NOTHING — the mock saw ${total} requests, not the first process\'s 20: ${st}'
	os.execute('curl -s -m 2 http://127.0.0.1:${port}/quit')
}

fn test_66_a_from_that_is_no_resume_value_is_refused_cxer6301_and_sends_nothing() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_refused('badfrom', 'cx-err:CXER6301')
}

fn test_66_a_resume_edited_onto_another_origin_is_refused_cxer6319_and_sends_nothing() {
	if !rs_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	rs_refused('awayfrom', 'cx-err:CXER6319')
}
