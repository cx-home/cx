module main

import os
import testenv
import time

// connector_walk_budget_test.v — the BUDGET of a walk page
// (cx-platform-connector#58, DESIGN design-conn58a 08:54 section 3 C1, RULING
// (DISPATCHER, DECIDE-1) 09:12 (1)): what a page of a kind=http cursor
// walk-each costs in the kit, counted, not timed. The module is wrapped so that
// every private def (`c--*`) counts its calls and every
// `$session-token-get` / `$session-token-put` goes through a counted def; the
// same walk is run at 5 and at 25 pages against a python3 mock, and the
// difference over 20 pages is what ONE page costs. A page may make
//   at most 40 calls of the module's private defs,
//   at most 4 of them `c--attr` (an attribute read of a value the walk fixed is
//     a path step on K or W, rule R4),
//   at most 4 session-token calls.
// RED on 6682377 (233 / 46 / 7 a page), GREEN from cd29813 (39 / 1 / 4).
//
// connector-58-budget-001. The module read is CX_CONNECTOR_LIB when set, else
// this repository's stdlib/connector.cx. Skipped (named) without python3.
//
// What a handle keeps between calls, and what still runs every page, is
// connector.md §3.1 (cx-platform-connector 3209581; RULING (DISPATCHER,
// DECIDE-1) 09:12 ET 12-08 (2): cited by P1's tests).

fn wb_cx() string {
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

fn wb_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

// wb_wrap — the counted module: each `[?def c--<name> … ($a $b)]` whose header
// is one line of plain parameters becomes `c--<name>--raw`, and a def of the
// old name counts `N:c--<name>` and calls it. Counting is an effect, so every
// def becomes impure.
fn wb_wrap(src string) string {
	mut out := []string{}
	mut wrappers := []string{}
	body := src.replace('[\$session-token-get ', '[\$c--zz-stg ').replace('[\$session-token-put ',
		'[\$c--zz-stp ') +
		'\n[?def c--zz-stg scope=private impure [returns any] (\$a \$b)\n  [\$session-token-get \$a \$b]]\n[?def c--zz-stp scope=private impure [returns any] (\$a \$b \$c)\n  [\$session-token-put \$a \$b \$c]]\n'
	for ln in body.split('\n') {
		mut l := ln
		if l.starts_with('[?def ') {
			l = l.replace(' scope=private pure ', ' scope=private impure ').replace(' scope=public pure ',
				' scope=public impure ')
		}
		if !l.starts_with('[?def c--') || !l.trim_right(' ').ends_with(')') || !l.contains('(') {
			out << l
			continue
		}
		name := l.all_after('[?def ').all_before(' ')
		open := l.index('(') or { -1 }
		if open < 0 {
			out << l
			continue
		}
		mid := l[6 + name.len..open]
		params := l[open + 1..l.trim_right(' ').len - 1]
		toks := params.fields()
		mut names := []string{}
		mut plain := true
		for t in toks {
			if !t.starts_with('$') || t.contains('=') {
				plain = false
				break
			}
			names << t.all_before('::')
		}
		if !plain {
			out << l
			continue
		}
		out << '[?def ${name}--raw${mid}(${params})'
		mut cs := ['\$${name}--raw']
		cs << names
		call := cs.join(' ')
		wrappers << '[?def ${name}${mid}(${params})\n  [?let [= \$zz [\$prof-counter-inc "N:${name}"]] [${call}]]]'
	}
	return out.join('\n') + '\n' + wrappers.join('\n') + '\n'
}

const wb_mock = r'
import json, sys, os, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
threading.Timer(120, lambda: os._exit(0)).start()
pf, pages = sys.argv[1], int(sys.argv[2])
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        p = int(q.get("cursor", ["0"])[0])
        nx = str(p + 1) if p + 1 < pages else None
        b = json.dumps({"data": [{"id": "r%d-%d" % (p, i)} for i in range(20)], "next": nx}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(pf, "w").write(str(s.server_address[1]))
s.serve_forever()
'

const wb_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=rows version='1'
              [nouns [noun name=row [field name=id type=text]]]
              [verbs [verb name=list-rows effect=observe via=api path='/rows'
                       [summary 'Read the rows, twenty a page, by cursor.']
                       [intent [do :list-rows]] [reads row]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff
                        [paginate style=cursor max-pages=100 path='/next' param=cursor]]]]]
      [= $j [$journal:open 'mem://budget58/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=rows
                [runtime
                  [connectors
                    [connector feature=rows
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=3 delay=10ms backoff=exponential jitter=none]]
                      [tenant name=tenant-17]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'rows' {tenant: 'tenant-17'}]]
      [= $w [$connector:walk-each $c 'rows/list-rows' [do 'rows/list-rows'] [?fn ($page) null]]]
      [= $cs [$prof-counter-all]]
  [?do [$env:write-line [?str 'WALK {[$cx:serialize $w]}']]
       [?to-sequence [?for [in $k [$map-keys $cs]] [yield [$env:write-line [?str 'P {$k} {[$map-get $cs $k]}']]]]]]]
"

fn wb_counts(lib string, pages int) map[string]int {
	dir := os.join_path(os.temp_dir(), 'cx-wb-${pages}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('walk-budget: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, wb_mock) or { panic(err) }
	mut srv := os.new_process('/bin/sh')
	srv.set_args(['-c', 'exec python3 "${py}" "${pf}" ${pages} >"${dir}/srv.log" 2>&1'])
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
	assert port != '', 'walk-budget: the http mock never wrote its port'
	prog := os.join_path(dir, 'walk.cx')
	os.write_file(prog, wb_program.replace('@LIB@', lib).replace('@PORT@', port)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${wb_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	assert r.output.contains('WALK [walked pages=${pages} rows=${pages * 20}]'), 'walk-budget: the counted walk of ${pages} pages answers [walked pages=${pages}]: ${r.output}'
	mut m := map[string]int{}
	for l in r.output.split_into_lines() {
		if l.starts_with('P N:') {
			f := l[4..].fields()
			if f.len == 2 {
				m[f[0]] = f[1].int()
			}
		}
	}
	return m
}

fn test_58_budget_001_a_cursor_walk_page_stays_inside_its_call_budget() {
	if !os.exists(wb_cx()) {
		eprintln('skip: no cx binary at ${wb_cx()}')
		return
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-wb-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector-counted.cx')
	os.write_file(lib, wb_wrap(os.read_file(wb_src()) or { panic('walk-budget: cannot read ${wb_src()}: ${err}') })) or {
		panic(err)
	}
	a := wb_counts(lib, 5)
	b := wb_counts(lib, 25)
	assert b.len > 0, 'walk-budget: the counted module reported no def calls'
	mut defs := 0
	mut st := 0
	mut attr := 0
	mut top := []string{}
	for k, n in b {
		d := n - a[k] or { 0 }
		if k.starts_with('c--zz-') {
			st += d
		} else {
			defs += d
		}
		if k == 'c--attr' {
			attr = d
		}
		if d >= 20 {
			top << '${k}=${d / 20}'
		}
	}
	println('walk-budget: a page makes ${defs / 20} def calls, ${attr / 20} c--attr, ${st / 20} session-token calls (${top.join(' ')})')
	assert defs <= 40 * 20, 'walk-budget: a walk page makes at most 40 calls of the module private defs, read ${defs / 20}: ${top.join(' ')}'
	assert attr <= 4 * 20, 'walk-budget: a walk page makes at most 4 c--attr reads, read ${attr / 20}'
	assert st <= 4 * 20, 'walk-budget: a walk page makes at most 4 session-token calls, read ${st / 20}'
}
