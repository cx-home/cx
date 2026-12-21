module main

import os
import testenv
import time

// sync_page_budget_test.v — the PUBLISH of a sync run's page
// (cx-platform-connector#75, DESIGN design-conn58a section 3 C3 / section 4 P4:
// one publish a page; cx-platform-store#151, journal.md §3.2 `append-all`,
// RULED: JRNAPP-1). The module is wrapped so that every `$journal:append` and
// every `$journal:append-all` goes through a counted def; the same staged run
// is made at 5 and at 25 pages of 20 records against a python3 mock, and the
// difference over 20 pages is what ONE page costs. A page's deltas are
// appended to the adapter stream as ONE `append-all` (one commit, the head
// moved once), never one `append` a delta; the run's one other append (the
// watermark, committed with expect-pos) is not a page's.
// RED on b93b635 (20 appends, 0 append-all a page).
// sync-l75-budget-002 (below): one \$cx:canonical a record, none for the stage.
//
// sync-l75-budget-001. The module read is CX_SYNC_LIB when set, else this
// repository's stdlib/sync.cx, its connector import pointed at this
// repository's stdlib/connector.cx (CX_CONNECTOR_LIB when set). It needs a cx
// whose journal has `append-all` (cx-platform-store >= 0dc7cc40): on an older
// one sync falls back to one append a delta and this test reads red, by name.
// Skipped (named) without python3.

fn pb_cx() string {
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

fn pb_repo_lib(name string) string {
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', name))
}

fn pb_src() string {
	p := os.getenv('CX_SYNC_LIB')
	if p != '' {
		return os.read_file(p) or { panic('page-budget: cannot read ${p}: ${err}') }
	}
	mut conn := os.getenv('CX_CONNECTOR_LIB')
	if conn == '' {
		conn = pb_repo_lib('connector.cx')
	}
	src := os.read_file(pb_repo_lib('sync.cx')) or { panic('page-budget: cannot read sync.cx: ${err}') }
	return src.replace("[?lib 'cx-platform/connector']", "[?lib '${conn}' as=connector]")
}

// pb_wrap — the counted module: every `$journal:append-all` / `$journal:append`
// call goes through a def that counts it (and, for append-all, its events),
// and so does every `$cx:canonical`. Counting is an effect, so every def
// becomes impure.
fn pb_wrap(src string) string {
	mut lines := []string{}
	for ln in src.split('\n') {
		lines << if ln.starts_with('[?def ') {
			ln.replace(' scope=private pure ', ' scope=private impure ').replace(' scope=public pure ',
				' scope=public impure ')
		} else {
			ln
		}
	}
	return lines.join('\n').replace('[\$journal:append-all ', '[\$s--zz-aa ').replace('[\$journal:append ',
		'[\$s--zz-a1 ').replace('[\$cx:canonical ', '[\$s--zz-cn ') +
		'\n[?def s--zz-aa scope=private impure [returns any] (\$a \$b \$c \$d::map {})\n  [?let [= \$zz [\$prof-counter-inc "N:append-all"]] [= \$zn [\$prof-counter-add "N:append-all-events" [\$count \$b]]] [\$journal:append-all \$a \$b \$c \$d]]]\n[?def s--zz-a1 scope=private impure [returns any] (\$a \$b \$c)\n  [?let [= \$zz [\$prof-counter-inc "N:append"]] [\$journal:append \$a \$b \$c]]]\n[?def s--zz-cn scope=private impure [returns any] (\$a)\n  [?let [= \$zz [\$prof-counter-inc "N:canonical"]] [\$cx:canonical \$a]]]\n'
}

const pb_mock = r'
import json, sys, os, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
threading.Timer(120, lambda: os._exit(0)).start()
pf, pages = sys.argv[1], int(sys.argv[2])
odd = int(sys.argv[3]) if len(sys.argv) > 3 else -1
class H(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a):
        pass
    def do_GET(self):
        q = parse_qs(urlparse(self.path).query)
        p = int(q.get("cursor", ["0"])[0])
        nx = str(p + 1) if p + 1 < pages else None
        recs = [{"id": "r%d-%d" % (p, i), "name": "n%d" % i, "updated_at": "2026-12-01T00:00:%02dZ" % i} for i in range(20)]
        if odd >= 0 and p == 1:
            recs[3] = [{"id": None, "updated_at": "2026-12-02T00:00:00Z"},
                       {"id": {"k": "x"}, "updated_at": None},
                       {"name": "no id", "updated_at": {"t": 1}},
                       {"id": 17, "updated_at": 5},
                       {"id": "", "updated_at": ""},
                       {"id": True, "updated_at": [1, 2]},
                       {"id": 1.5, "updated_at": "2026-12-03T00:00:00Z"},
                       {"id": "x" * 1100}][odd]
        b = json.dumps({"data": recs, "next": nx}).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)
s = ThreadingHTTPServer(("127.0.0.1", 0), H)
open(pf, "w").write(str(s.server_address[1]))
s.serve_forever()
'

const pb_program = r"
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib '@LIB@' as=sync]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=rows version='1'
              [nouns [noun name=row [field name=id type=text]]]
              [verbs [verb name=list-rows effect=observe via=api path='/rows'
                       [summary 'Read the rows, twenty a page, by cursor.']
                       [intent [do :list-rows [since]]] [reads row]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff
                        [paginate style=cursor max-pages=100 path='/next' param=cursor]
                        [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m deletes=unobservable]]]]]
      [= $dep [deployment name=rows
                [runtime
                  [connectors
                    [connector feature=rows
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=3 delay=10ms backoff=exponential jitter=none]]
                      [tenant name=tenant-1]]]]]]
      [= $s [$store:open 'mem://budget75']]
      [= $j [$journal:attach $s 'tenant-1' {declare: [adapter-stream stream='rows/records' rung=':snapshot-diff' writer='service:rows-sync']}]]
      [= $b [$audit:bind $j {tenant: 'tenant-1'}]]
      [= $h [?element 'host' [?attr 'tenant' 'tenant-1'] [features $f] $dep $j $s]]
      [= $sy [$sync:open $h 'rows/api' {stream: 'rows/records', verb: 'list-rows'}]]
      [= $r [?match $sy [case [err] $sy] [else [$sync:run $sy]]]]
      [= $es [$journal:source $j 'rows/records']]
      [= $ids [?to-sequence [?for [in $e $es] [yield [$string $e/event/delta/@identity]]]]]
      [= $ops [?to-sequence [?for [in $e $es] [yield [$concat [$string $e/event/delta/@op] [$concat '/' [$concat [$string $e/event/delta/@code] [$concat '/' [$string $e/event/delta/@identity]]]]]]]]]
      [= $cs [$prof-counter-all]]
  [?do [$env:write-line [?match $r [case [err] [$concat 'RUN refused ' [$string $r@code]]]
                           [else [?str 'RUN status={$r@status} pages={$r@pages} records={$r@records} entries={[$count $es]} first={[$first $ids]} last={[$last $ids]}']]]]
       [$env:write-line [?str 'OPS {[$str-join $ops ' ']}']]
       [$env:write-line [?str 'ENTRIES {[$count $es]} page2={[$count [?for [in $x $ids] [where [$str-starts-with $x 'r1-']] [yield $x]]]}']]
       [$env:write-line [?match $r [case [err] [$concat 'COUNTS ' [$string $r@code]]] [else [?str 'COUNTS {[?for [in $k $r/counts] [yield [$cx:serialize $k]]]}']]]]
       [?to-sequence [?for [in $k [$map-keys $cs]] [yield [$env:write-line [?str 'P {$k} {[$map-get $cs $k]}']]]]]]]
"

fn pb_counts(lib string, pages int) map[string]int {
	r := pb_run(lib, pages, -1)
	n := pages * 20
	assert r.contains('RUN status=complete pages=${pages} records=${n} entries=${n} first=r0-0 last=r${pages - 1}-19'), 'page-budget: the counted run of ${pages} pages publishes ${n} deltas in page order: ${r}'
	mut m := map[string]int{}
	for l in r.split_into_lines() {
		if l.starts_with('P N:') {
			f := l[4..].fields()
			if f.len == 2 {
				m[f[0]] = f[1].int()
			}
		}
	}
	return m
}

fn pb_run(lib string, pages int, odd int) string {
	dir := os.join_path(os.temp_dir(), 'cx-pb-${pages}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('page-budget: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, pb_mock) or { panic(err) }
	mut srv := os.new_process('/bin/sh')
	srv.set_args(['-c', 'exec python3 "${py}" "${pf}" ${pages} ${odd} >"${dir}/srv.log" 2>&1'])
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
	assert port != '', 'page-budget: the http mock never wrote its port'
	prog := os.join_path(dir, 'run.cx')
	os.write_file(prog, pb_program.replace('@LIB@', lib).replace('@PORT@', port)) or { panic(err) }
	r := os.execute('CX_NATIVE=0 ${pb_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	return r.output
}

fn test_75_budget_001_a_page_is_published_by_one_append_all() {
	if !os.exists(pb_cx()) {
		eprintln('skip: no cx binary at ${pb_cx()}')
		return
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-pb-lib-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'sync-counted.cx')
	os.write_file(lib, pb_wrap(pb_src())) or { panic(err) }
	a := pb_counts(lib, 5)
	b := pb_counts(lib, 25)
	one := (b['append'] or { 0 }) - (a['append'] or { 0 })
	all := (b['append-all'] or { 0 }) - (a['append-all'] or { 0 })
	evs := (b['append-all-events'] or { 0 }) - (a['append-all-events'] or { 0 })
	cn := (b['canonical'] or { 0 }) - (a['canonical'] or { 0 })
	println('page-budget: 20 pages make ${one} appends, ${all} append-all of ${evs} events, ${cn} \$cx:canonical')
	assert one == 0, 'page-budget: a page appends no delta one at a time, read ${one} appends over 20 pages (a cx without journal append-all falls back to them)'
	assert all == 20, 'page-budget: a page is published by ONE append-all, read ${all} over 20 pages'
	assert evs == 400, 'page-budget: the append-alls carry every delta of the 20 pages (400), read ${evs}'
	// sync-l75-budget-002: a page canonicalizes each record ONCE (its address,
	// §2.5) and nothing else: the staged text of the page's deltas is written by
	// \$cx:serialize, the same text at a fifth of the cost for a [delta op=:…]
	// (cx-core-code#393). RED on b93b635 (21 a page).
	assert cn == 400, 'page-budget: a page of 20 records makes 20 \$cx:canonical calls (one a record), read ${cn} over 20 pages'
}

// sync-l75-page-002 (R7): a staged http page reads each record's identity
// and version off its decoded object when the member is a scalar, and by the
// record's element path otherwise (s--path-value-m, s--page-fast). Page 2 of 3 carries,
// one a run,
// an id that is null, an object, missing, a number, empty, true, a float and
// over 1 KiB, and versions that are null, an object, a number, empty and an
// array: the run answers the same deltas (op / code / identity, in order),
// the same counts and the same refusals as the same module with every read
// forced through the element path, and what b93b635 answered (pb_odd_want).
// RED on the first form of this cut (an identity err yielded into the page's
// identity sequence refused the whole run CXER6408).
// What b93b635 (each identity and version read by the element path) answers
// for the eight odd records, one a run — except rows 1, 3, 4 and 5, moved by
// cx-platform-connector#86 (RULED design-connector45l 13:19, DECIDE-1 (a)): a
// version= that yields a node but no instant (null, '', 5, an array) was a
// raw CXER3301 refusing the run (rows 1, 3, 4) or silently left out (row 5);
// it is now one refused record (CXER6418, sync-l86-page-004) and the run
// completes.
const pb_odd_want = [
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=60 change=0 delete=0 refused=0]',
	'RUN status=complete pages=3 records=60 entries=60 first=r0-0 last=r2-19 COUNTS [counts create=59 change=0 delete=0 refused=1]',
]

fn test_75_page_002_identities_read_off_the_object_answer_as_the_element_path() {
	if !os.exists(pb_cx()) || os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no cx binary or no python3')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-pb-odd-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := pb_src()
	fast := os.join_path(dir, 'sync-fast.cx')
	slow := os.join_path(dir, 'sync-slow.cx')
	os.write_file(fast, src) or { panic(err) }
	cut := '[and [= [\$count \$segs] 1] [and [> [\$count \$items] 0] [= [\$count \$items] [\$count \$records]]]]'
	assert src.contains(cut), 'page-002: s--page-fast decides the reading by the path and the items'
	os.write_file(slow, src.replace(cut, 'false')) or { panic(err) }
	mut seen := []string{}
	for k in 0 .. 8 {
		a := pb_run(fast, 3, k)
		b := pb_run(slow, 3, k)
		ka := a.split_into_lines().filter(it.starts_with('RUN ') || it.starts_with('OPS ') || it.starts_with('COUNTS '))
		kb := b.split_into_lines().filter(it.starts_with('RUN ') || it.starts_with('OPS ') || it.starts_with('COUNTS '))
		assert ka.len == 3, 'page-002 odd ${k}: the run reports: ${a}'
		assert ka == kb, 'page-002 odd ${k}: the object reading answers as the element path:\n${ka.join('\n')}\n--- vs ---\n${kb.join('\n')}'
		assert '${ka[0]} ${ka[2]}' == pb_odd_want[k], 'page-002 odd ${k}: the run answers as pinned: want ${pb_odd_want[k]}, read ${ka[0]} ${ka[2]}'
		seen << '${k}:${ka[0]} ${ka[2]}'
	}
	println('page-002: ${seen.join(' | ')}')
}

// pb_fault — the module with the journal refusing ONE event: every
// `$journal:append` and `$journal:append-all` goes through a def that answers
// [err code=cx-err:CXER4603] (a read-only journal at append, sync.md §9) for
// the event whose identity is r1-2 — the 3rd event of page 2 — and, for
// append-all, for the whole batch that carries it (journal.md §3.2: all or
// nothing, refused as append refuses), writing nothing of it. `today` forces
// the one-event-at-a-time publish (append-all answers CXER0136, the fallback).
fn pb_fault(src string, today bool) string {
	aa := if today {
		'[?def s--zz-aa scope=private impure [returns any] (\$a \$b \$c \$d::map {})\n  [err code=\'cx-err:CXER0136\' message=\'forced: one event at a time\']]'
	} else {
		'[?def s--zz-aa scope=private impure [returns any] (\$a \$b \$c \$d::map {})\n  [?if [> [\$count [?for [in \$e \$b] [where [= [\$string \$e@identity] \'r1-2\']] [yield 1]]] 0]\n    [then [err code=\'cx-err:CXER4603\' message=\'injected: the journal refuses r1-2\']]\n    [else [\$journal:append-all \$a \$b \$c \$d]]]]'
	}
	return src.replace('[\$journal:append-all ', '[\$s--zz-aa ').replace('[\$journal:append ',
		'[\$s--zz-a1 ') + '\n' + aa +
		'\n[?def s--zz-a1 scope=private impure [returns any] (\$a \$b \$c)\n  [?if [= [\$string \$b@identity] \'r1-2\']\n    [then [err code=\'cx-err:CXER4603\' message=\'injected: the journal refuses r1-2\']]\n    [else [\$journal:append \$a \$b \$c]]]]\n'
}

// sync-l75-page-003: a page the journal refuses publishes NONE of its
// deltas (one append-all, all or nothing), and the run refuses with the code
// the one-event-at-a-time publish answered (its first refused event's).
// Pages before and after it are appended whole, as before (the run then
// refuses: nothing is committed, the watermark stays, and the next run
// re-reads them, sync.md §3.1 step 9, §7.3). Before this cut the same run
// appended 59 of the 60 events; now 40 (pages 1 and 3), none of page 2.
fn test_75_page_003_a_refused_page_appends_none_of_its_deltas() {
	if !os.exists(pb_cx()) || os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no cx binary or no python3')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-pb-fault-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	src := pb_src()
	now := os.join_path(dir, 'sync-now.cx')
	old := os.join_path(dir, 'sync-today.cx')
	os.write_file(now, pb_fault(src, false)) or { panic(err) }
	os.write_file(old, pb_fault(src, true)) or { panic(err) }
	a := pb_run(now, 3, -1)
	b := pb_run(old, 3, -1)
	ra := a.split_into_lines().filter(it.starts_with('RUN ') || it.starts_with('ENTRIES '))
	rb := b.split_into_lines().filter(it.starts_with('RUN ') || it.starts_with('ENTRIES '))
	println('page-003: append-all ${ra.join(' ')} | one at a time ${rb.join(' ')}')
	assert ra.len == 2 && rb.len == 2, 'page-003: both runs report: ${a}\n---\n${b}'
	assert rb[0] == 'RUN refused cx-err:CXER4603', 'page-003: the one-event-at-a-time publish refuses with the refused event\'s code: ${rb[0]}'
	assert ra[0] == rb[0], 'page-003: the run refuses with the same code as the one-event-at-a-time publish: ${ra[0]} vs ${rb[0]}'
	assert rb[1] == 'ENTRIES 59 page2=19', 'page-003: one at a time appends every event but the refused one: ${rb[1]}'
	assert ra[1] == 'ENTRIES 40 page2=0', 'page-003: the refused page appends none of its deltas, pages 1 and 3 whole: ${ra[1]}'
}

// sync-l86-page-004 (cx-platform-connector#86): on a kind=instant capture, a
// record whose version= yields a node but no RFC 3339 instant (5, an array)
// is ONE refused record carrying its identity (the decision's code=CXER6418
// is pinned by sync.cxd sync-l86-001; the stream's event is delta-record's,
// §6.1, which names no code), and it
// stays out of the greatest-version read; a record whose identity is also bad
// is refused for the identity (CXER6408). RED on af80210 (the run refused
// cx-err:CXER3301).
fn test_86_page_004_a_version_that_is_no_instant_refuses_the_record() {
	if !os.exists(pb_cx()) || os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no cx binary or no python3')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-pb-v86-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'sync.cx')
	os.write_file(lib, pb_src()) or { panic(err) }
	for k, id in {3: '17', 5: 'true'} {
		r := pb_run(lib, 3, k)
		ops := r.split_into_lines().filter(it.starts_with('OPS '))
		assert ops.len == 1, 'page-004 odd ${k}: the run reports: ${r}'
		assert ops[0].contains(' refused//${id} '), 'page-004 odd ${k}: the record ${id} is refused, its identity named (a version refusal, not an identity one): ${ops[0]}'
	}
	r1 := pb_run(lib, 3, 1)
	assert r1.contains(' refused// '), 'page-004 odd 1: an identity and a version both bad refuse for the identity (no identity named): ${r1}'
}
