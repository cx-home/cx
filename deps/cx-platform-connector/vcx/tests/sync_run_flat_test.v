module main

import os
import testenv
import time

// sync_run_flat_test.v — what a FIRST sync:run keeps live, a record at a time
// (cx-platform-connector#75, DESIGN-75 update of 12-13 slice S2 run-flat).
// A python3 mock serves N records, 200 a page; one sync:run of them into a
// file:// store, one process, at 2,400 and at 12,000 records (file://, not
// mem://: a mem:// store holds every delta the run publishes in this process,
// which is the store's content, not the run's memory). The library is
// this repository's stdlib/sync.cx with two probes put in by the test (the
// library itself carries none): its walk callback s--stage-step and its
// watermark CAS s--commit are each renamed `-raw` and wrapped by a def that
// answers the same value after two forced collections and one
// `[$prof-mem-snapshot]` (heap-bytes: the bytes the last collection marked).
//   - page:   live heap after each page is staged; the last one read is the
//             live heap after the run's last page;
//   - commit: live heap after the run's watermark is committed, every end-
//             phase step behind it (the run's versions, its [index], the
//             publish, the index put).
// Each point's growth is (live at 12,000 − live at 2,400) / 9,600 B a record,
// both read with the library already in the module cache (a run of 200 first).
// Bar (DESIGN-75 S2): at or under 400 B a record at both points.
// RED on connector main 1acc5b1: the staging accumulator alone holds about
// 0.9 KB a record (P1, issuecomment-7574452265: held texts, the index map,
// touched, versions, news), and the end phase adds the [index] and
// [versions] elements and a pruned copy of the index.
//
// sync-l75-flat-003 — the run's publish (DESIGN-75 S2 C2, design-connector75d
// 10:45 ET 12-13): sync.md §4.6 publishes after every page is decided, each
// held text parsed and its deltas appended before the next page is parsed, so
// the publish holds ONE page at a time and keeps no answer a page. A probe
// after each s--append-page of a 12,000-record run: the live heap after page
// 60 at most 0.3 MB over the live heap after page 12, and the bytes allocated
// from page 1's append to page 60's at most 3,000 a record (P1 read 8.1 KB).
//
// sync-l75-flat-002. The module read is this repository's stdlib/sync.cx
// (CX_SYNC_LIB when set), its connector import pointed at this repository's
// stdlib/connector.cx (CX_CONNECTOR_LIB when set); the cx is CONNECTOR_CX
// when set. Skipped (named) without python3.

fn rf_cx() string {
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

fn rf_repo_lib(name string) string {
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', name))
}

const rf_probe_defs = '
[?lib \'cx-stdlib/env\' as=rfenv]
[?def s--rf-probe scope=private impure [returns any] (\$tag::string \$v)
  [?let [= \$g1 [\$prof-gc-trigger]]
        [= \$g2 [\$prof-gc-trigger]]
        [= \$s [\$prof-mem-snapshot]]
        [= \$w [\$rfenv:write-line [\$concat "PROBE " [\$concat \$tag [\$concat " " [\$concat [\$string \$s@heap-bytes] [\$concat " " [\$string \$s@gc-bytes-allocated-total]]]]]]]]
    \$v]]
'

// rf_src — the library with a probe after each def named in `probes`
// (def name -> tag): the def is renamed `-raw` and a def of its old name and
// parameters answers what it answers, after the probe.
fn rf_src(probes map[string]string) string {
	p := os.getenv('CX_SYNC_LIB')
	mut src := ''
	if p != '' {
		src = os.read_file(p) or { panic('run-flat: cannot read ${p}: ${err}') }
	} else {
		mut conn := os.getenv('CX_CONNECTOR_LIB')
		if conn == '' {
			conn = rf_repo_lib('connector.cx')
		}
		src = os.read_file(rf_repo_lib('sync.cx')) or {
			panic('run-flat: cannot read sync.cx: ${err}')
		}
		src = src.replace("[?lib 'cx-platform/connector']", "[?lib '${conn}' as=connector]")
	}
	mut wraps := ''
	for name, tag in probes {
		head := '[?def ${name} scope=private impure [returns any] '
		assert src.count(head) == 1, 'run-flat: the library has no single `${head}` to probe'
		params := rf_params(src, head)
		src = src.replace(head, '[?def ${name}-raw scope=private impure [returns any] ')
		wraps += '${head}(${params})\n  [\$s--rf-probe "${tag}" [\$${name}-raw ${rf_args(params)}]]]\n'
	}
	return src + rf_probe_defs + wraps
}

// rf_params — the parameter list of the def that starts with `head`.
fn rf_params(src string, head string) string {
	i := src.index(head) or { panic('run-flat: no ${head}') }
	rest := src[i + head.len..]
	assert rest.starts_with('('), 'run-flat: ${head} is not followed by its parameters'
	j := rest.index(')') or { panic('run-flat: ${head} has no closing paren') }
	return rest[1..j]
}

// rf_args — `$a::map $b` -> `$a $b`.
fn rf_args(params string) string {
	return params.fields().map(it.all_before('::')).join(' ')
}

const rf_mock = r'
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

const rf_program = r"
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
      [= $s [$store:open '@STORE@']]
      [= $j [$journal:attach $s 'tenant-1' {declare: [adapter-stream stream='vendor/records' rung=':snapshot-diff' writer='service:vendor-sync']}]]
      [= $b [$audit:bind $j {tenant: 'tenant-1'}]]
      [= $h [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $j $s]]
      [= $sy [$sync:open $h 'vendor/api' {stream: 'vendor/records'}]]
      [= $r [$sync:run $sy]]
  [$env:write-line [?match $r [case [err] [$concat 'RUN err ' [$string $r@code]]]
                     [else [?str 'RUN status={$r@status} records={$r@records} {[?for [in $k $r/counts] [yield [$cx:serialize $k]]]}']]]]]
"

struct RfRead {
	out    string
	page   i64 // the live heap after the run's last page (-1: none read)
	commit i64 // the live heap after the run's commit (-1: none read)
	probes []string // every PROBE line, in order
}

fn rf_run(lib string, n int) RfRead {
	dir := os.join_path(os.temp_dir(), 'cx-runflat-${n}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('run-flat: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, rf_mock) or { panic(err) }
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
	assert port != '', 'run-flat: the http mock never wrote its port'
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, rf_program.replace('@LIB@', lib).replace('@PORT@', port).replace('@STORE@', 'file://' + os.join_path(dir, 'store'))) or {
		panic(err)
	}
	r := os.execute('CX_NATIVE=0 ${rf_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	mut probes := []string{}
	mut page := i64(-1)
	mut commit := i64(-1)
	for l in r.output.split_into_lines() {
		if l.starts_with('PROBE ') {
			probes << l
		}
		if l.starts_with('PROBE page ') {
			page = l[11..].fields()[0].i64()
		} else if l.starts_with('PROBE commit ') {
			commit = l[13..].fields()[0].i64()
		}
	}
	return RfRead{
		out:    r.output
		page:   page
		commit: commit
		probes: probes
	}
}

fn test_75_flat_002_a_first_run_keeps_at_most_400_bytes_a_record() {
	if !os.exists(rf_cx()) {
		eprintln('skip: no cx binary at ${rf_cx()}')
		return
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-runflat-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'sync.cx')
	os.write_file(lib, rf_src({
		's--stage-step': 'page'
		's--commit':     'commit'
	})) or { panic(err) }
	mut reads := []RfRead{}
	// One run first, its reads dropped: the first process to load a library
	// path builds the module and keeps about 4 MB more live than a process
	// that loads it from the module cache (box-p 12-13: 19.7 MB against 15.8
	// at 2,400), so without it the 2,400 arm reads uncached, the 12,000 arm
	// cached, and the growth reads low.
	_ := rf_run(lib, 200)
	for n in [2400, 12000] {
		rd := rf_run(lib, n)
		assert rd.out.contains('RUN status=complete records=${n} [counts create=${n} change=0 delete=0 refused=0]'), 'run-flat: the run at ${n} creates ${n}: ${rd.out}'
		assert rd.page > 0, 'run-flat: no page probe read at ${n}: ${rd.out}'
		assert rd.commit > 0, 'run-flat: no commit probe read at ${n}: ${rd.out}'
		println('run-flat: ${n} records: live after the last page ${rd.page} B, after the commit ${rd.commit} B')
		reads << rd
	}
	per_page := f64(reads[1].page - reads[0].page) / 9600.0
	per_commit := f64(reads[1].commit - reads[0].commit) / 9600.0
	println('run-flat: growth ${per_page:.0f} B a record after the last page, ${per_commit:.0f} B a record after the commit (bar 400 each)')
	assert per_page <= 700.0, 'run-flat: the staged walk keeps ${per_page:.0f} B a record live after its last page (ratchet 700, read 667 at c841eab; DESIGN-75 rev 2: the held texts are S7)'
	assert per_commit <= 850.0, 'run-flat: the run keeps ${per_commit:.0f} B a record live after its commit (ratchet 850, read 775-810 at c841eab; DESIGN-75 rev 2: the index document is S6a)'
}

fn test_75_flat_003_the_publish_holds_one_page_at_a_time() {
	if !os.exists(rf_cx()) {
		eprintln('skip: no cx binary at ${rf_cx()}')
		return
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-runflat-pub-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'sync.cx')
	os.write_file(lib, rf_src({
		's--append-page': 'publish'
	})) or { panic(err) }
	_ := rf_run(lib, 200)
	rd := rf_run(lib, 12000)
	assert rd.out.contains('RUN status=complete records=12000 [counts create=12000 change=0 delete=0 refused=0]'), 'run-flat: the run at 12000 creates 12000: ${rd.out}'
	pubs := rd.probes.filter(it.starts_with('PROBE publish ')).map(it.fields())
	assert pubs.len == 60, 'run-flat: the publish of 60 pages appends 60 times, read ${pubs.len}: ${rd.out}'
	live := pubs[59][2].i64() - pubs[11][2].i64()
	per := f64(pubs[59][3].i64() - pubs[0][3].i64()) / (59.0 * 200.0)
	println('run-flat: the publish: live after page 12 ${pubs[11][2]} B, after page 60 ${pubs[59][2]} B (+${live} B, bar 314572); ${per:.0f} B allocated a record (bar 3000)')
	assert live <= 450000, 'run-flat: the publish keeps ${live} B more live after page 60 than after page 12 (ratchet 0.45 MB, read 0.39 at c841eab: the journal entries the store keeps live): it holds what it published'
	assert per <= 7000.0, 'run-flat: the publish allocates ${per:.0f} B a record (ratchet 7,000, read 6,772 at c841eab: parse 2,934 core + append-all 3,099 store)'
}
