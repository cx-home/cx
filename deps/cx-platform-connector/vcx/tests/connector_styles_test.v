module main

import os
import testenv
import time

// connector_styles_test.v — RULED: SPEC-1 (3): three kind=http paging styles
// (https://github.com/cx-home/cx-platform-connector/issues/71; the DESIGN:
// https://github.com/cx-home/cx-platform-connector/issues/71#issuecomment-7506163696).
//
//   next-url       path= names a body field holding the next page's URL or
//                  path; a URL that leaves the gateway's origin is refused
//                  CXER6320.
//   body-cursor    path= names the response's cursor, into= the pointer in the
//                  request BODY it goes to (POST verbs).
//   header-cursor  header= names the response header carrying the cursor,
//                  param= the query parameter it goes into.
// The stop rule is unchanged (absent / empty / cycle / max-pages).
//
// The vendor shapes the sample connector met, 12,000 records each, against a
// python3 mock on an OS-chosen loopback port that counts every page request
// by its continuation: Salesforce REST query (nextRecordsUrl, a path),
// Microsoft Graph (@odata.nextLink, an absolute URL), Gong's POST-body cursor
// (records.cursor -> the body's cursor), Salesforce Bulk 2.0's Sforce-Locator
// header (-> ?locator=). Each walk answers [walked … rows=12000], each page
// is requested ONCE and handed to $fn once — none handed twice.
//
// CX_CONNECTOR_LIB / CONNECTOR_CX run it by path against an unbuilt
// connector.cx (unset in every lane). Skipped (named) without python3 / curl.

fn sty_cx() string {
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

fn sty_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

fn sty_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

// /stats: {"req": {"<route>:<continuation>": count}, "foreign": requests whose
// Host is not 127.0.0.1, "nofilter": Gong bodies that lost their filter}.
const sty_mock = r'
import sys, json, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; TOTAL = 12000
L = threading.Lock()
ST = {"req": {}, "foreign": 0, "nofilter": 0}
def recs(k, per):
    lo = k * per
    return [{"Id": "r-%05d" % i, "Name": "record %d" % i} for i in range(lo, min(lo + per, TOTAL))]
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
    def count(self, key):
        with L:
            ST["req"][key] = ST["req"].get(key, 0) + 1
            if not (self.headers.get("Host") or "").startswith("127.0.0.1"):
                ST["foreign"] += 1
    def do_GET(self):
        u = urlparse(self.path); q = parse_qs(u.query); port = self.server.server_address[1]
        if u.path == "/stats":
            with L:
                return self.out(200, json.dumps(ST, sort_keys=True))
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        if u.path.startswith("/services/data/v59.0/query"):
            tail = u.path[len("/services/data/v59.0/query"):]
            k = int(tail.split("-")[-1]) // 2000 if tail.startswith("/01gX") else 0
            self.count("sf:%d" % k)
            body = {"totalSize": TOTAL, "done": (k + 1) * 2000 >= TOTAL, "records": recs(k, 2000)}
            if (k + 1) * 2000 < TOTAL:
                body["nextRecordsUrl"] = "/services/data/v59.0/query/01gX0000002HU6K-%d" % ((k + 1) * 2000)
            return self.out(200, json.dumps(body))
        if u.path == "/v1.0/users":
            k = int(q.get("$skiptoken", ["0"])[0])
            self.count("graph:%d" % k)
            body = {"value": recs(k, 2000)}
            if (k + 1) * 2000 < TOTAL:
                host = "localhost" if q.get("away", ["0"])[0] == "1" else "127.0.0.1"
                body["@odata.nextLink"] = "http://%s:%d/v1.0/users?$skiptoken=%d" % (host, port, k + 1) + ("&away=1" if host == "localhost" else "")
            return self.out(200, json.dumps(body))
        if u.path.startswith("/services/data/v59.0/jobs/query/750X/results"):
            loc = q.get("locator", [""])[0]
            k = int(loc[3:]) if loc.startswith("loc") else 0
            self.count("bulk:%d" % k)
            hdr = {}
            if (k + 1) * 2000 < TOTAL:
                hdr["Sforce-Locator"] = "loc%d" % (k + 1)
            return self.out(200, json.dumps({"records": recs(k, 2000)}), hdr)
        return self.out(404, "{\"error\":\"not found\"}")
    def do_POST(self):
        u = urlparse(self.path)
        n = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(n) if n else b"{}"
        if u.path == "/v2/calls/extensive":
            try:
                b = json.loads(raw)
            except Exception:
                b = {}
            if not isinstance(b, dict) or "filter" not in b:
                with L:
                    ST["nofilter"] += 1
            c = b.get("cursor", "") if isinstance(b, dict) else ""
            k = int(c[3:]) if isinstance(c, str) and c.startswith("cur") else 0
            self.count("gong:%d" % k)
            body = {"requestId": "q%d" % k, "records": {"totalRecords": TOTAL, "currentPageSize": 1000, "currentPageNumber": k}, "calls": recs(k, 1000)}
            if (k + 1) * 1000 < TOTAL:
                body["records"]["cursor"] = "cur%d" % (k + 1)
            return self.out(200, json.dumps(body))
        return self.out(404, "{\"error\":\"not found\"}")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

// The Gong request body the verb's body-slot carries (the cursor goes in at /cursor).
const sty_filter = '{"filter":{"fromDateTime":"2026-01-01T00:00:00Z"}}'

// argv: mode (sf | graph | away | gong | gonggw | gongbad | bulk).
const sty_program = r"
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env']
[?let [= $mode [$nth [$env:argv] 2]]
      [= $f [feature name=vendor version='1'
              [nouns [noun name=record [field name=id type=text]]]
              [verbs
                [verb name=sf-query effect=observe via=api path='/services/data/v59.0/query'
                  [summary 'A SOQL query, its pages by nextRecordsUrl.'] [intent [do :sf-query [q]]] [reads record]
                  [paginate style=next-url max-pages=100 path='/nextRecordsUrl']]
                [verb name=graph-users effect=observe via=api path='/v1.0/users'
                  [summary 'The users, their pages by @odata.nextLink.'] [intent [do :graph-users [away]]] [reads record]
                  [paginate style=next-url max-pages=100 path='/@odata.nextLink']]
                [verb name=gong-calls effect=observe via=api path='/v2/calls/extensive' body-slot=filter
                  [summary 'The calls, a POST whose body carries the cursor.'] [intent [do :gong-calls [filter]]] [reads record]
                  [paginate style=body-cursor max-pages=100 path='/records/cursor' into='/cursor']]
                [verb name=bulk-results effect=observe via=api path='/services/data/v59.0/jobs/query/750X/results'
                  [summary 'A Bulk 2.0 result set, its pages by the Sforce-Locator header.'] [intent [do :bulk-results [maxRecords]]] [reads record]
                  [paginate style=header-cursor max-pages=100 header='Sforce-Locator' param=locator]]
                [verb name=gong-calls-gw effect=observe via=api path='/v2/calls/extensive' body-slot=filter
                  [summary 'The calls, walked by the GATEWAY default [paginate].'] [intent [do :gong-calls-gw [filter]]] [reads record]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='vendor'
                        [paginate style=body-cursor max-pages=100 path='/records/cursor' into='/cursor']]]]]
      [= $j [$journal:open 'mem://styles71/audit' 'tenant-1']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=styles
                [runtime
                  [connectors
                    [connector feature=vendor
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                      [tenant name=tenant-1]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-1'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'vendor' {tenant: 'tenant-1'}]]
      [= $fn [?fn ($page) [$env:write-line 'FN']]]
      [= $w [?match $mode
              [case 'sf' [$connector:walk-each $c 'vendor/sf-query' [do 'vendor/sf-query' [q 'SELECT Id, Name FROM Account']] $fn]]
              [case 'graph' [$connector:walk-each $c 'vendor/graph-users' [do 'vendor/graph-users' [away '0']] $fn]]
              [case 'away' [$connector:walk-each $c 'vendor/graph-users' [do 'vendor/graph-users' [away '1']] $fn]]
              [case 'gong' [$connector:walk-each $c 'vendor/gong-calls' [do 'vendor/gong-calls' [filter '@FILTER@']] $fn]]
              [case 'gonggw' [$connector:walk-each $c 'vendor/gong-calls-gw' [do 'vendor/gong-calls-gw' [filter '@FILTER@']] $fn]]
              [case 'gongbad' [$connector:walk-each $c 'vendor/gong-calls' [do 'vendor/gong-calls' [filter '[1,2]']] $fn]]
              [else [$connector:walk-each $c 'vendor/bulk-results' [do 'vendor/bulk-results' [maxRecords '2000']] $fn]]]]
  [$env:write-line [?match $w
    [case [err @code=$ec] [$concat 'WALK err code=' [$concat [$string $ec] [$concat ' message=' [$string [?else $w@message '']]]]]]
    [else [?str 'WALK {[$name $w]} pages={$w@pages} rows={$w@rows}']]]]]
"

struct StyRun {
	walk  string
	fns   int
	stats string
	out   string
}

fn sty_drive(mode string) StyRun {
	dir := os.join_path(os.temp_dir(), 'cx-conn-styles-${mode}-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mock := os.join_path(dir, 'mock.py')
	portfile := os.join_path(dir, 'port')
	os.write_file(mock, sty_mock) or { panic(err) }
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
	prog := os.join_path(dir, 'styles.cx')
	os.write_file(prog, sty_program.replace('@LIB@', sty_lib()).replace('@PORT@', port).replace('@FILTER@',
		sty_filter)) or {
		panic(err)
	}
	r := os.execute('${sty_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random --allow-net=127.0.0.1:${port} ${prog} ${mode} 2>&1')
	mut walk := ''
	for l in r.output.split_into_lines() {
		if l.starts_with('WALK ') {
			walk = l
		}
	}
	st := os.execute('curl -s -m 5 http://127.0.0.1:${port}/stats').output.trim_space()
	os.execute('curl -s -m 2 http://127.0.0.1:${port}/quit')
	return StyRun{
		walk:  walk
		fns:   r.output.count('FN\n')
		stats: st
		out:   'exit ${r.exit_code}: ${r.output}'
	}
}

// sty_each_once — every one of `pages` continuations of `route` was requested
// exactly once.
fn sty_each_once(stats string, route string, pages int) string {
	for k in 0 .. pages {
		key := '"${route}:${k}": '
		if !stats.contains(key) {
			return 'page ${k + 1} (${route}:${k}) never requested'
		}
		n := stats.all_after(key).all_before(',').all_before('}').int()
		if n != 1 {
			return 'page ${k + 1} (${route}:${k}) requested ${n} times'
		}
	}
	return ''
}

fn sty_assert_whole(r StyRun, route string, pages int, what string) {
	assert r.walk.starts_with('WALK walked') && r.walk.contains('rows=12000'), 'cx-platform-connector#71 (RULED: SPEC-1 (3)): ${what} walks all 12,000 records: ${r.walk} ${r.out}'
	once := sty_each_once(r.stats, route, pages)
	assert once == '', 'cx-platform-connector#71: ${what}: ${once} — each page is requested once: ${r.stats}'
	assert r.fns == pages, 'cx-platform-connector#71: ${what}: \$fn was handed ${r.fns} pages, not ${pages} — none twice'
}

fn test_71_next_url_salesforce_next_records_url_walks_12000_records() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	sty_assert_whole(sty_drive('sf'), 'sf', 6, 'style=next-url over Salesforce nextRecordsUrl (a path)')
}

fn test_71_next_url_graph_odata_next_link_walks_12000_records() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	sty_assert_whole(sty_drive('graph'), 'graph', 6, 'style=next-url over Microsoft Graph @odata.nextLink (an absolute URL)')
}

fn test_71_next_url_that_leaves_the_gateways_origin_is_refused_cxer6320() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := sty_drive('away')
	assert r.walk.contains('WALK err code=cx-err:CXER6320'), 'cx-platform-connector#71 (RULED: SPEC-1 (3)): a next-url naming another origin (localhost, not the binding\'s 127.0.0.1) is refused CXER6320: ${r.walk} ${r.out}'
	assert r.stats.contains('"foreign": 0'), 'the off-origin URL is never requested: ${r.stats}'
	assert r.stats.contains('"graph:0": 1') && !r.stats.contains('"graph:1"'), 'only page 1 was read: ${r.stats}'
}

fn test_71_body_cursor_gong_post_walks_12000_records() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := sty_drive('gong')
	sty_assert_whole(r, 'gong', 12, 'style=body-cursor over Gong POST /v2/calls/extensive (records.cursor -> the body\'s cursor)')
	assert r.stats.contains('"nofilter": 0'), 'cx-platform-connector#71: every page\'s body keeps the verb\'s filter beside the cursor: ${r.stats}'
}

fn test_71_header_cursor_sforce_locator_walks_12000_records() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	sty_assert_whole(sty_drive('bulk'), 'bulk', 6, 'style=header-cursor over Salesforce Bulk 2.0 Sforce-Locator (-> ?locator=)')
}

// The [paginate] a verb walks is its own, else its GATEWAY's default (§2.2): a
// gateway-level style=body-cursor makes a verb with no method= a POST too, its
// cursor in the body (RULED: SPEC-1 (3); JUDGED design-connector45h 04:15).
fn test_71_body_cursor_on_the_gateway_default_posts_too() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := sty_drive('gonggw')
	sty_assert_whole(r, 'gong', 12, 'a gateway-default style=body-cursor over Gong POST /v2/calls/extensive')
	assert r.stats.contains('"nofilter": 0'), 'cx-platform-connector#71: every page\'s body keeps the verb\'s filter beside the cursor: ${r.stats}'
}

// A body-cursor request body that is not a JSON object (here the array [1,2])
// has no member to put the cursor in: the continuation is refused CXER6301
// naming the body and page 2 is never requested — never rewritten to {} +
// cursor (https://github.com/cx-home/cx-platform-connector/issues/82).
fn test_82_body_cursor_over_a_body_that_is_not_an_object_is_refused_cxer6304() {
	if !sty_tools() {
		eprintln('SKIP: python3 or curl not available')
		return
	}
	r := sty_drive('gongbad')
	assert r.walk.contains('WALK err code=cx-err:CXER6301'), 'cx-platform-connector#82: a body-cursor walk whose body is [1,2] is refused CXER6301: ${r.walk} ${r.out}'
	assert r.stats.contains('"gong:0": 1') && !r.stats.contains('"gong:1"'), 'cx-platform-connector#82: page 2 is never requested: ${r.stats}'
}
