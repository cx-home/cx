module main

import os
import testenv
import time

// connector_read_refused_test.v — ONE CLASS (design-connector45b 22:30 ET
// 12-07): a refused or failed read, or a failed page, is answered as empty
// state or as success. Each case here reads the failure REPORTED — the
// failed page or the err, with its code — never a clean `[walked …]`, an
// empty watermark or `calls=0`.
//
//   #52  connector:walk-each hands a FAILED page to $fn and answers
//        [walked pages=1 rows=0] (https://github.com/cx-home/cx-platform-connector/issues/52)
//
// CX_CONNECTOR_LIB, when set, is the path of a connector.cx the programs import
// instead of the built-in cx-platform/connector, and READ_REFUSED_CX the cx
// they run under — so an unbuilt connector.cx is graded by these same
// assertions (no rebuild per edit). Both unset in every lane.

fn rr_cx() string {
	p := os.getenv('READ_REFUSED_CX')
	if p != '' {
		return p
	}
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

fn rr_connector_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

fn rr_dir(tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-rr-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('read-refused ${tag}: cannot create ${dir}: ${err}') }
	return dir
}

// ════════════════════════════════════════════════════════════════════════════
// #52 — walk-each's failed page. A kind=db page the backend fails with a code
// no class row of the adapter matches comes back as `[outcome fail=<code> …]`,
// not an [err] (sqlite's datatype mismatch, 20 -> CXER1120). connector.md §3.2:
// "A page that fails (§3.1) is its answer, as it is walk's last item." So the
// answer is that outcome, $fn is called 0 times (page 1 fails) or 1 time (page
// 2 fails), and the walk's ONE record carries the pages requested — decided
// :announced, as connector.md §4.4 decides a failure (the call was made).
// The http arm is the guard: its failed page is an [err] (a 404, a 500 retried
// out) and already reads this way — it must keep doing so. (An err answer is
// the program's own result: `[$name $w]` on it propagates, so the err itself
// is what the run prints.)

const rr_db_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?let [= $db [$sql-open 'sqlite://@SRC@']]
      [= $mk [$sql-exec $db 'CREATE TABLE IF NOT EXISTS src (id INTEGER PRIMARY KEY, k INTEGER)']]
      [= $rows [$sql-exec $db 'INSERT OR REPLACE INTO src VALUES (1,1),(2,2),(3,3),(4,4),(5,5)']]
      [= $f [feature name=copy version='1'
              [nouns [noun name=row [field name=id type=int]]]
              [verbs [verb name=list-rows effect=observe via=src statement=list-rows target='main.src'
                       [summary 'Read the source table by key, two rows a page.']
                       [intent [do :list-rows [after]]] [reads row]]]
              [source [gateway name=src kind=db backend=sqlite isolation=serializable schema=main rung=snapshot-diff
                        [paginate style=cursor max-pages=10 path=id param=after size=2]
                        [statement name=list-rows op=read
                          sql=" + '"' + r"SELECT id, k FROM src WHERE id > :after ORDER BY id LIMIT @LIM@" + '"' + r"]]]]]
      [= $j [$journal:open 'mem://rr52db/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=copy
                [runtime
                  [secrets [provider name=copy kind=env]]
                  [authz tenant=tenant-17
                    [delegation d-copy [tenant tenant-17] [from [principal copy-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:copy'] [assurance :t1] [signature s]]]
                  [connectors
                    [connector feature=copy
                      [gateway name=src schema=main [retry max=1 delay=10ms backoff=exponential jitter=none]]
                      [tenant name=tenant-17 [credential gateway=src handle='handle:copy/src-url']]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'copy' {tenant: 'tenant-17'}]]
      [= $w [$connector:walk-each $c 'copy/list-rows' [do 'copy/list-rows' [after '0']]
              [?fn ($page) [$env:write-line [?str 'FN fail={$page@fail} rows={[$count $page/rows/row]}']]]]]
      [= $recs [?for [in $e [$journal:source $j 'cx:audit']] [in $r $e//audit] [where [= [$string $r@module] 'connector']] [yield $r]]]
  [?do [$env:write-line [?str 'WALK {[$name $w]} fail={$w@fail} pages={$w@pages}']]
       [$env:write-line [?str 'RECORDS {[$count $recs]}']]
       [?for [in $r $recs] [yield [$env:write-line [?str 'RECORD decision={$r@decision} pages={$r/detail/outbound@pages}']]]]]]
"

// rr_db_walk runs the db program with the page LIMIT expression `lim` and
// answers (exit code, output).
fn rr_db_walk(tag string, lim string) (int, string) {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'walk.cx')
	os.write_file(prog, rr_db_program.replace('@LIB@', rr_connector_lib()).replace('@LIM@',
		lim).replace('@SRC@', os.join_path(dir, 'src.db'))) or { panic(err) }
	src := os.join_path(dir, 'src.db')
	r := os.execute('SRC_URL=sqlite://${src} ${rr_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	return r.exit_code, r.output
}

fn test_52_db_walk_each_page_one_fails_is_the_answer_and_fn_never_runs() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	rc, out := rr_db_walk('db1', "'x'")
	assert out.contains('WALK outcome fail=cx-err:CXER1120'), 'cx-platform-connector#52: a kind=db walk-each whose page 1 fails answers that page\'s [outcome fail=cx-err:CXER1120 …], never [walked]: exit ${rc}: ${out}'
	assert out.count('FN ') == 0, 'cx-platform-connector#52: $fn is never handed a failed page (page 1 fails: 0 calls): ${out}'
	assert out.contains('RECORDS 1') && out.contains('RECORD decision=announced pages=1'), 'cx-platform-connector#52: the walk\'s ONE record carries the failed walk (pages=1; :announced per connector.md §4.4 — a failure is a call that was made): ${out}'
}

fn test_52_db_walk_each_page_two_fails_is_the_answer_after_one_fn_call() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	rc, out := rr_db_walk('db2', "CASE WHEN CAST(:after AS INTEGER) = 0 THEN 2 ELSE 'x' END")
	assert out.contains('WALK outcome fail=cx-err:CXER1120'), 'cx-platform-connector#52: a kind=db walk-each whose page 2 fails answers that page\'s [outcome fail=cx-err:CXER1120 …], never [walked pages=2]: exit ${rc}: ${out}'
	assert out.count('FN ') == 1 && out.contains('FN fail=() rows=2'), 'cx-platform-connector#52: $fn runs on page 1 only (page 2 fails: 1 call, 2 rows): ${out}'
	assert out.contains('RECORDS 1') && out.contains('RECORD decision=announced pages=2'), 'cx-platform-connector#52: the walk\'s ONE record carries the failed walk (pages=2; :announced per connector.md §4.4): ${out}'
}

// ── the http arm (the guard): a failed http page is an [err] ────────────────

const rr_http_server = "import http.server, sys, json, signal
FAIL = int(sys.argv[2]); STATUS = int(sys.argv[3]); signal.alarm(60)
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        page = int(self.path.split('page=')[1].split('&')[0]) if 'page=' in self.path else 1
        if page >= FAIL:
            b = b'{\"error\":\"boom\"}'; self.send_response(STATUS)
        else:
            b = json.dumps({'items': [{'id': 'r%d-1' % page}, {'id': 'r%d-2' % page}]}).encode(); self.send_response(200)
        self.send_header('Content-Type', 'application/json'); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def log_message(self, *a): pass
s = http.server.HTTPServer(('127.0.0.1', 0), H)
open(sys.argv[1], 'w').write(str(s.server_address[1]))
s.serve_forever()
"

const rr_http_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=rows version='1'
              [nouns [noun name=row [field name=id type=text]]]
              [verbs [verb name=list-rows effect=observe via=api path='/rows'
                       [summary 'Read the rows, two a page.']
                       [intent [do :list-rows]] [reads row]
                       [paginate style=page max-pages=5 param=page start=1 size-param=per-page size=2]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='rows']]]]
      [= $j [$journal:open 'mem://rr52http/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=rows
                [runtime
                  [connectors
                    [connector feature=rows
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true [retry max=1 delay=10ms backoff=exponential jitter=none]]
                      [tenant name=tenant-17]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'rows' {tenant: 'tenant-17'}]]
      [= $w [$connector:walk-each $c 'rows/list-rows' [do 'rows/list-rows']
              [?fn ($page) [$env:write-line [?str 'FN status={$page@status}']]]]]
  [$env:write-line [?str 'WALK {[$name $w]} code={$w@code} status={$w@status}']]]
"

fn rr_http_walk(tag string, fail_page int, status int) (int, string) {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	py := os.join_path(dir, 'srv.py')
	pf := os.join_path(dir, 'port')
	os.write_file(py, rr_http_server) or { panic(err) }
	mut srv := os.new_process('/bin/sh')
	srv.set_args(['-c', 'exec python3 "${py}" "${pf}" ${fail_page} ${status} >"${dir}/srv.log" 2>&1'])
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
	assert port != '', 'read-refused ${tag}: the http mock never wrote its port: ${os.read_file(os.join_path(dir,
		'srv.log')) or { '' }}'
	prog := os.join_path(dir, 'walk.cx')
	os.write_file(prog, rr_http_program.replace('@LIB@', rr_connector_lib()).replace('@PORT@',
		port)) or { panic(err) }
	r := os.execute('${rr_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${prog} 2>&1')
	srv.signal_kill()
	srv.wait()
	return r.exit_code, r.output
}

fn test_52_http_walk_each_failed_page_is_the_err_and_fn_runs_only_before_it() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	if os.execute('python3 -c 1').exit_code != 0 {
		eprintln('skip: no python3 for the http mock')
		return
	}
	for c in [[1, 404, 0], [2, 404, 1], [2, 500, 1]] {
		rc, out := rr_http_walk('http${c[0]}-${c[1]}', c[0], c[1])
		assert out.contains('[err code=cx-err:') && !out.contains('WALK walked'), 'cx-platform-connector#52 (http guard): a walk-each whose page ${c[0]} answers ${c[1]} answers the err, never [walked]: exit ${rc}: ${out}'
		assert out.count('FN ') == c[2], 'cx-platform-connector#52 (http guard): $fn runs ${c[2]} time(s) when page ${c[0]} answers ${c[1]}: ${out}'
	}
}

// ════════════════════════════════════════════════════════════════════════════
// #56 / #57 — the host's journal on a SERVED store (one store-serve over XSP).
// Its heads are read over the network, so a verb that reads or moves them
// declares [net] beside [read] (sync status / pause / resume / close, connector
// readout / close); a read the verb's effects do not admit is ANSWERED with its
// code, never read as an empty watermark or calls=0 (the store half,
// cx-platform-store journal_refused_read_test.v, answers the refusal from
// jrn_refresh_head). Each case boots its own daemon on a fresh store.

const rr_mount_seed = '1111111111111111111111111111111111111111111111111111111111111111'
const rr_mount_did = 'did:key:z6MktULudTtAsAhRegYPiZ6631RV3viv12qd4GQF8z1xB22S'

// rr_store_serve boots one store-serve (no group) on a fresh file:// store and
// answers the process, its XSP port and the work directory.
fn rr_store_serve(tag string) (&os.Process, int, string) {
	dir := rr_dir('ss-${tag}')
	salt := int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 300)
	hport := 42100 + 3 * salt
	xport := hport + 1
	cfg := os.join_path(dir, 'serve.cx')
	os.write_file(cfg, '[cxstore-service
  [bind addr="127.0.0.1:${hport}"]
  [stores [store name="m" url="file://${dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw" seed-env="CX_RR_STORE_SEED"]]]') or {
		panic(err)
	}
	mut d := os.new_process('/bin/sh')
	d.set_args(['-c',
		'CX_RR_STORE_SEED=9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60 exec "${rr_cx()}" store-serve --config "${cfg}" --allow-all >"${dir}/serve.log" 2>&1'])
	d.run()
	testenv.reap_with_parent(d.pid.str())
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		if os.execute('nc -z 127.0.0.1 ${xport}').exit_code == 0 {
			up = true
			break
		}
	}
	assert up, 'store-serve never came up: ${os.read_file(os.join_path(dir, 'serve.log')) or { '' }}'
	return d, xport, dir
}

fn rr_stop(mut d os.Process, dir string) {
	d.signal_kill()
	d.wait()
	os.rmdir_all(dir) or {}
}

// ── #57: readout over a served audit journal ─────────────────────────────────

const rr_readout_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/time' as=time]
[?def ro-net scope=private impure [effects [read] [net] [clock]] [returns any] ($h) [$connector:readout $h 'copy' [$time:now]]]
[?def ro-bare scope=private impure [effects [read] [clock]] [returns any] ($h) [$connector:readout $h 'copy' [$time:now]]]
[?let [= $db [$sql-open 'sqlite://@SRC@']]
      [= $mk [$sql-exec $db 'CREATE TABLE IF NOT EXISTS src (id INTEGER PRIMARY KEY, k INTEGER)']]
      [= $rows [$sql-exec $db 'INSERT OR REPLACE INTO src VALUES (1,1),(2,2),(3,3)']]
      [= $f [feature name=copy version='1'
              [nouns [noun name=row [field name=id type=int]]]
              [verbs [verb name=list-rows effect=observe via=src statement=list-rows target='main.src'
                       [summary 'Read the source table by key, two rows a page.']
                       [intent [do :list-rows [after]]] [reads row]]]
              [source [gateway name=src kind=db backend=sqlite isolation=serializable schema=main rung=snapshot-diff
                        [paginate style=cursor max-pages=10 path=id param=after size=2]
                        [statement name=list-rows op=read
                          sql='SELECT id, k FROM src WHERE id > :after ORDER BY id LIMIT 2']]]]]
      [= $j [$journal:open '@JURL@' 'tenant-17' @JOPTS@]]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=copy
                [runtime
                  [secrets [provider name=copy kind=env]]
                  [authz tenant=tenant-17
                    [delegation d-copy [tenant tenant-17] [from [principal copy-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:copy'] [assurance :t1] [signature s]]]
                  [connectors
                    [connector feature=copy
                      [gateway name=src schema=main [retry max=1 delay=10ms backoff=exponential jitter=none]]
                      [tenant name=tenant-17 [credential gateway=src handle='handle:copy/src-url']]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'copy' {tenant: 'tenant-17'}]]
      [= $r1 [$connector:run $c 'copy/list-rows' [do 'copy/list-rows' [after '0']]]]
      [= $r2 [$connector:run $c 'copy/list-rows' [do 'copy/list-rows' [after '2']]]]
      [= $w [$connector:walk-each $c 'copy/list-rows' [do 'copy/list-rows' [after '0']] [?fn ($page) 1]]]
      [= $ro [$connector:readout $host 'copy' [$time:now]]]
      [= $rn [$ro-net $host]]
      [= $rb [$ro-bare $host]]
      [= $lb [?match $rb [case [err @code=$k] [$concat 'err ' [$string $k]]] [else $rb]]]
  [?do [$env:write-line [?str 'READOUT {$ro}']]
       [$env:write-line [?str 'READOUT-NET {$rn}']]
       [$env:write-line [?str 'READOUT-BARE {$lb}']]]]
"

fn rr_readout(tag string, served bool) (int, string) {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	mut jurl := 'mem://rr57/audit'
	mut jopts := ''
	mut net := ''
	mut d := &os.Process(unsafe { nil })
	mut ddir := ''
	if served {
		p, xport, sd := rr_store_serve(tag)
		d = p
		ddir = sd
		jurl = 'cx-store+xsp://127.0.0.1:${xport}/m'
		jopts = '{xsp-did: "${rr_mount_did}" xsp-seed-env: "CX_RR_MOUNT_SEED"}'
		net = '--allow-net=127.0.0.1:${xport}'
	}
	prog := os.join_path(dir, 'readout.cx')
	src := os.join_path(dir, 'src.db')
	os.write_file(prog, rr_readout_program.replace('@LIB@', rr_connector_lib()).replace('@SRC@',
		src).replace('@JURL@', jurl).replace('@JOPTS@', jopts)) or { panic(err) }
	r := os.execute('CX_RR_MOUNT_SEED=${rr_mount_seed} SRC_URL=sqlite://${src} ${rr_cx()} --allow-read --allow-write --allow-clock --allow-env ${net} ${prog} 2>&1')
	if served {
		rr_stop(mut d, ddir)
	}
	return r.exit_code, r.output
}

fn test_57_readout_over_a_served_audit_journal_equals_mem_and_a_refused_read_is_the_err() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	mrc, mem := rr_readout('ro-mem', false)
	assert mem.contains("READOUT [readout title=copy tenant=tenant-17 [kv k=calls v=3] [kv k=refused v=0]]"), 'the mem:// oracle: two runs and a walk read calls=3: exit ${mrc}: ${mem}'
	src, srv := rr_readout('ro-srv', true)
	assert srv.contains("READOUT [readout title=copy tenant=tenant-17 [kv k=calls v=3] [kv k=refused v=0]]"), 'cx-platform-connector#57: readout over a served audit journal reads the same calls=3 as mem:// (it declares [net]; before it, calls=0 with no error): exit ${src}: ${srv}'
	assert srv.contains("READOUT-NET [readout title=copy tenant=tenant-17 [kv k=calls v=3]"), 'cx-platform-connector#57: readout called from a verb that declares [net] reads calls=3: ${srv}'
	assert srv.contains('READOUT-BARE err cx-err:CXER0271'), 'cx-platform-connector#57: readout called from a verb whose effects admit no [net] answers the refused read (CXER0271), never calls=0: ${srv}'
}

// ── #56: sync status / pause / resume over a served store ───────────────────

const rr_status_body = r"[?lib 'cx-stdlib/env' as=env]
[?def st-bare scope=private impure [effects [read] [clock]] [returns any] ($s) [$sync:status $s]]
[?let [= $h [$oh:host '..' './var' 'sqlite://./var/orders.db' 'file://./var/store' [grants]]]
      [= $s [$sync:open $h 'orders-db/order-store' {stream: 'orders-db/orders'}]]
      [= $a [$sync:status $s]]
      [= $p [$sync:pause $s]]
      [= $b [$sync:status $s]]
      [= $r [$sync:resume $s]]
      [= $c [$sync:status $s]]
      [= $z [$st-bare $s]]
      [= $pl [?match $p [case [err @code=$k] [$concat 'err ' [$string $k]]] [else [$string $p@state]]]]
      [= $rl [?match $r [case [err @code=$k] [$concat 'err ' [$string $k]]] [else [$string $r@state]]]]
      [= $zl [?match $z [case [err @code=$k] [$concat 'err ' [$string $k]]] [else [$concat 'seq=' [$string $z@seq]]]]]
  [?do [$env:write-line [?str 'STATUS1 state={$a@state} cursor={$a@cursor} seq={$a@seq} horizon={$a@horizon}']]
       [$env:write-line [?str 'PAUSE {$pl}']]
       [$env:write-line [?str 'STATUS2 state={$b@state} cursor={$b@cursor} seq={$b@seq}']]
       [$env:write-line [?str 'RESUME {$rl}']]
       [$env:write-line [?str 'STATUS3 state={$c@state} cursor={$c@cursor} seq={$c@seq}']]
       [$env:write-line [?str 'STATUS-BARE {$zl}']]]]
"

// rr_orders_db copies the orders-db reference into `dir` and, for a served
// store, opens its ONE store with the mount identity and adds [net] to the
// host's effects (the shape sweep-conn-a's ox.sh reads); `status.cx` runs
// status, pause, status, resume, status in one process, then the same status
// from a verb whose effects admit no [net].
fn rr_orders_db(dir string, url string) {
	mut root := os.join_path(rr_pkg_root(), 'reference', 'connectors', 'orders-db')
	os.cp_all(root, dir, true) or { panic('copy orders-db: ${err}') }
	os.mkdir_all(os.join_path(dir, 'scenario', 'var')) or { panic(err) }
	host := os.join_path(dir, 'mock', 'orders-host.cx')
	mut h := os.read_file(host) or { panic(err) }
	if url != '' {
		assert h.contains('[= \$s [\$store:open \$store-url]]')
		h = h.replace('[= \$s [\$store:open \$store-url]]', '[= \$s [\$store:open-opts \$store-url {xsp-did: "${rr_mount_did}" xsp-seed-env: "CX_RR_MOUNT_SEED"}]]')
		h = h.replace('[subprocess] [env] [clock]]', '[subprocess] [env] [clock] [net]]')
	}
	os.write_file(host, h) or { panic(err) }
	sync_lib := os.getenv('CX_SYNC_LIB')
	cap := os.read_file(os.join_path(dir, 'scenario', 'capture.cx')) or { panic(err) }
	status := cap.all_before('[?let') + rr_status_body
	os.write_file(os.join_path(dir, 'scenario', 'status.cx'), status) or { panic(err) }
	for f in os.ls(os.join_path(dir, 'scenario')) or { [] } {
		if !f.ends_with('.cx') {
			continue
		}
		p := os.join_path(dir, 'scenario', f)
		mut t := os.read_file(p) or { continue }
		if url != '' {
			t = t.replace("'file://./var/store'", "'${url}'")
		}
		if sync_lib != '' {
			t = t.replace("[?lib 'cx-platform/sync']", "[?lib '${sync_lib}' as=sync]")
		}
		os.write_file(p, t) or { panic(err) }
	}
}

fn rr_pkg_root() string {
	mut d := os.abs_path('.')
	if os.base(d) == 'vcx' {
		d = os.dir(d)
	}
	if os.is_dir(os.join_path(d, 'reference', 'connectors', 'orders-db')) {
		return d
	}
	return os.join_path(d, 'deps', 'cx-platform-connector')
}

fn rr_sync_status(tag string, served bool) string {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	mut url := ''
	mut net := '--allow-net'
	mut d := &os.Process(unsafe { nil })
	mut ddir := ''
	if served {
		p, xport, sd := rr_store_serve(tag)
		d = p
		ddir = sd
		url = 'cx-store+xsp://127.0.0.1:${xport}/m'
		net = '--allow-net=127.0.0.1:${xport}'
	}
	rr_orders_db(dir, url)
	sc := os.join_path(dir, 'scenario')
	g := '--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock'
	mut out := ''
	out += os.execute('cd ${sc} && ${rr_cx()} --allow-read --allow-write ../mock/orders-seed.cx 2>&1').output
	for st in ['capture', 'change', 'capture', 'status'] {
		r := os.execute('cd ${sc} && CX_RR_MOUNT_SEED=${rr_mount_seed} ${rr_cx()} ${g} ${net} ${st}.cx 2>&1')
		out += '${st}: rc=${r.exit_code} ${r.output}\n'
	}
	if served {
		rr_stop(mut d, ddir)
	}
	return out
}

fn test_56_sync_status_pause_resume_over_a_served_store_equal_file_and_a_refused_read_is_the_err() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	f := rr_sync_status('sy-file', false)
	assert f.contains('STATUS1 state=running cursor=2026-09-13T09:55:00Z seq=2 horizon=3'), 'the file:// oracle: two committed runs read cursor 09:55, seq 2, horizon 3: ${f}'
	s := rr_sync_status('sy-srv', true)
	assert s.contains('STATUS1 state=running cursor=2026-09-13T09:55:00Z seq=2 horizon=3'), 'cx-platform-connector#56: sync status over a served store reads the committed watermark as file:// does (before: cursor=\'\' seq=0 horizon=0, no error): ${s}'
	assert s.contains('PAUSE paused') && s.contains('STATUS2 state=paused cursor=2026-09-13T09:55:00Z seq=2'), 'cx-platform-connector#56: pause over a served store succeeds (before: CXER0271) and status reads it paused at the same cursor: ${s}'
	assert s.contains('RESUME running') && s.contains('STATUS3 state=running cursor=2026-09-13T09:55:00Z seq=2'), 'cx-platform-connector#56: resume over a served store succeeds and status reads it running at the same cursor: ${s}'
	assert s.contains('STATUS-BARE err cx-err:CXER0271'), 'cx-platform-connector#56: status from a verb whose effects admit no [net] answers the refused head read (CXER0271), never an empty watermark: ${s}'
}

// ════════════════════════════════════════════════════════════════════════════
// #73 — apply / listed over a walk whose page FAILED. walk yields the failed
// `[outcome fail=…]` page last (§3.2); listed — and apply, which answers
// through it — must answer that failure and no pages, as for an [err] item
// (https://github.com/cx-home/cx-platform-connector/issues/73).

fn rr_db_apply_program() string {
	head := rr_db_program.all_before("      [= \$w [\$connector:walk-each")
	return head + r"      [= $w [$connector:walk $c 'copy/list-rows' [do 'copy/list-rows' [after '0']]]]
      [= $l [$connector:listed $w]]
      [= $ap [$connector:apply $host 'copy' 'copy/list-rows' [do 'copy/list-rows' [after '0']] {tenant: 'tenant-17'}]]
      [= $ln [?match $l [case [outcome] [$concat 'failed ' [$string $l@fail]]] [else [$concat 'items ' [$string [$count $l]]]]]]
      [= $an [?match $ap [case [outcome] [$concat 'failed ' [$string $ap@fail]]] [else [$concat 'items ' [$string [$count $ap]]]]]]
  [?do [$env:write-line [?str 'WALK items {[$count $w]}']]
       [$env:write-line [?str 'LISTED {$ln}']]
       [$env:write-line [?str 'APPLY {$an}']]]]
"
}

fn rr_db_apply(tag string, lim string) (int, string) {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'apply.cx')
	os.write_file(prog, rr_db_apply_program().replace('@LIB@', rr_connector_lib()).replace('@LIM@',
		lim).replace('@SRC@', os.join_path(dir, 'src.db'))) or { panic(err) }
	src := os.join_path(dir, 'src.db')
	r := os.execute('SRC_URL=sqlite://${src} ${rr_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random ${prog} 2>&1')
	return r.exit_code, r.output
}

fn test_73_apply_and_listed_answer_a_walk_whose_page_failed_as_the_failure() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	rc, out := rr_db_apply('ap2', "CASE WHEN CAST(:after AS INTEGER) = 0 THEN 2 ELSE 'x' END")
	assert out.contains('WALK items 2'), 'walk yields page 1 and the failed page 2 last (§3.2): exit ${rc}: ${out}'
	assert out.contains('LISTED failed cx-err:CXER1120'), 'cx-platform-connector#73: listed answers the walk\'s failed page, never the pages as a clean list: ${out}'
	assert out.contains('APPLY failed cx-err:CXER1120'), 'cx-platform-connector#73: apply answers the walk\'s failed page, never the pages as a clean list: ${out}'
	rc2, ok := rr_db_apply('ap0', '2')
	assert ok.contains('LISTED items 3') && ok.contains('APPLY items 3'), 'a walk with no failed page is unchanged (5 rows, 2 a page: 3 pages): exit ${rc2}: ${ok}'
}

// ════════════════════════════════════════════════════════════════════════════
// #68 (and #71's cycle half) — walk-each runs walk-step's refusals BEFORE it
// hands a page to $fn: a page over the item bound (CXER6324, here a deployment's
// tightened [bounds items-per-page=1] over two-row pages) and a page whose
// continuation repeats one already walked (CXER6303) are the walk's answer and
// are never handed on; a page of exactly the bound is handed whole
// (https://github.com/cx-home/cx-platform-connector/issues/68,
// https://github.com/cx-home/cx-platform-connector/issues/71).

fn rr_db_order_program(stmt string, bounds string) string {
	mut p := rr_db_program.replace("sql=" + '"' + 'SELECT id, k FROM src WHERE id > :after ORDER BY id LIMIT @LIM@' + '"',
		'sql=' + '"' + stmt + '"')
	p = p.replace('[gateway name=src schema=main [retry max=1 delay=10ms backoff=exponential jitter=none]]',
		'[gateway name=src schema=main [retry max=1 delay=10ms backoff=exponential jitter=none]${bounds}]')
	return p
}

fn rr_db_order(tag string, stmt string, bounds string) (int, string) {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'order.cx')
	os.write_file(prog, rr_db_order_program(stmt, bounds).replace('@LIB@', rr_connector_lib()).replace('@SRC@',
		os.join_path(dir, 'src.db'))) or { panic(err) }
	src := os.join_path(dir, 'src.db')
	r := os.execute('SRC_URL=sqlite://${src} ${rr_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	return r.exit_code, r.output
}

fn test_68_walk_each_refuses_an_over_bound_page_before_fn() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	stmt := 'SELECT id, k FROM src WHERE id > :after ORDER BY id LIMIT 2'
	rc, out := rr_db_order('b1', stmt, ' [bounds items-per-page=1]')
	assert out.contains('cx-err:CXER6324'), 'cx-platform-connector#68: a two-row page over items-per-page=1 is refused CXER6324: exit ${rc}: ${out}'
	assert out.count('FN ') == 0, 'cx-platform-connector#68: $fn is never handed a page over the bound (0 calls): ${out}'
	rc2, ok := rr_db_order('b2', stmt, ' [bounds items-per-page=2]')
	assert ok.contains('WALK walked') && ok.count('FN ') == 3, 'a page of exactly the bound is handed whole (5 rows, 2 a page: 3 calls): exit ${rc2}: ${ok}'
}

fn test_71_walk_each_never_hands_a_repeated_page_twice() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	// the statement ignores the cursor: page 2 is page 1 again, its
	// continuation one already walked
	rc, out := rr_db_order('cy', 'SELECT id, k FROM src WHERE :after = :after ORDER BY id LIMIT 2', '')
	assert out.contains('cx-err:CXER6303'), 'cx-platform-connector#71: a walk whose continuation repeats answers CXER6303: exit ${rc}: ${out}'
	assert out.count('FN ') == 1, 'cx-platform-connector#71: the repeated page is never handed to $fn a second time (1 call, page 1 only): ${out}'
}

// ════════════════════════════════════════════════════════════════════════════
// #76 — sync:run over a source whose page FAILED. The orders-db reference
// (3 orders, 2 a page) with its list-orders statement changed only so page 2
// fails (sqlite 20 -> CXER1120, an [outcome fail=] page): the run answers that
// failure and commits nothing — never :complete stop=:empty with a watermark
// advanced over a failed read
// (https://github.com/cx-home/cx-platform-connector/issues/76).

fn test_76_sync_run_over_a_failed_page_answers_the_failure_and_commits_nothing() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	dir := rr_dir('sy-fail')
	defer {
		os.rmdir_all(dir) or {}
	}
	rr_orders_db(dir, '')
	feat := os.join_path(dir, 'orders-db.feature.cxd')
	f := os.read_file(feat) or { panic(err) }
	old := 'ORDER BY updated_at, id LIMIT 2"'
	assert f.contains(old)
	os.write_file(feat, f.replace(old, "ORDER BY updated_at, id LIMIT CASE WHEN coalesce(:after, '') = '' THEN 2 ELSE 'x' END" + '"')) or {
		panic(err)
	}
	sc := os.join_path(dir, 'scenario')
	g := '--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net'
	os.execute('cd ${sc} && ${rr_cx()} --allow-read --allow-write ../mock/orders-seed.cx 2>&1')
	run := os.execute('cd ${sc} && ${rr_cx()} ${g} capture.cx 2>&1')
	assert run.output.contains('refused=cx-err:CXER1120') && !run.output.contains('status=:complete'), 'cx-platform-connector#76: a capture whose page 2 failed answers the failure (CXER1120), never :complete stop=:empty: ${run.output}'
	st := os.execute('cd ${sc} && ${rr_cx()} ${g} status.cx 2>&1')
	assert st.output.contains('STATUS1 state=running cursor=() seq=0'), 'cx-platform-connector#76: nothing was committed — the watermark reads as before the run (no cursor, seq 0): ${st.output}'
}

// ════════════════════════════════════════════════════════════════════════════
// #68 / #71 on walk — the same refusals as walk-each, on the verb that gathers
// its pages: walk answers the pages before the refused page and then the err;
// the over-bound page (CXER6324) and the repeated page (CXER6303) are never
// among its pages (https://github.com/cx-home/cx-platform-connector/issues/68,
// https://github.com/cx-home/cx-platform-connector/issues/71). A page yielded
// before its own refusal is data the caller has already taken in.

fn rr_db_gather(tag string, stmt string, bounds string) (int, string) {
	walk_each := "[= \$w [\$connector:walk-each \$c 'copy/list-rows' [do 'copy/list-rows' [after '0']]
              [?fn (\$page) [\$env:write-line [?str 'FN fail={\$page@fail} rows={[\$count \$page/rows/row]}']]]]]"
	gather := "[= \$w [\$connector:walk \$c 'copy/list-rows' [do 'copy/list-rows' [after '0']]]]
      [= \$_p [?for [in \$pg \$w] [yield [\$env:write-line [?match \$pg [case [err] [?str 'ERR {\$pg@code}']] [else [?str 'PAGE rows={[\$count \$pg/rows/row]}']]]]]]]"
	mut p := rr_db_order_program(stmt, bounds)
	assert p.contains(walk_each), 'the walk-each binding of rr_db_program is the one this arm replaces'
	p = p.replace(walk_each, gather).replace("[\$env:write-line [?str 'WALK {[\$name \$w]} fail={\$w@fail} pages={\$w@pages}']]",
		"[\$env:write-line 'WALK done']")
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'gather.cx')
	src := os.join_path(dir, 'src.db')
	os.write_file(prog, p.replace('@LIB@', rr_connector_lib()).replace('@SRC@', src)) or {
		panic(err)
	}
	r := os.execute('SRC_URL=sqlite://${src} ${rr_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	return r.exit_code, r.output
}

fn test_68_walk_never_answers_an_over_bound_page() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	stmt := 'SELECT id, k FROM src WHERE id > :after ORDER BY id LIMIT 2'
	rc, out := rr_db_gather('g1', stmt, ' [bounds items-per-page=1]')
	assert out.contains('ERR cx-err:CXER6324'), 'cx-platform-connector#68: walk over a two-row page under items-per-page=1 answers CXER6324: exit ${rc}: ${out}'
	assert out.count('PAGE ') == 0, 'cx-platform-connector#68: the over-bound page is never one of walk\'s pages (0 pages before the err): ${out}'
	rc2, ok := rr_db_gather('g2', stmt, ' [bounds items-per-page=2]')
	assert ok.count('PAGE ') == 3 && !ok.contains('ERR '), 'a page of exactly the bound is answered whole (5 rows, 2 a page: 3 pages, no err): exit ${rc2}: ${ok}'
}

fn test_71_walk_never_answers_a_repeated_page() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	rc, out := rr_db_gather('gc', 'SELECT id, k FROM src WHERE :after = :after ORDER BY id LIMIT 2', '')
	assert out.contains('ERR cx-err:CXER6303'), 'cx-platform-connector#71: a walk whose continuation repeats answers CXER6303: exit ${rc}: ${out}'
	assert out.count('PAGE ') == 1, 'cx-platform-connector#71: the repeated page is never answered a second time (1 page, page 1 only): ${out}'
}

// ════════════════════════════════════════════════════════════════════════════
// #75 — sync:run appended each delta with its own durable journal:append, and
// on a file:// store each append waited on its own device flush (F_FULLFSYNC
// on macOS, 7-12 ms a record; 12,000 records 84.7 s, Python ~0.3 s). RULED
// design-connector45c 23:34 ET 12-07 (RULING (OPERATOR) BATCH-EXISTS): each
// delta is appended at durability 'none' and the run's ONE expect-pos commit
// at the store's level makes them durable — one device flush a run. The
// orders-db reference at 100 rows a page, seeded with 3 orders and with
// 3 + 300: the wall time the 300 more records add beyond the CPU they add is
// the time spent waiting on the device; it must stay under 3 ms a record
// (one fsync'd append a record reads 5-10 ms a record on box-2's SSD)
// (https://github.com/cx-home/cx-platform-connector/issues/75).

// rr_capture_times answers the capture's wall and CPU (user + sys) seconds
fn rr_capture_times(tag string, extra int) (f64, f64, string) {
	dir := rr_dir(tag)
	defer {
		os.rmdir_all(dir) or {}
	}
	rr_orders_db(dir, '')
	seed := os.join_path(dir, 'mock', 'orders-seed.cx')
	s := os.read_file(seed) or { panic(err) }
	anchor := "  [= \$n [\$sql-query \$db 'SELECT count(*) AS n FROM orders']]"
	assert s.contains(anchor)
	mut rows := ''
	for i in 0 .. extra {
		rows += "  [= \$_ [\$sql-exec \$db 'INSERT OR REPLACE INTO orders VALUES (?, ?, ?, ?)' 'x-${i + 100}' 'c${i}' '1.00' '2026-09-14T09:00:00Z']]\n"
	}
	os.write_file(seed, s.replace(anchor, rows + anchor)) or { panic(err) }
	feat := os.join_path(dir, 'orders-db.feature.cxd')
	f := os.read_file(feat) or { panic(err) }
	assert f.contains('size=2]') && f.contains('LIMIT 2"')
	os.write_file(feat, f.replace('size=2]', 'size=100]').replace('LIMIT 2"', 'LIMIT 100"')) or {
		panic(err)
	}
	sc := os.join_path(dir, 'scenario')
	g := '--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net'
	os.execute('cd ${sc} && ${rr_cx()} --allow-read --allow-write ../mock/orders-seed.cx 2>&1')
	run := os.execute('cd ${sc} && /usr/bin/time -p ${rr_cx()} ${g} capture.cx 2>&1')
	assert run.output.contains('status=:complete') && run.output.contains('records=${3 + extra}'), 'cx-platform-connector#75 ${tag}: the capture completes with every record: ${run.output}'
	// the program prints no newline after its answer: /usr/bin/time's lines
	// are read from the last `real ` on
	t := run.output.all_after_last('real ')
	wall := t.all_before('\n').trim_space().f64()
	cpu := t.all_after('user ').all_before('\n').trim_space().f64() +
		t.all_after('sys ').all_before('\n').trim_space().f64()
	assert wall > 0, 'cx-platform-connector#75 ${tag}: /usr/bin/time -p reads the run: ${run.output}'
	return wall, cpu, run.output
}

fn test_75_sync_run_does_not_wait_on_the_device_a_record() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	fw, fc, _ := rr_capture_times('sy-few', 0)
	mw, mc, out := rr_capture_times('sy-many', 300)
	wait_ms := ((mw - mc) - (fw - fc)) * 1000.0 / 300.0
	assert wait_ms < 3.0, 'cx-platform-connector#75: 300 more records wait ${wait_ms:.1f} ms each on the device beyond their CPU (3 records: wall ${fw:.2f} s cpu ${fc:.2f} s; 303: wall ${mw:.2f} s cpu ${mc:.2f} s) — one durable flush a delta; the run makes ONE: ${out.all_before('real').limit(300)}'
}

// ════════════════════════════════════════════════════════════════════════════
// #74 — a run that appended its deltas and died before its commit. sync.md
// §3.5: "mid-append — the deltas appended are on the journal and the watermark
// is unchanged; the run re-reads, and the already-appended deltas are
// suppressed by the index only if the index was committed — it was not, so
// they are re-appended as op=:change with an address equal to the prior one";
// "after append, before commit — the same as mid-append, for the whole run".
// The restart re-appended them as op=:create, so a consumer acting on creates
// acted twice. The state is made exactly: the orders-db reference captures its
// 3 orders (deltas on stream orders-db/orders), then its deployment is renamed,
// so the next capture reads a watermark stream nothing committed
// (sync:<deployment>/<source>) over the SAME deltas stream — its 3 deltas are
// on the journal and no watermark or index names them. The restart must
// answer create=0 change=3, never create=3
// (https://github.com/cx-home/cx-platform-connector/issues/74).

fn test_74_a_restart_over_appended_uncommitted_deltas_reappends_them_as_change_not_create() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	dir := rr_dir('sy-restart')
	defer {
		os.rmdir_all(dir) or {}
	}
	rr_orders_db(dir, '')
	sc := os.join_path(dir, 'scenario')
	g := '--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net'
	os.execute('cd ${sc} && ${rr_cx()} --allow-read --allow-write ../mock/orders-seed.cx 2>&1')
	first := os.execute('cd ${sc} && ${rr_cx()} ${g} capture.cx 2>&1')
	assert first.output.contains('status=:complete') && first.output.contains('create=3'), 'cx-platform-connector#74: the first capture appends 3 creates: ${first.output}'
	host := os.join_path(dir, 'mock', 'orders-host.cx')
	h := os.read_file(host) or { panic(err) }
	assert h.contains('name=orders-db-sandbox')
	os.write_file(host, h.replace('name=orders-db-sandbox', 'name=orders-db-restart')) or { panic(err) }
	again := os.execute('cd ${sc} && ${rr_cx()} ${g} capture.cx 2>&1')
	assert again.output.contains('status=:complete') && again.output.contains('records=3'), 'cx-platform-connector#74: the restart reads the 3 orders again: ${again.output}'
	assert again.output.contains('create=0') && again.output.contains('change=3'), 'cx-platform-connector#74: the 3 deltas already on the journal with no committed watermark are re-appended as op=:change (address = prior), never as 3 more creates (sync.md §3.5): ${again.output}'
}

// ════════════════════════════════════════════════════════════════════════════
// #78 — sync over a PLACED store. A store over groups serves put-doc but not
// get-doc (CXER5012, distributed_store.md §5.5), so the first capture
// committed a watermark naming an index it can never read back, and every
// later run answered CXER6403 'the store does not hold it' — a capability
// refusal renamed into a corrupt-watermark verdict, which an operator answers
// with a reset and a re-create of every record. The orders-db reference over a
// one-voter placement (one store-serve daemon, groups placement + g1, the
// slot map routing every aggregate to g1): the two captures (r-1, then a
// restart) either equal the file:// transcript or are refused with the
// store's own CXER5012 before anything is committed — never CXER6403
// (https://github.com/cx-home/cx-platform-connector/issues/78).

const rr_placed_did = 'did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw'

fn rr_placed_serve(tag string) (&os.Process, int, string) {
	dir := rr_dir('ps-${tag}')
	salt := int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 300)
	hport := 43100 + 3 * salt
	xport := hport + 1
	voter := '[voter id=1 url="xsp://127.0.0.1:${xport}" did="${rr_placed_did}"]'
	cfg := os.join_path(dir, 'serve.cx')
	os.mkdir_all(os.join_path(dir, 'group')) or { panic(err) }
	os.write_file(cfg, '[cxstore-service
  [bind addr="127.0.0.1:${hport}"]
  [stores [store name="m" url="file://${dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${rr_placed_did}" seed-env="CX_RR_STORE_SEED"]
    [group name="placement" node=1 mount="m" tenant="system" dir="${dir}/group" log-durability=barrier ${voter}]
    [group name="g1" node=1 mount="m" tenant="tenant-books" dir="${dir}/group" log-durability=barrier ${voter}]]]') or {
		panic(err)
	}
	mut d := os.new_process('/bin/sh')
	d.set_args(['-c',
		'CX_RR_STORE_SEED=9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60 exec "${rr_cx()}" store-serve --config "${cfg}" --allow-all >"${dir}/serve.log" 2>&1'])
	d.run()
	testenv.reap_with_parent(d.pid.str())
	mut up := false
	for _ in 0 .. 150 {
		time.sleep(100 * time.millisecond)
		l := os.read_file(os.join_path(dir, 'serve.log')) or { '' }
		if l.contains('leads group placement in term') && l.contains('leads group g1 in term') {
			up = true
			break
		}
	}
	assert up, 'placed store-serve never led its groups: ${os.read_file(os.join_path(dir, 'serve.log')) or { '' }}'
	setup := os.join_path(dir, 'setup.cx')
	os.write_file(setup, "[?lib 'cx-platform/journal']
[?let [= \$p [\$journal:open \"cx-store+xsp://127.0.0.1:${xport}/m\" \"system\" {group: \"placement\" group-voters: \"xsp://127.0.0.1:${xport}\" xsp-did: \"${rr_mount_did}\" xsp-seed-env: \"CX_RR_MOUNT_SEED\"}]]
  [\$journal:append \$p [slot-map b=\"1\" [range from=\"0\" to=\"0\" group=\"g1\"] [range from=\"1\" to=\"1\" group=\"g1\"] [group name=\"g1\" voters=\"xsp://127.0.0.1:${xport}\"]] {actor: \"op\" authority: \"placement\" stream: \"cx:placement\"}]]") or {
		panic(err)
	}
	s := os.execute('CX_RR_MOUNT_SEED=${rr_mount_seed} ${rr_cx()} --allow-read --allow-env --allow-net=127.0.0.1:${xport} ${setup} 2>&1')
	assert s.output.contains('[entry'), 'the placement slot map: ${s.output}'
	return d, xport, dir
}

fn test_78_sync_over_a_placed_store_never_answers_a_refused_index_read_as_a_missing_index() {
	if !os.exists(rr_cx()) {
		eprintln('skip: no cx binary at ${rr_cx()}')
		return
	}
	mut d, xport, ddir := rr_placed_serve('sy-placed')
	dir := rr_dir('sy-placed')
	defer {
		os.rmdir_all(dir) or {}
	}
	url := 'cx-store+xsp://127.0.0.1:${xport}/m'
	rr_orders_db(dir, url)
	host := os.join_path(dir, 'mock', 'orders-host.cx')
	h := os.read_file(host) or { panic(err) }
	old := '{xsp-did: "${rr_mount_did}" xsp-seed-env: "CX_RR_MOUNT_SEED"}'
	assert h.contains(old)
	pl := 'placement: "true" group-voters: "xsp://127.0.0.1:${xport}" xsp-did: "${rr_mount_did}" xsp-seed-env: "CX_RR_MOUNT_SEED"'
	att := '[= \$j [\$journal:attach \$s "tenant-books"\n                {declare:'
	assert h.contains(att), 'the host attaches its journal on the store'
	// the placed form, as the issue's host: the store opened with placement=,
	// the journal opened over the same placement (a group journal)
	os.write_file(host, h.replace(old, '{${pl} tenant: "tenant-books"}').replace(att, '[= \$j [\$journal:open \$store-url "tenant-books"\n                {${pl} declare:')) or {
		panic(err)
	}
	sc := os.join_path(dir, 'scenario')
	g := '--allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net=127.0.0.1:${xport}'
	os.execute('cd ${sc} && ${rr_cx()} --allow-read --allow-write ../mock/orders-seed.cx 2>&1')
	r1 := os.execute('cd ${sc} && CX_RR_MOUNT_SEED=${rr_mount_seed} ${rr_cx()} ${g} capture.cx 2>&1')
	r2 := os.execute('cd ${sc} && CX_RR_MOUNT_SEED=${rr_mount_seed} ${rr_cx()} ${g} capture.cx 2>&1')
	rr_stop(mut d, ddir)
	both := 'r-1: ${r1.output}\nr-2: ${r2.output}'
	assert !both.contains('CXER6403'), 'cx-platform-connector#78: a store that refuses the index read (CXER5012) is never answered as a watermark naming an index the store does not hold (CXER6403): ${both}'
	refused := r1.output.contains('refused=cx-err:CXER5012') && r2.output.contains('refused=cx-err:CXER5012')
	equal := r1.output.contains('status=:complete') && r1.output.contains('create=3') && r2.output.contains('status=:complete')
	assert refused || equal, 'cx-platform-connector#78: over a placed store the captures equal the file:// transcript, or both are refused with the store\'s own CXER5012 before anything is committed: ${both}'
}
