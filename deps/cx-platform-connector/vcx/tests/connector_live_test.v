module main

import os
import testenv
import time

// connector_live_test.v — THE LIVE LANE for `cx-platform/connector`
// (spec/03-approved/platform/connector.md §10 "The live lane", §13.3's
// right-hand column; #1430, RULED: 728-CK-1…CK-10, 1085-e).
//
// Named in the spec and in `conformance/platform/connector.cxd` so the absence
// of these cases from the hermetic corpus is a NAMED LANDING rather than a
// gap. The stdlib corpus is hermetic — no grant=, no port, no clock — and a
// fixture that binds a port contends with every other suite under -j, which
// is the `http`/`net` precedent this file follows.
//
// Every DECISION these round trips take is already graded hermetically by the
// Ring 1 families (connector-001…connector-134): the walk's four stop reasons,
// the classification of a 429 and a 503, the budget window's edges, the token
// cadence, the schema bounds. What this file adds is the SOCKET — that the
// engine's loop, the shipped resilience directives and the mock's own
// behaviour compose into the answers §13.3 says they do.
//
// Boots `reference/acme/acme.mock.cx` (§13.1) as its own process, drives
// `reference/acme/acme.live.cx` against it, and asserts the [live …] element.
// Skipped when the cx binary is not built.

fn conn_pick_port() int {
	// Disjoint PID + nanosecond-salted band (25500-25599), the same shape
	// http_service_real_socket_test.v uses so concurrent `v test vcx/tests/`
	// processes do not collide; below the ephemeral range and clear of macOS
	// ALF / CI reserved ports.
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 25500 + int(salt)
}

// conn_root is the repo root, whichever directory the runner started the test
// from: `v tests/connector_live_test.v` runs from `vcx/`, and every path this
// lane names — the mock, the driver, the package — is repo-root-relative.
fn conn_root() string {
	mut d := os.abs_path('.')
	if os.base(d) == 'vcx' {
		d = os.dir(d)
	}
	return d
}

// acme_run_root — reference/acme/ left cx-private with cx-platform-xap's
// extraction (RULED: RS-12, RS-8, RS-7, RS-20; #1591 item K3): acme.mock.cx
// and acme.live.cx (which itself reads 'reference/acme/acme.feature.cxd'
// relative to its own CWD) still ASSUME a repo-root-relative reference/acme/,
// so this test runs them with the pinned checkout's root as that CWD once
// the local one is gone, rather than cx-private's own root.
fn acme_run_root() string {
	if os.is_dir(os.join_path(conn_root(), 'reference', 'acme')) {
		return conn_root()
	}
	return os.join_path(conn_root(), 'deps', 'cx-platform-xap')
}

// conn_cx is the RELEASE binary this branch's own build produced, not whatever
// `testenv.cx_bin()` finds first: a live lane graded against a stale `cx-dev`
// is a lane that proves nothing about this tree. It is the `cx` beside the
// `cx-dev` testenv resolves from its own @VMODROOT — the tree that compiled
// this test, deps/cx-core-code/vcx/target/ under the front door — and never
// <root>/vcx/target/cx, which nothing has built since the core-code
// extraction: a leftover there graded 36ee2bb1e's lanes with a pre-SEC-1
// binary (#1682).
fn conn_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

fn conn_curl_available() bool {
	return os.execute('which curl').exit_code == 0
}

// conn_spawn_mock launches the §13.1 mock and waits for its readiness probe.
fn conn_spawn_mock(port int, state string) int {
	// ONE command, backgrounded, with EVERY standard descriptor redirected and
	// no `cd` in front of it. The shape is load-bearing: `cd X && CMD >f 2>&1 &`
	// backgrounds a SUBSHELL whose own stdout is still the pipe `os.execute`
	// created, so the execute blocks until the mock exits — measured, as a live
	// lane that sat at 0% CPU for ninety minutes. This is the shape
	// http_service_real_socket_test.v has always used.
	mock := os.join_path(acme_run_root(), 'reference', 'acme', 'acme.mock.cx')
	cmd := 'CX_ACME_PORT=${port} CX_ACME_STATE=${state} ${conn_cx()} --allow-read --allow-write --allow-net --allow-env --allow-clock ${mock} >/tmp/cx-acme-mock.${port}.out 2>&1 </dev/null & echo \$!'
	res := os.execute(cmd)
	if res.exit_code != 0 {
		panic('acme mock spawn failed: ${res.output}')
	}
	pid := res.output.trim_space().int()
	mut waited := 0
	for waited < 60 {
		probe := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 1 http://127.0.0.1:${port}/__ping__')
		if probe.exit_code == 0 && probe.output.trim_space() == '200' {
			return pid
		}
		time.sleep(100 * time.millisecond)
		waited++
	}
	panic('acme mock never bound on ${port} (pid ${pid})\n${os.read_file("/tmp/cx-acme-mock.${port}.out") or { "(no output)" }}')
}

fn conn_kill(pid int) {
	if pid > 0 {
		os.execute('kill -9 ${pid} 2>/dev/null')
	}
}

// ── the one live round trip ───────────────────────────────────────────────

fn test_connector_live_against_the_in_tree_mock() {
	if !conn_curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	port := conn_pick_port()
	state := os.join_path(os.temp_dir(), 'cx-acme-live-${time.now().unix_milli()}')
	os.mkdir_all(state) or { panic(err) }
	defer {
		os.rmdir_all(state) or {}
	}
	pid := conn_spawn_mock(port, state)
	defer {
		conn_kill(pid)
	}

	// The scoped grant: a bare --allow-net does not reach loopback or a private
	// range (net.md §4.5), so a deployment pointing a connector at an INTERNAL
	// system must scope the grant to it — and the §13.1 mock IS loopback
	// (connector.md §11, the `net` row).
	run := os.execute('cd ${acme_run_root()} && CX_ACME_PORT=${port} PROD=acme-secret EVENTS=acme-bearer ${conn_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} reference/acme/acme.live.cx')
	out := run.output
	assert run.exit_code == 0, 'acme.live.cx exited ${run.exit_code}:\n${out}'

	// §13.3 row 1 — a real machine token from the mock's token endpoint (CK-7).
	assert out.contains('[token type=Bearer present=true]')
		|| out.contains("[token type='Bearer' present=true]"), 'no minted token in:\n${out}'

	// §13.3 row 3 — the same three cursor pages, over the socket. The third
	// page carries no cursor, so the walk stops :absent and yields three.
	assert out.contains('[contacts pages=3]'), 'expected three cursor pages in:\n${out}'

	// §13.3 row 4 — the Link walk: page one carries rel="next", page two does
	// not, so the walk stops :absent and yields two.
	assert out.contains('[events pages=2]'), 'expected two Link pages in:\n${out}'

	// §13.3 row 5 — the mock answers 429 with `Retry-After: 2` on the FIRST
	// POST and 201 on the retry. `classify` is what lets the shipped [?retry]
	// see the 429 at all (http.md §2.4: a non-2xx is a VALUE).
	assert out.contains('[created status=201]') || out.contains("[created status='201']"),
		'expected the retried POST to answer 201 in:\n${out}'

	// §13.3 row 7 — /v3/flaky answers 503, 503, 200: three attempts, two waits.
	assert out.contains('[flaky status=200]') || out.contains("[flaky status='200']"),
		'expected the flaky endpoint to answer 200 on the third attempt in:\n${out}'

	// The waits are REAL waits (code.md §10.2.1: a [?retry] that loops without
	// waiting is the retry storm the directive exists to prevent). The 429
	// carried `Retry-After: 2`, so the elapsed clock is at least two seconds
	// once the directive reads the attribute; the bound asserted here is the
	// BACKOFF alone (100ms exponential over two ladders), because §1.3 records
	// that the evaluator's `retry-after=` read is a named landing.
	elapsed := conn_elapsed_ms(out)
	assert elapsed >= 100, 'the retry ladder took ${elapsed}ms — no wait was taken:\n${out}'

	// §3.6 — the schema document, fetched and bounded.
	assert out.contains("[schema head='schema' fields=3]") || out.contains('[schema head=schema fields=3]'),
		'expected a three-field discovered schema in:\n${out}'

	// §6.2 — `open` is idempotent per (deployment, feature, tenant): the second
	// open answers the SAME live handle with the same token cache.
	assert out.contains('[open-idempotent true]'), 'open was not idempotent in:\n${out}'

	// §4.4 — one audit record per outbound CALL, on the reserved cx:audit
	// stream. Per CALL, not per attempt and not per PAGE: §4.4's own example
	// record is a three-page list-contacts walk carrying `pages=3`. This driver
	// makes four such calls — two walks (list-contacts, list-events) and two
	// runs (create-contact, probe-flaky) — so the count is exactly four.
	// `token` and `describe` emit none: §11 gives the `write` capability to
	// `run` and `walk` alone, and a verb that cannot write cannot record.
	// The element carries `bound=` after the count, so match the ATTRIBUTE and
	// not a closing bracket that is not there.
	assert out.contains("[audit records='4'") || out.contains('[audit records=4 '),
		'expected exactly four audit records (two walks + two runs) in:\n${out}'
}

// conn_elapsed_ms reads the [retry-elapsed-ms N] the driver prints.
fn conn_elapsed_ms(out string) int {
	marker := '[retry-elapsed-ms '
	i := out.index(marker) or { return -1 }
	rest := out[i + marker.len..]
	j := rest.index(']') or { return -1 }
	return rest[..j].trim_space().int()
}

// ── the binary the lane grades (#1682, RULED: CXF-8) ─────────────────────
//
// The lane must run the RELEASE binary the build that compiled this test
// produced: the `cx` beside the `cx-dev` that `testenv` resolves from its own
// @VMODROOT — deps/cx-core-code/vcx/target/ under the front door. Since the
// core-code extraction nothing builds <root>/vcx/target/cx, so a file at that
// path is a leftover from before it: the post-merge run on 36ee2bb1e graded
// these lanes with one (commit a300db043, pre-SEC-1) and both failed.
fn test_the_lane_runs_this_trees_release_build() {
	want := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.exists(want) {
		eprintln('SKIP: cx binary not built')
		return
	}
	assert conn_cx() == want, 'the lane would run ${conn_cx()}, not this tree\'s release build ${want}'
}

// ── kind=ftp over a LIVE FTPS drop (connector.md §3.14; #1458, RULED: 1430-e) ──
//
// connector-800 … 849 grade every DECISION kind=ftp takes with no peer; this
// is the round trip they cannot reach: the kit's public open/run/describe
// driving the adapter's executing arms — open-link over cx-platform/ftp's
// session with the transport map's TLS and the declared anonymous scheme
// (§3.14.1: a scheme that binds nothing, refused at no boot), perform's
// listing page and file transfer, and discovery as a listing — against the
// module's own in-process FTPS test server, booted INSIDE the program on
// 127.0.0.1 with a TLS identity generated here at run time (no key is
// committed; the system openssl is the one test-time dependency, as it is for
// cx-platform-net's loopback pair). Loopback only, and the grant names it.
// ── the ingest's own MOCK SYSTEM, served (connector.md §6.3, §10;
// cx-private#1482, RULED: STREAM-1) ──
//
// ingest emits, beside the feature, a [mock-system] answering each operation's
// documented example, and `mock-answer` is its pure half. This mounts it under
// one catch-all [?http-service] resource per method — the whole mock — and runs
// the ingested connector's verbs against it over a real loopback socket: a
// connector graded with no vendor sandbox, from the description alone.
const mock_openapi = "[openapi version='3.1.0' [info title='Acme' version='1']
  [paths [path route='/contacts'
           [operation method=GET id='listContacts' summary='List contacts'
             [response status=200 example='{\"items\":[{\"id\":\"c-1\"}]}']]
           [operation method=POST id='createContact' summary='Create a contact'
             [parameter name='email' in='body' type='string' example='ada@example.test']]]
         [path route='/contacts/{id}'
           [operation method=GET id='getContact' summary='Get a contact'
             [parameter name='id' in='path' type='string' example='c-1']
             [response status=200 example='{\"id\":\"c-1\",\"email\":\"ada@example.test\"}']]]]]"

const mock_serve_program = r"
[?lib 'cx-platform/connector' as=connector]
[?let [= $sk [$connector:ingest OPENAPI]]
      [= $m [$first [?for [in $x $sk/*] [where [= [$name $x] 'mock-system']] [yield $x]]]]
  [?http-service on=http port=PORT name='acme-mock'
    [bind-host '127.0.0.1']
    [block true]
    [resource [get '/*'] [$connector:mock-answer $m $request]]
    [resource [post '/*'] [$connector:mock-answer $m $request]]]]
"

const mock_client_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?let [= $sk [$connector:ingest OPENAPI]]
      [= $f [$first [?for [in $x $sk/*] [where [= [$name $x] 'feature']] [yield $x]]]]
      [= $j [$journal:open 'mem://acme-mock/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17']
                 [?element 'features' $f] $j
                 [connector [binding feature=acme gateway=acme-api base-url='http://127.0.0.1:PORT']]]]
      [= $c [$connector:open $host 'acme']]
      [= $got [$connector:run $c 'acme/get-contact' [do 'acme/get-contact' [id 'c-1']]]]
      [= $made [$connector:run $c 'acme/create-contact' [do 'acme/create-contact' [email 'ada@example.test']]]]
  [probe [get [?splice ($got)]] [create [?match $made [case [err] 'refused'] [else 'answered']]]]]
"

fn test_the_ingested_mock_system_serves_the_ingested_connector() {
	if !conn_curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	port := conn_pick_port()
	dir := os.join_path(os.temp_dir(), 'cx-conn-mock-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	serve := os.join_path(dir, 'mock.cx')
	client := os.join_path(dir, 'client.cx')
	os.write_file(serve, mock_serve_program.replace('OPENAPI', mock_openapi).replace('PORT', '${port}')) or { panic(err) }
	os.write_file(client, mock_client_program.replace('OPENAPI', mock_openapi).replace('PORT', '${port}')) or { panic(err) }
	res := os.execute('${conn_cx()} --allow-net=127.0.0.1:${port} ${serve} >${dir}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, res.output
	pid := res.output.trim_space().int()
	defer {
		conn_kill(pid)
	}
	mut up := false
	for _ in 0 .. 80 {
		probe := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 1 http://127.0.0.1:${port}/contacts')
		if probe.exit_code == 0 && probe.output.trim_space() == '200' {
			up = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert up, 'the mock system never answered on ${port}: ${os.read_file('${dir}/mock.out') or { '' }}'
	// the documented example, by method and path template — and a path the
	// description never named answers 404 rather than an invented record
	nf := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${port}/nowhere')
	assert nf.output.trim_space() == '404', nf.output
	r := os.execute('${conn_cx()} --allow-net=127.0.0.1:${port} --allow-clock --allow-env --allow-read --allow-write ${client}')
	out := r.output
	assert r.exit_code == 0, out
	// get-contact answers the operation's documented example, through the kit.
	// The body is a bytes value, written as its one 0x… image since
	// cx-core-data#56, so the example's text is read in that image.
	assert out.contains('ada@example.test'.bytes().hex()), out
	assert out.contains('"id":"c-1"'.bytes().hex()), out
	// create-contact: the description documents no response, so the mock
	// answers 501 naming the TODO — never a fabricated 201 — and the kit
	// classifies it as the refusal it is
	assert out.contains('[create refused]'), out
	todo := os.execute('curl -s -w " %{http_code}" --max-time 2 -X POST http://127.0.0.1:${port}/contacts')
	assert todo.output.contains('"todo":"example"') && todo.output.ends_with(' 501'), todo.output
}

const ftp_live_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/ftp' as=ftp]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-stdlib/io']
[?def feature-doc scope=private pure [returns element] ()
  [feature name=drop version='1'
    [verbs
      [verb name=list-orders via=orders-drop effect=observe op=list
        [summary 'List the partner drop.']
        [intent [do :list-orders]]]
      [verb name=fetch-order via=orders-drop effect=observe op=get
        [summary 'Fetch one order file.']
        [intent [do :fetch-order]]]
      [verb name=send-ack via=orders-drop effect=act op=put
        [summary 'Send one acknowledgement file.']
        [intent [do :send-ack]]]]
    [source
      [gateway name=orders-drop kind=ftp auth=anonymous rung=snapshot-diff
        root='/srv/drop' tls=:explicit mode=:passive
        [transfer max-bytes=1048576 max-seconds=60 stall-seconds=10]
        [paginate style=listing max-pages=10 path='in' page-size=2]]]]]
[?let [= $j [$journal:open 'mem://ftp-drop/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $cert [$io:read-file 'CERT']]
      [= $key [$io:read-file 'KEY']]
      [= $srv [$ftp:test-server [ftp-test-server tls=:explicit cert=$cert key=$key anonymous=true
                 [file path='/srv/drop/in/orders-1.csv' data='id,qty\n1,2\n']
                 [file path='/srv/drop/in/orders-2.csv' data='id,qty\n3,4\n']
                 [file path='/srv/drop/in/orders-3.csv' data='x']]]]
      [= $t {transport: {tls: {ca: $cert, server-name: 'localhost'}}}]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17']
                 [?element 'features' [$feature-doc]] $j
                 [connector [binding feature=drop gateway=orders-drop host='127.0.0.1' port=$srv@port]]]]
      [= $c [$connector:open $host 'drop' $t]]
      [= $l [$connector:run $c 'drop/list-orders' [do 'drop/list-orders'] $t]]
      [= $g [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/orders-2.csv']] $t]]
      [= $p [$connector:run $c 'drop/send-ack' [do 'drop/send-ack' [path 'in/ack-1.csv'] [data 'ack,1\nack,2\n']] $t]]
      [= $pg [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/ack-1.csv']] $t]]
      [= $s [$connector:describe $c 'orders-drop' $t]]
      [= $sd [$connector:describe $c 'orders-drop'
               [$map-put [$map-put $t 'against' [feature name=drop version='1' [nouns [noun name=order [field name=id type=text]]]]] 'noun' 'order']]]
      [= $stop [$ftp:test-server-stop $srv]]
  [probe [list [?splice ($l)]] [get [?splice ($g)]] [put [?splice ($p)]] [put-back [?splice ($pg)]] [schema [?splice ($s)]] [against [?splice ($sd)]]]]
"

fn test_kind_ftp_runs_over_a_live_ftps_drop() {
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	openssl := os.find_abs_path_of_executable('openssl') or {
		panic('connector_live_test: `openssl` not found on PATH — the kind=ftp test generates its loopback TLS identity at run time; install it, this test does not skip silently')
	}
	dir := os.join_path(os.temp_dir(), 'cx-conn-ftp-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	cert := os.join_path(dir, 'cert.pem')
	key := os.join_path(dir, 'key.pem')
	gen := os.execute('${openssl} req -x509 -newkey rsa:2048 -nodes -keyout ${key} -out ${cert} -days 1 -subj /CN=localhost -addext subjectAltName=DNS:localhost,IP:127.0.0.1')
	assert gen.exit_code == 0, 'openssl req failed: ${gen.output}'
	prog := os.join_path(dir, 'ftp_live.cx')
	os.write_file(prog, ftp_live_program.replace("'CERT'", "'${cert}'").replace("'KEY'", "'${key}'")) or {
		panic(err)
	}
	r := os.execute('${conn_cx()} --allow-net=127.0.0.1 --allow-read=${dir} --allow-clock ${prog}')
	out := r.output
	assert r.exit_code == 0, out
	// the first page of the listing walk: two entries in name order, the
	// directory not yet complete — the continuation is the last entry name
	assert out.contains("[listing path='/srv/drop/in' complete=false [entry name='orders-1.csv' kind=:file size=11"), out
	assert out.contains("[entry name='orders-2.csv'"), out
	assert !out.contains("orders-3.csv'"), 'the page holds page-size=2 entries: ${out}'
	// the transfer: the plan and the octets, over a protected data channel
	assert out.contains('[outcome ftp=get state=:ok [transfer path='), out
	assert out.contains('complete=true type=:binary bytes=11'), out
	// the transfer's [data] is bytes, written as its 0x… image (cx-core-data#56)
	assert out.contains('3,4'.bytes().hex()), out
	// a put carries the intent's [data] onto the call, line breaks and all,
	// and a get of the same path answers exactly those octets
	// (cx-platform-connector#40: before it, a put wrote an empty file)
	assert out.contains('[put [outcome ftp=put state=:ok'), out
	assert out.contains("[put-back [outcome ftp=get state=:ok [transfer path='in/ack-1.csv'"), out
	assert out.contains('ack,1\nack,2\n'.bytes().hex()), out
	// discovery: a listing describes no fields
	assert out.contains('[schema empty=true]'), out
	// describe against the pinned package (§6.3a, cx-private#1484): the same
	// ingest-diff report, the pinned noun read against the discovered schema
	assert out.contains("[against [ingest-diff from='1' to=discovered"), out
	assert out.contains('[field-dropped name=id type=text]'), out
}

// ── kind=sftp over a LIVE SSH/SFTP drop (connector.md §3.13; cx-private#1803
// item 4, RULED: STREAM-1) ──
//
// The kind=ftp test's twin. connector-7xx/9102's families grade every
// DECISION kind=sftp takes with no peer; nothing drove its executing arms, and
// three defects lived there unseen: the deployment's [gateway host= port=
// user= root= [known-hosts …]] was dropped on the way to the engine's binding
// row (every call refused CXER6320 "bound with no host="), the path below the
// root kept its leading slash ($str-slice is 1-based: /srv/drop/in became
// /in, refused CXER6705), and the page sorted with a comparator closure $sort
// does not take (CXER4901) and compared names with an ordered `>` that is
// numeric only. This drives open, run (one listing page), walk (two pages,
// the second after the continuation), a fetch, and describe through the kit's
// public verbs, against cx-platform/sftp's own in-process SSH/SFTP server on
// 127.0.0.1 seeded out of name order, the credential a handle the env
// provider resolves and the host key pinned by the row the server answered.
const sftp_live_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/sftp' as=sftp]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-stdlib/bytes' as=bytes]
[?def feature-doc scope=private pure [returns element] ()
  [feature name=drop version='1'
    [verbs
      [verb name=list-orders via=orders-drop effect=observe op=list
        [summary 'List the partner drop.']
        [intent [do :list-orders]]]
      [verb name=fetch-order via=orders-drop effect=observe op=get
        [summary 'Fetch one order file.']
        [intent [do :fetch-order]]]
      [verb name=send-ack via=orders-drop effect=act op=put
        [summary 'Send one acknowledgement file.']
        [intent [do :send-ack]]]]
    [source
      [gateway name=orders-drop kind=sftp auth=password rung=snapshot-diff
        root='/srv/drop' known-hosts='drop-known-hosts'
        [transfer max-bytes=1048576 max-seconds=60 stall-seconds=10]
        [paginate style=listing max-pages=10 path='in' page-size=2]]]]]
[?let [= $j [$journal:open 'mem://sftp-drop/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $srv [$sftp:test-server [sftp-tree
                 [user name=drop password='drop-live-pw']
                 [dir path='/srv'] [dir path='/srv/drop'] [dir path='/srv/drop/in'] [dir path='/srv/drop/out']
                 [file path='/srv/drop/in/orders-2.csv' 'id,qty\n3,4\n']
                 [file path='/srv/drop/in/orders-3.csv' 'x']
                 [file path='/srv/drop/in/orders-1.csv' 'id,qty\n1,2\n']]]]
      [= $dep [deployment name=sftp-drop
                [runtime
                  [secrets [provider name=drop kind=env]]
                  [authz tenant=tenant-17
                    [delegation d-drop [tenant tenant-17] [from [principal drop-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:drop'] [assurance :t1] [signature s]]]
                  [connectors
                    [connector feature=drop
                      [gateway name=orders-drop host='127.0.0.1' port=$srv@port user='drop'
                        [known-hosts [host name='127.0.0.1' port=$srv@port algorithm=$srv@algorithm fingerprint=[$string $srv@fingerprint]]]]
                      [tenant name=tenant-17
                        [credential gateway=orders-drop handle='handle:drop/sftp-drop-pw']]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' [$feature-doc]] $dep $j]]
      [= $c [$connector:open $host 'drop' {tenant: 'tenant-17'}]]
      [= $l [$connector:run $c 'drop/list-orders' [do 'drop/list-orders']]]
      [= $w [$connector:walk $c 'drop/list-orders' [do 'drop/list-orders']]]
      [= $g [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/orders-2.csv']]]]
      [= $p [$connector:run $c 'drop/send-ack' [do 'drop/send-ack' [path 'out/ack-1.csv'] [data 'ack,1\nack,2\n']]]]
      [= $sent [$sftp:test-server-file $srv '/srv/drop/out/ack-1.csv']]
      [= $pb [$connector:run $c 'drop/send-ack' [do 'drop/send-ack' [path 'out/ack-2.bin'] [data [$bytes:from-hex '00ff0a0d10']]]]]
      [= $m [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/missing.csv']]]]
      [= $sentb [$sftp:test-server-file $srv '/srv/drop/out/ack-2.bin']]
      [= $s [$connector:describe $c 'orders-drop']]
      [= $stop [$sftp:test-server-stop $srv]]
  [probe [list [?splice ($l)]] [walk [?splice [?match $w [case [err] ($w)] [else [?to-sequence $w]]]]] [get [?splice ($g)]] [put [?splice ($p)]] [sent [$string $sent]] [sent-bytes [$string $sentb]] [missing [?splice [?match $m [case [err] ([$string $m@code], [?for [in $c $m/cause/err] [yield [$string $c@code]]])] [else ($m)]]]] [schema [?splice ($s)]]]]
"

fn test_kind_sftp_runs_over_a_live_sftp_drop() {
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	dir := os.join_path(os.temp_dir(), 'cx-conn-sftp-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'sftp_live.cx')
	os.write_file(prog, sftp_live_program) or { panic(err) }
	r := os.execute('SFTP_DROP_PW=drop-live-pw ${conn_cx()} --allow-net=127.0.0.1 --allow-env --allow-clock ${prog}')
	out := r.output
	assert r.exit_code == 0, out
	assert !out.contains('[err '), out
	// one page: two entries in name order (seeded 2, 3, 1), not yet complete
	assert out.contains("[list [outcome sftp=list state=:ok [listing path='/srv/drop/in' complete=false [entry name='orders-1.csv' kind=:file size=11"), out
	// the walk's second page is the member after the continuation, complete
	assert out.contains("[listing path='/srv/drop/in' complete=true [entry name='orders-3.csv' kind=:file size=1"), out
	// the transfer: the plan and the octets, the path under the root
	assert out.contains("[outcome sftp=get state=:ok [transfer path='in/orders-2.csv'"), out
	assert out.contains('complete=true bytes=11'), out
	// the transfer's [data] is bytes, written as its 0x… image (cx-core-data#56)
	assert out.contains('3,4'.bytes().hex()), out
	// a put carries the intent's [data] onto the call, line breaks and all,
	// and the file on the drop holds exactly those octets
	// (cx-platform-connector#40: before it, a put wrote an empty file)
	assert out.contains("[put [outcome sftp=put state=:ok [transfer path='out/ack-1.csv'"), out
	assert out.contains('[sent \'0x${'ack,1\nack,2\n'.bytes().hex()}\']'), out
	// a bytes payload is written as its octets, not as its 0x… image
	assert out.contains("[sent-bytes '0x00ff0a0d10']"), out
	// a missing file is §3.13.3's :not-found row — CXER6307, not retryable —
	// and not the module's own code passed through (cx-platform-connector#41)
	assert out.contains("[missing 'cx-err:CXER6307'"), out
	// discovery: a listing describes no fields
	assert out.contains('[schema empty=true]'), out
}

// ── [transport encryption=:openpgp] over a LIVE SSH/SFTP drop (connector.md
// §3.13.10; cx-core-code#158, the integration record's encrypted-transport
// rows) ──
//
// The partner's file is encrypted to this side's key and signed with the
// partner's, by gnupg (conformance/platform/fixtures/openpgp/README.md). The
// gateway names two HANDLES; the env provider resolves them at the effect
// point, so the deployment document below carries no key — the program text
// holds no key material, and neither does any audit record. A get answers the
// plaintext and the partner's fingerprint; an unsigned file refuses CXER6328;
// a put signs with this side's key and encrypts to the partner's, and the
// partner's key (read here, standing in for the partner) decrypts it and
// finds this side's signature. gnupg's own reading of a put is in the
// fixture's transcript.txt.
const sftp_pgp_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/sftp' as=sftp]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-stdlib/bytes' as=bytes]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/openpgp' as=openpgp]
[?lib 'cx-stdlib/cx' as=cx]
[; one octet of the encrypted body flipped, past the packet headers. An err is read
   inline with [?match] — handed to a helper as an operand it would propagate ]
[?def tamper scope=private pure [returns bytes] ($b)
  [?let [= $n [$bytes:length $b]]
        [= $old [$bytes:to-hex [$bytes:slice $b [- $n 40] [- $n 39]]]]
    [$bytes:concat ([$bytes:slice $b 0 [- $n 40]], [$bytes:from-hex [?if [= $old 'ff'] [then '00'] [else 'ff']]], [$bytes:slice $b [- $n 39] $n])]]]
[?def feature-doc scope=private pure [returns element] ()
  [feature name=drop version='1'
    [verbs
      [verb name=fetch-order via=orders-drop effect=observe op=get
        [summary 'Fetch one order file.']
        [intent [do :fetch-order]]]
      [verb name=send-ack via=orders-drop effect=act op=put
        [summary 'Send one acknowledgement file.']
        [intent [do :send-ack]]]]
    [source
      [gateway name=orders-drop kind=sftp auth=password rung=snapshot-diff
        root='/srv/drop' known-hosts='drop-known-hosts'
        [transfer max-bytes=1048576 max-seconds=60 stall-seconds=10]
        [transport encryption=:openpgp key-handle='handle:drop/pgp-key' verify-with='handle:drop/vendor-pub']
        [paginate style=listing max-pages=10 path='in' page-size=2]]]]]
[?let [= $j [$journal:open 'mem://sftp-pgp/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $srv [$sftp:test-server [sftp-tree
                 [user name=drop password='drop-live-pw']
                 [dir path='/srv'] [dir path='/srv/drop'] [dir path='/srv/drop/in'] [dir path='/srv/drop/out']
                 [file path='/srv/drop/in/orders-7.csv.gpg' [$io:read-file-bytes 'FIX/orders-7.csv.gpg']]
                 [file path='/srv/drop/in/orders-8.csv.gpg' [$io:read-file-bytes 'FIX/orders-8-unsigned.csv.gpg']]
                 [file path='/srv/drop/in/orders-9.csv.gpg' [$io:read-file-bytes 'FIX/orders-9-wrong-signer.csv.gpg']]
                 [file path='/srv/drop/in/orders-7-tampered.csv.gpg' [$tamper [$io:read-file-bytes 'FIX/orders-7.csv.gpg']]]]]]
      [= $dep [deployment name=sftp-pgp
                [runtime
                  [secrets [provider name=drop kind=env]]
                  [authz tenant=tenant-17
                    [delegation d-drop [tenant tenant-17] [from [principal drop-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:drop'] [assurance :t1] [signature s]]]
                  [connectors
                    [connector feature=drop
                      [gateway name=orders-drop host='127.0.0.1' port=$srv@port user='drop'
                        [known-hosts [host name='127.0.0.1' port=$srv@port algorithm=$srv@algorithm fingerprint=[$string $srv@fingerprint]]]]
                      [tenant name=tenant-17
                        [credential gateway=orders-drop handle='handle:drop/sftp-drop-pw']]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' [$feature-doc]] $dep $j]]
      [= $c [$connector:open $host 'drop' {tenant: 'tenant-17'}]]
      [= $g [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/orders-7.csv.gpg']]]]
      [= $u [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/orders-8.csv.gpg']]]]
      [= $w [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/orders-9.csv.gpg']]]]
      [= $x [$connector:run $c 'drop/fetch-order' [do 'drop/fetch-order' [path 'in/orders-7-tampered.csv.gpg']]]]
      [= $p [$connector:run $c 'drop/send-ack' [do 'drop/send-ack' [path 'out/ack-7.csv'] [data 'ack,7\nack,8\n']]]]
      [= $sent [$sftp:test-server-file $srv '/srv/drop/out/ack-7.csv']]
      [= $back [$openpgp:decrypt [$bytes:to-string-utf8 $sent] [$io:read-file 'FIX/rsa.sec.asc'] {verify-with: [$io:read-file 'FIX/ed.pub.asc']}]]
      [= $stop [$sftp:test-server-stop $srv]]
      [= $records [$str-join [?for [in $e [$journal:since $j 0 'cx:audit']] [yield [$cx:serialize $e]]] ' ']]
  [probe [get [?splice ($g)]] [unsigned [?splice [?match $u [case [err] ([$string $u@code], [$string $u@attempts], [?for [in $c $u/cause/err] [yield [$string $c@code]]])] [else ($u)]]]] [wrong-signer [?splice [?match $w [case [err] ([$string $w@code], [$string $w@attempts], [?for [in $c $w/cause/err] [yield [$string $c@code]]])] [else ($w)]]]] [tampered [?splice [?match $x [case [err] ([$string $x@code], [$string $x@attempts], [?for [in $c $x/cause/err] [yield [$string $c@code]]])] [else ($x)]]]]
         [refusal-messages [$string [?else $u@message '']] [$string [?else $w@message '']] [$string [?else $x@message '']]]
         [put [?splice ($p)]] [armored [$str-starts-with [$bytes:to-string-utf8 $sent] '-----BEGIN PGP MESSAGE-----']]
         [back [$bytes:to-hex [$map-get $back 'data']] [$string [$map-get [$first [$map-get $back 'signatures']] 'fingerprint']]]
         [records-carry-openpgp [$str-contains $records 'encryption=:openpgp']]
         [records-carry-a-key [or [$str-contains $records 'PGP'] [or [$str-contains $records 'BEGIN'] [$str-contains $records 'KEYBODY']]]]
         [records-carry-the-plaintext [$str-contains $records '7,3']]]]
"

fn test_kind_sftp_openpgp_transport_over_a_live_drop() {
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	// this repository's fixture, wherever the suite runs from (the front door runs it from its
	// own root, against deps/cx-platform-connector)
	fix := os.join_path(os.dir(os.dir(os.dir(@FILE))), 'conformance', 'platform', 'fixtures', 'openpgp')
	dir := os.join_path(os.temp_dir(), 'cx-conn-sftp-pgp-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'sftp_pgp.cx')
	// the keystore's two values: this side's secret key and the partner's
	// public key, each resolved by its handle and never in the program
	os.setenv('PGP_KEY', os.read_file(os.join_path(fix, 'ed.sec.asc')) or { panic(err) }, true)
	os.setenv('VENDOR_PUB', os.read_file(os.join_path(fix, 'rsa.pub.asc')) or { panic(err) }, true)
	defer {
		os.unsetenv('PGP_KEY')
		os.unsetenv('VENDOR_PUB')
	}
	// a line from the middle of the secret key's armor: no record may carry it
	sec := os.read_lines(os.join_path(fix, 'ed.sec.asc')) or { panic(err) }
	key_body := sec[sec.len / 2]
	// CX_CONNECTOR_LIB / CONNECTOR_CX (unset in every lane) run it against an unbuilt
	// connector.cx by path, as the pace arms do: by name it reads the binary's embedded
	// connector, which on a measurer's older cx is not the tip under test.
	mut src := sftp_pgp_program.replace("'FIX/", "'${fix}/").replace('KEYBODY', key_body)
	mut read := '--allow-read=${fix}'
	if os.getenv('CX_CONNECTOR_LIB') != '' {
		src = src.replace("[?lib 'cx-platform/connector' as=connector]", "[?lib '${pace_lib()}' as=connector]")
		read = '--allow-read'
	}
	os.write_file(prog, src) or { panic(err) }
	r := os.execute('SFTP_DROP_PW=drop-live-pw ${pace_cx()} --allow-net=127.0.0.1 --allow-env --allow-clock --allow-random ${read} ${prog}')
	out := r.output
	assert r.exit_code == 0, out
	assert !sftp_pgp_program.contains('KEY BLOCK'), 'the deployment document carries no key'
	// get: the plaintext gnupg encrypted, and the partner's fingerprint
	plain := os.read_file(os.join_path(fix, 'orders-7.csv')) or { panic(err) }
	assert out.contains("[get [outcome sftp=get state=:ok [transfer path='in/orders-7.csv.gpg'"), out
	assert out.contains('[data 0x${plain.bytes().hex()}]'), out
	assert out.contains("[openpgp signer='82BED64B0A7BB41202F850E1A53EFE5B6BA985BB' signed-at="), out
	assert out.contains("filename='orders-7.csv' verified=true]"), out
	// an unsigned file is not the partner's; a file signed by a key outside the
	// partner's ring is refused by cx-stdlib/openpgp; a flipped octet is the one
	// decryption failure — each refused once, never retried (attempts=1)
	assert out.contains("[unsigned 'cx-err:CXER0140' '1' 'cx-err:CXER6328']"), out
	assert out.contains("[wrong-signer 'cx-err:CXER0140' '1' 'cx-err:CXER7706']"), out
	assert out.contains("[tampered 'cx-err:CXER0140' '1' 'cx-err:CXER7703']"), out
	// cx-platform-connector#51 item (2), RULED (design-connector45b 22:20 / 22:25):
	// the wrapper stays CXER0140 with attempts=1 and the class code in [cause], but
	// its MESSAGE says what happened — a refusal that is not retryable, answered
	// once — never 'retry budget exhausted after 1 attempts' (a transient that ran out)
	assert out.contains("[refusal-messages 'refused, not retried: cx-err:CXER6328' 'refused, not retried: cx-err:CXER7706' 'refused, not retried: cx-err:CXER7703']"), out
	// put: armored, signed by this side, encrypted to the partner
	assert out.contains("[put [outcome sftp=put state=:ok [transfer path='out/ack-7.csv'"), out
	assert out.contains('[openpgp encrypted=true signed=true]'), out
	assert out.contains('[armored true]'), out
	assert out.contains("[back '${'ack,7\nack,8\n'.bytes().hex()}' '5F2A67E86BC5E17219859EC2D111248116C8978B']"), out
	// the records name the encryption and never a key
	assert out.contains('[records-carry-openpgp true]'), out
	assert out.contains('[records-carry-a-key false]'), out
	assert out.contains('[records-carry-the-plaintext false]'), out
}

// cx-platform-connector#32: kind=stream protocol=sse EXECUTES. Before it, the
// adapter's perform fell through to `$http:send` with the stream `[call]`,
// which refused CXER4539 (not a `[request]`) and the retry envelope reported
// it as an exhausted budget. The feed below is a real held-open SSE response
// (cx-platform/http's `sse`): it sends every event after the Last-Event-ID
// the connection carries, then ends the response. The walk drains two events
// per connection, resumes from the last event's id, and stops :absent on the
// drain that saw the end — five events over three pages, in order, once each.
const sse_feed_program = r"
[?lib 'cx-platform/http' as=http]
[?lib 'cx-stdlib/http-client' as=hc]
[?def after ($last) [?for [in $i (1, 2, 3, 4, 5)] [where [> $i $last]] [yield $i]]]
[?def last-id ($req)
  [?let [= $hs [$hc:headers-named $req 'Last-Event-ID']]
    [?if [= [$count $hs] 0] [then 0] [else [$str-to-int [$str-trim [$string [$first $hs]@value]]]]]]]
[?let [= $srv [$http:listen 'tcp://127.0.0.1:PORT']]
  [?for [in $ex [$http:accept-iter $srv]]
    [yield [?let [= $req [$http:exchange-request $ex]]
                 [= $s [$http:sse $ex {keep-alive: '0s'}]]
                 [= $h [$http:heartbeat $s]]
                 [= $sent [?for [in $i [$after [$last-id $req]]]
                            [yield [$http:send-event $s [?element 'event' [?attr 'id' [$string $i]] [?attr 'data' [$string $i]]]]]]]
             [$hc:close $s]]]]]
"

const sse_client_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?let [= $f [feature name=feed version='1'
              [verbs [verb name=watch via=feed effect=observe [summary 'Watch the feed.'] [intent [do :watch]]]]
              [source [gateway name=feed kind=stream auth=none rung=complete-ordered
                        protocol=sse path='/feed' heartbeat='2s' resume=event-id
                        [paginate style=resume max-pages=10 size=2]]]]]
      [= $j [$journal:open 'mem://feed/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j
                 [connector [binding feature=feed gateway=feed base-url='http://127.0.0.1:PORT']]]]
      [= $c [$connector:open $host 'feed']]
      [= $ps [?for [in $p [$connector:walk $c 'watch' [do 'feed/watch']]] [yield $p]]]
      [= $cs [?for [in $p $ps] [in $e $p/drain/event] [yield [$string $e@cursor]]]]
  [probe [pages [$count $ps]] [cursors [$str-join $cs ' ']] [errs [$count [?for [in $p $ps] [where [= [$name $p] 'err']] [yield $p]]]]]]
"

fn test_kind_stream_sse_runs_over_a_live_feed() {
	if !conn_curl_available() {
		eprintln('SKIP: curl not available')
		return
	}
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	port := conn_pick_port()
	dir := os.join_path(os.temp_dir(), 'cx-conn-sse-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	serve := os.join_path(dir, 'feed.cx')
	client := os.join_path(dir, 'client.cx')
	os.write_file(serve, sse_feed_program.replace('PORT', '${port}')) or { panic(err) }
	os.write_file(client, sse_client_program.replace('PORT', '${port}')) or { panic(err) }
	res := os.execute('${conn_cx()} --allow-net=127.0.0.1:${port} ${serve} >${dir}/feed.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, res.output
	pid := res.output.trim_space().int()
	defer {
		conn_kill(pid)
	}
	mut up := false
	for _ in 0 .. 80 {
		probe := os.execute('curl -s --max-time 1 -H "Last-Event-ID: 5" http://127.0.0.1:${port}/feed')
		if probe.exit_code == 0 || probe.output.contains(':') {
			up = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	assert up, 'the feed never answered on ${port}: ${os.read_file('${dir}/feed.out') or { '' }}'
	r := os.execute('${conn_cx()} --allow-net=127.0.0.1:${port} --allow-clock --allow-env --allow-read --allow-write ${client}')
	out := r.output
	assert r.exit_code == 0, out
	assert out.contains("[cursors '1 2 3 4 5']") || out.contains('[cursors "1 2 3 4 5"]'), 'every event once, in order: ${out}'
	assert out.contains('[pages 3]'), 'two events a drain, the third drain sees the end: ${out}'
	assert out.contains('[errs 0]'), out
}

// cx-platform-connector#33: kind=stream protocol=ws EXECUTES. The feed accepts
// the upgrade, sends three JSON messages and closes 1000. The drain reads them
// whole within the heartbeat, takes each one's resume token from the CXPath
// `resume='/cursor'` names, and the peer's close 1000 stops the walk :absent —
// one page, three events, no err.
// QQ stands for a double quote (a V raw string cannot hold one); the test writes it in.
const ws_feed_program = r"
[?lib 'cx-platform/http' as=http]
[?lib 'cx-stdlib/http-client' as=hc]
[?lib 'cx-stdlib/bytes']
[?let [= $srv [$http:listen 'tcp://127.0.0.1:PORT']]
  [?for [in $ex [$http:accept-iter $srv]]
    [yield [?let [= $c [$http:ws-accept $ex]]
                 [= $sent [?for [in $i (1, 2, 3)]
                            [yield [$hc:ws-send $c [message opcode=:text [payload [$bytes:from-string-utf8 [$concat '{QQcursorQQ: QQc' [$string $i] 'QQ}']]]]]]]]
             [$hc:ws-close $c 1000]]]]]
"

const ws_client_program = r"
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?let [= $f [feature name=feed version='1'
              [verbs [verb name=watch via=feed effect=observe [summary 'Watch the feed.'] [intent [do :watch]]]]
              [source [gateway name=feed kind=stream auth=none rung=complete-ordered
                        protocol=ws path='/feed' heartbeat='2s' resume='/cursor'
                        [paginate style=resume max-pages=10 size=5]]]]]
      [= $j [$journal:open 'mem://feed/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $j
                 [connector [binding feature=feed gateway=feed base-url='http://127.0.0.1:PORT']]]]
      [= $c [$connector:open $host 'feed']]
      [= $ps [?for [in $p [$connector:walk $c 'watch' [do 'feed/watch']]] [yield $p]]]
      [= $cs [?for [in $p $ps] [in $e $p/drain/event] [yield [$string $e@cursor]]]]
  [probe [pages [$count $ps]] [cursors [$str-join $cs ' ']] [errs [$count [?for [in $p $ps] [where [= [$name $p] 'err']] [yield $p]]]]]]
"

fn test_kind_stream_ws_runs_over_a_live_feed() {
	if !os.exists(conn_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	port := conn_pick_port()
	dir := os.join_path(os.temp_dir(), 'cx-conn-ws-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	serve := os.join_path(dir, 'feed.cx')
	client := os.join_path(dir, 'client.cx')
	os.write_file(serve, ws_feed_program.replace('PORT', '${port}').replace('QQ', '"')) or { panic(err) }
	os.write_file(client, ws_client_program.replace('PORT', '${port}')) or { panic(err) }
	res := os.execute('${conn_cx()} --allow-net=127.0.0.1:${port} ${serve} >${dir}/feed.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, res.output
	pid := res.output.trim_space().int()
	defer {
		conn_kill(pid)
	}
	time.sleep(1500 * time.millisecond)
	r := os.execute('${conn_cx()} --allow-net=127.0.0.1:${port} --allow-clock --allow-env --allow-read --allow-write ${client}')
	out := r.output
	assert r.exit_code == 0, '${out}\nfeed: ${os.read_file('${dir}/feed.out') or { '' }}'
	assert out.contains("[cursors 'c1 c2 c3']") || out.contains('[cursors "c1 c2 c3"]') || out.contains('[cursors c1 c2 c3]'), 'every message once, in order: ${out}'
	assert out.contains('[pages 1]'), 'the peer close 1000 ends the walk on its first drain: ${out}'
	assert out.contains('[errs 0]'), out
}

// ════════════════════════════════════════════════════════════════════════════
// #70 — PACING A WALK TO THE DEPLOYMENT'S BUDGET over a real socket
// (DESIGN-70, https://github.com/cx-home/cx-platform-connector/issues/70,
// SPEC-1 approved). A python3 vendor mock on an OS-chosen loopback port
// STAMPS every arrival (monotonic) and serves 60 one-item pages, style=cursor
// (page k's next_cursor is the cursor of page k+1: 'cur-00NN'); the gateway
// is bound [budget max=20 per=2s] — the vendor's window.
//
//   PACE    walk-each {pace: 30s}: [walked pages=60 rows=60]; elapsed between
//           2 x per and 3 x per + 0.5 s (4.0-6.5 s); the largest arrival count
//           in ANY sliding 2 s window is 20; the one record says paced=2.
//   REFUSE  no opt: the mock saw exactly 20 calls; the answer is CXER6307
//           scope=:vendor, retry-after <= 2 s, carrying a [resume] child whose
//           continuation is the cursor the mock issued for page 21.
//   TOTAL   {pace: 3s}: the first wait (~2 s) fits, the second would pass the
//           total: the err is answered after 40 calls carrying waited= (4.4,
//           4.5 — "with what was waited so far on it").
//
// CX_CONNECTOR_LIB / CONNECTOR_CX run them by path against an unbuilt
// connector.cx (unset in every lane). Skipped (named) without python3 / curl.

fn pace_cx() string {
	p := os.getenv('CONNECTOR_CX')
	if p != '' {
		return p
	}
	return conn_cx()
}

fn pace_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

const pace_mock = r'
import sys, json, time, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; N = 60
L = threading.Lock()
STAMPS = []
ENDS = []
# argv[2], optional: "a-b:ms,..." — pages a..b answer ms late (an uneven window);
# "a-b@ms" — pages a..b are counted as arriving ms after they reach the mock (a
# longer admission-to-arrival time, as a first call that pays the connect has)
DELAY = {}
LATE = {}
for part in (sys.argv[2] if len(sys.argv) > 2 else "").split(","):
    if part:
        into = LATE if "@" in part else DELAY
        pages, ms = part.replace("@", ":").split(":")
        a, b = (pages.split("-") + [pages])[:2]
        for k in range(int(a), int(b) + 1):
            into[k] = float(ms) / 1000.0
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
                return self.out(200, json.dumps({"calls": len(STAMPS), "stamps": STAMPS, "ends": ENDS}))
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        if u.path == "/items":
            c = q.get("cursor", [""])[0]
            k = int(c[4:]) if c.startswith("cur-") else 1
            if k in LATE:
                time.sleep(LATE[k])
            with L:
                STAMPS.append(time.monotonic())
            if k in DELAY:
                time.sleep(DELAY[k])
            body = {"items": [{"id": "i-%04d" % k}]}
            if k < N:
                body["next_cursor"] = "cur-%04d" % (k + 1)
            # stamped BEFORE the answer is written: never later than the walk can
            # read it (stamped after, a descheduled thread on a loaded box put
            # it past the next ask: the #95 count bar read 3 against 2)
            with L:
                ENDS.append(time.monotonic())
            return self.out(200, json.dumps(body))
        return self.out(404, "{\"error\":\"not found\"}")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

const pace_program = r"
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env']
[?lib 'cx-stdlib/time']
[?let [= $mode [$nth [$env:argv] 2]]
      [= $f [feature name=vendor version='1'
              [nouns [noun name=item [field name=id type=text]]]
              [verbs [verb name=list-items effect=observe via=api path='/items'
                       [summary 'Read the items, one a page.']
                       [intent [do :list-items]] [reads item]
                       [paginate style=cursor max-pages=100 path='/next_cursor' param=cursor]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='items']]]]
      [= $j [$journal:open 'mem://pace70/audit' 'tenant-1']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=pace
                [runtime
                  [connectors
                    [connector feature=vendor
                      [gateway name=api base-url='http://127.0.0.1:@PORT@' allow-insecure=true
                        [retry max=1 delay=10ms backoff=constant jitter=none]
                        [budget max=20 per=@PER@]]
                      [tenant name=tenant-1]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-1'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'vendor' {tenant: 'tenant-1'}]]
      [= $t0 [$time:monotonic-now]]
      [= $fn [?fn ($page) [$env:write-line 'FN']]]
      [= $w [?match $mode
              [case 'pace' [$connector:walk-each $c 'vendor/list-items' [do 'vendor/list-items'] $fn {pace: [$cx:parse '30s']}]]
              [case 'total' [$connector:walk-each $c 'vendor/list-items' [do 'vendor/list-items'] $fn {pace: [$cx:parse '3s']}]]
              [case 'bar-pace' [$connector:walk-each $c 'vendor/list-items' [do 'vendor/list-items'] $fn {pace: [$cx:parse '10m']}]]
              [else [$connector:walk-each $c 'vendor/list-items' [do 'vendor/list-items'] $fn]]]]
      [= $ms [/ [- [$time:monotonic-now] $t0] 1000000]]
      [= $recs [?to-sequence [$audit:query {module: 'connector'}]/audit]]
      [= $paced [$str-join [?to-sequence [?for [in $r $recs] [in $x ($r, $r//*)] [where [$present $x@paced]] [yield [$string $x@paced]]]] ',']]
      [= $guard [$str-join [?to-sequence [?for [in $r $recs] [in $x ($r, $r//*)] [where [$present $x@guard]] [yield [$string $x@guard]]]] ',']]
  [?do [$env:write-line [?match $w
         [case [err @code=$ec]
           [$concat 'WALK err code=' [$concat [$string $ec]
             [$concat ' scope=' [$concat [$string [?else $w@scope '']]
               [$concat ' retry-after=' [$concat [$string [?else $w@retry-after '']]
                 [$concat ' waited=' [$concat [$string [?else $w@waited '']]
                   [$concat ' resume=' [$str-join [?to-sequence [?for [in $x [?else $w/* ()]] [where [= [$name $x] 'resume']] [yield [$cx:serialize $x]]]] ',']]]]]]]]]]]
         [else [?str 'WALK {[$name $w]} pages={$w@pages} rows={$w@rows}']]]]
       [$env:write-line [?str 'MS {$ms}']]
       [$env:write-line [$concat 'PACED ' $paced]]
       [$env:write-line [$concat 'GUARD ' $guard]]]]
"

struct PaceRun {
mut:
	walk   string
	ms     i64
	paced  string
	guard  string // the walk's guard g at its end (its record's guard=, #96)
	fns    int
	calls  int
	stamps []f64 // the vendor's arrival instants, one a call (monotonic s)
	ends   []f64 // the instants the vendor began writing each answer (never after the walk read it)
	out    string
}

fn pace_drive(mode string) PaceRun {
	return pace_drive_per(mode, '2s')
}

// pace_drive_per runs the pace program under [budget max=20 per=<per>] — '2s' for the
// S1 arms, '1m' for DESIGN-70 S5's bar read (the issue's own numbers).
fn pace_drive_per(mode string, per string) PaceRun {
	return pace_drive_delayed(mode, per, '')
}

// pace_drive_delayed is pace_drive_per with the mock answering some pages late
// (`delay` = 'a-b:ms,...'): an uneven window, as a cold or loaded box makes one
// (cx-platform-connector#95).
fn pace_drive_delayed(mode string, per string, delay string) PaceRun {
	dir := os.join_path(os.temp_dir(), 'cx-conn-pace-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	mock := os.join_path(dir, 'mock.py')
	portfile := os.join_path(dir, 'port')
	os.write_file(mock, pace_mock) or { panic(err) }
	res := os.execute('python3 -I ${mock} ${portfile} ${delay} >${dir}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, 'mock spawn failed: ${res.output}'
	pid := res.output.trim_space().int()
	defer {
		conn_kill(pid)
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
	prog := os.join_path(dir, 'pace.cx')
	os.write_file(prog, pace_program.replace('@LIB@', pace_lib()).replace('@PORT@', port).replace('@PER@', per)) or {
		panic(err)
	}
	r := os.execute('${pace_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-random --allow-net=127.0.0.1:${port} ${prog} ${mode} 2>&1')
	mut run := PaceRun{
		out: 'exit ${r.exit_code}: ${r.output}'
		fns: r.output.count('FN\n')
	}
	for l in r.output.split_into_lines() {
		if l.starts_with('WALK ') {
			run.walk = l
		} else if l.starts_with('MS ') {
			// the program's ms is a quotient ([/ ns 1000000]), printed as a float
			// ('4.916361083e3'); .i64() read only its leading digit
			run.ms = i64(l.all_after('MS ').trim_space().f64())
		} else if l.starts_with('PACED ') {
			run.paced = l.all_after('PACED ').trim_space()
		} else if l.starts_with('GUARD ') {
			run.guard = l.all_after('GUARD ').trim_space()
		}
	}
	st := os.execute('curl -s -m 5 http://127.0.0.1:${port}/stats').output.trim_space()
	os.execute('curl -s -m 2 http://127.0.0.1:${port}/quit')
	run.calls = st.all_after('"calls": ').all_before(',').int()
	for s in st.all_after('"stamps": [').all_before(']').split(',') {
		if s.trim_space() != '' {
			run.stamps << s.trim_space().f64()
		}
	}
	for s in st.all_after('"ends": [').all_before(']').split(',') {
		if s.trim_space() != '' {
			run.ends << s.trim_space().f64()
		}
	}
	return run
}

// pace_full_asks — how many pages found the vendor window full at the first
// instant the walk could ask for them (cx-platform-connector#95). The walk is
// sequential, so page i is asked only after page i-1's answer left the vendor
// (ends[i-1]); the window was still full then when page i-max arrived less
// than `per` before it. A paced walk reads its window `guard` wider (§3.4,
// cx-platform-connector#96), so a wait needs a window full to per + guard and
// paced= is at most this count — on any box, at any load: a wait on a window
// the vendor's record shows free is over-pacing.
fn pace_full_asks(stamps []f64, ends []f64, per f64, max int, guard f64) int {
	mut n := 0
	for i in max .. stamps.len {
		if i - 1 < ends.len && ends[i - 1] < stamps[i - max] + per + guard {
			n++
		}
	}
	return n
}

// pace_paced_bar — the walk's paced= against what the vendor recorded: at least
// the 2 windows 60 pages under [budget max=20] must cross, at most one wait a
// full-window ask (pace_full_asks, the window read guard= wider). Neither end
// moves with the box's load.
fn pace_paced_bar(r PaceRun, tag string) {
	gms := pace_ms(r.guard)
	assert r.guard != '' && gms >= 0, '${tag}: a paced walk\'s record carries guard= (§4.4, #96): GUARD ${r.guard}'
	full := pace_full_asks(r.stamps, r.ends, 2.0, 20, f64(gms) / 1000.0)
	p := if r.paced != '' && r.paced.bytes().all(it >= `0` && it <= `9`) { r.paced.int() } else { -1 }
	assert r.ends.len == r.calls, '${tag}: the mock recorded ${r.ends.len} answers for ${r.calls} calls'
	assert p >= 2, '${tag}: 60 pages under [budget max=20 per=2s] cross at least 2 windows — the walk\'s one record says paced=${r.paced}'
	assert p <= full, '${tag}: the walk waited ${p} times (paced=${r.paced}), but the vendor\'s record shows a window full to per + guard (${r.guard}) at only ${full} asks — a wait on a free window is over-pacing'
}

// pace_window_max — the largest number of arrivals inside any half-open
// window [t, t + per) that starts at an arrival.
fn pace_window_max(stamps []f64, per f64) int {
	mut best := 0
	for i, t in stamps {
		mut n := 0
		for j in i .. stamps.len {
			if stamps[j] < t + per {
				n++
			}
		}
		if n > best {
			best = n
		}
	}
	return best
}

// pace_ms — a cx duration's text ('1s950ms', '59s840ms', '2s', '800ms') in ms.
fn pace_ms(d string) int {
	mut total := 0
	mut num := ''
	mut i := 0
	for i < d.len {
		ch := d[i]
		if ch >= `0` && ch <= `9` {
			num += ch.ascii_str()
			i++
			continue
		}
		mut unit := ch.ascii_str()
		if ch == `m` && i + 1 < d.len && d[i + 1] == `s` {
			unit = 'ms'
			i++
		}
		v := num.int()
		match unit {
			'h' { total += v * 3600000 }
			'm' { total += v * 60000 }
			's' { total += v * 1000 }
			'ms' { total += v }
			else {}
		}
		num = ''
		i++
	}
	return total
}

fn pace_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

fn test_70_pace_walks_every_page_and_never_passes_the_vendor_window() {
	if !pace_tools() || !os.exists(pace_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	mut r := pace_drive('pace')
	// The elapsed window is a wall-clock reading: on a loaded gate box (side by
	// side with the other loopback groups, merge-speed-a 12-11) the first drive
	// read 7404 ms. A drive whose clock reading is off is driven once more and
	// every bar below is read on that second drive. paced= is read against the
	// vendor's own record (pace_paced_bar), not a fixed 2: the window slides, and
	// an uneven first window makes the walk wait again at its tail
	// (cx-platform-connector#95; TRAIN 549 read PACED 3 on two drives in a row).
	if !(r.ms >= 4000 && r.ms <= 6500) {
		eprintln('cx-platform-connector#70 (PACE): first drive read ${r.ms} ms, PACED ${r.paced} — driven once more (a loaded box)')
		r = pace_drive('pace')
	}
	assert r.walk.contains('WALK walked pages=60 rows=60'), 'cx-platform-connector#70 (PACE): walk-each {pace: 30s} under [budget max=20 per=2s] walks all 60 pages (DESIGN-70 S2): ${r.walk} calls=${r.calls} ${r.out}'
	assert r.calls == 60 && r.fns == 60, 'every page is sent once and handed to \$fn once: calls=${r.calls} fns=${r.fns}'
	assert r.ms >= 4000 && r.ms <= 6500, 'cx-platform-connector#70 (PACE): elapsed ${r.ms} ms is not between 2 x per and 3 x per + 0.5 s (4.0-6.5 s)'
	m := pace_window_max(r.stamps, 2.0)
	assert m == 20, 'cx-platform-connector#70 (PACE): the vendor saw ${m} arrivals in one sliding 2 s window — the bound is 20, and pacing fills it (DESIGN-70 4.3 guard)'
	pace_paced_bar(r, 'cx-platform-connector#70 (PACE)')
}

// cx-platform-connector#95: an UNEVEN first window — pages 2-6 answer 15 ms late,
// as a cold or loaded box answers them — is what TRAIN 549 read as PACED 3. The
// window is a sliding one: after the first wait the next pages come faster than
// the first window's arrivals left it, so the walk meets a full window again at
// its tail and waits again. Every wait is on a window the vendor's own record
// shows full, so the walk is right and the count is read against that record.
fn test_95_pace_an_uneven_window_waits_at_its_tail() {
	if !pace_tools() || !os.exists(pace_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	r := pace_drive_delayed('pace', '2s', '2-6:15')
	assert r.walk.contains('WALK walked pages=60 rows=60'), 'cx-platform-connector#95 (UNEVEN): all 60 pages are walked: ${r.walk} calls=${r.calls} ${r.out}'
	assert r.calls == 60 && r.fns == 60, 'cx-platform-connector#95 (UNEVEN): calls=${r.calls} fns=${r.fns}'
	// The vendor window's bound is not read here: an uneven window under load can
	// land 21 arrivals in 2 s (a page admitted at the window's tail gets no guard)
	// — that is https://github.com/cx-home/cx-platform-connector/issues/96, whose
	// case reads it; this case reads the count.
	pace_paced_bar(r, 'cx-platform-connector#95 (UNEVEN)')
}

// cx-platform-connector#96: the same uneven window, and pages 11-14 reach the
// vendor 10 ms after the walk stamped their spend (a longer admission-to-arrival
// time). After the first wait the walk catches up with the window's tail, and a
// page admitted there with no refusal must still land past the arrival it
// replaces: the vendor never sees 21 arrivals in one 2 s window.
fn test_96_pace_a_tail_admission_never_passes_the_vendor_window() {
	if !pace_tools() || !os.exists(pace_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	r := pace_drive_delayed('pace', '2s', '2-6:15,11-14@10')
	assert r.walk.contains('WALK walked pages=60 rows=60'), 'cx-platform-connector#96 (TAIL): all 60 pages are walked: ${r.walk} calls=${r.calls} ${r.out}'
	assert r.calls == 60 && r.fns == 60, 'cx-platform-connector#96 (TAIL): calls=${r.calls} fns=${r.fns}'
	m := pace_window_max(r.stamps, 2.0)
	assert m <= 20, 'cx-platform-connector#96 (TAIL): the vendor saw ${m} arrivals in one sliding 2 s window — the bound is 20 (§3.4: the guard g keeps max + 1 out of one vendor window)'
	pace_paced_bar(r, 'cx-platform-connector#96 (TAIL)')
}

fn test_70_refuse_answers_the_budget_err_with_the_resume_value_at_call_21() {
	if !pace_tools() || !os.exists(pace_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	r := pace_drive('refuse')
	assert r.calls == 20, 'REFUSE: nothing is sent past the vendor window — the mock saw ${r.calls} calls, not 20: ${r.walk}'
	assert r.walk.contains('WALK err code=cx-err:CXER6307 scope=vendor'), 'REFUSE: the answer is CXER6307 scope=:vendor at call 21: ${r.walk} ${r.out}'
	ra := pace_ms(r.walk.all_after('retry-after=').all_before(' '))
	assert ra > 0 && ra <= 2000, 'REFUSE: retry-after (${ra} ms) is within the 2 s window: ${r.walk}'
	assert r.walk.contains('resume=') && r.walk.all_after('resume=').contains('cur-0021'), 'cx-platform-connector#70 (REFUSE): the refusal carries a [resume] whose continuation is the cursor the mock issued for page 21 (cur-0021) — DESIGN-70 4.6: ${r.walk}'
	assert !r.walk.all_after('resume=').contains('cur-0022'), 'REFUSE: the [resume] is page 21\'s, not a later one: ${r.walk}'
}

fn test_70_pace_total_spent_answers_the_err_with_waited() {
	if !pace_tools() || !os.exists(pace_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	r := pace_drive('total')
	assert r.calls == 40, 'TOTAL: {pace: 3s} waits the first window out (~2 s) and not the second (it would pass 3 s) — the mock saw ${r.calls} calls, not 40: ${r.walk} ${r.out}'
	assert r.walk.contains('WALK err code=cx-err:CXER6307 scope=vendor'), 'TOTAL: the answer is the budget err at call 41: ${r.walk}'
	w := pace_ms(r.walk.all_after('waited=').all_before(' '))
	assert w >= 1500 && w <= 3000, 'cx-platform-connector#70 (TOTAL): the err carries waited= what was waited on the call (~2 s) — DESIGN-70 4.4 / 4.5: waited=${w} ms: ${r.walk}'
	assert r.walk.all_after('resume=').contains('cur-0041'), 'TOTAL: the [resume] is page 41\'s cursor: ${r.walk}'
}

// DESIGN-70 S5 — the bar read at the issue's own numbers: [budget max=20 per=1m], 60
// one-item pages. ~3 minutes each, so they run only when CX_CONNECTOR_70_BAR=1 (the S5
// cell on the merged head); otherwise they skip. The numbers are DESIGN-70 §5 S5's.
fn pace_bar_on() bool {
	return os.getenv('CX_CONNECTOR_70_BAR') == '1' && pace_tools() && os.exists(pace_cx())
}

fn test_70_bar_pace_walks_60_pages_in_two_to_three_one_minute_windows() {
	if !pace_bar_on() {
		eprintln('SKIP: DESIGN-70 S5 bar read runs only with CX_CONNECTOR_70_BAR=1')
		return
	}
	r := pace_drive_per('bar-pace', '1m')
	assert r.walk.contains('WALK walked pages=60 rows=60'), 'cx-platform-connector#70 (S5 PACE): walk-each {pace: 10m} under [budget max=20 per=1m] walks all 60 pages: ${r.walk} calls=${r.calls} ${r.out}'
	assert r.calls == 60 && r.fns == 60, 'S5 PACE: every page is sent once and handed to \$fn once: calls=${r.calls} fns=${r.fns}'
	assert r.ms >= 120000 && r.ms <= 185000, 'cx-platform-connector#70 (S5 PACE): elapsed ${r.ms} ms is not 2-3 windows (120-185 s)'
	m := pace_window_max(r.stamps, 60.0)
	assert m <= 20, 'cx-platform-connector#70 (S5 PACE): the vendor saw ${m} arrivals in one sliding 60 s window — the bound is 20'
	assert r.paced == '2', 'cx-platform-connector#70 (S5 PACE): the walk\'s one record says paced=2: PACED ${r.paced}'
}

fn test_70_bar_refuse_answers_the_err_at_call_21_with_the_resume_value() {
	if !pace_bar_on() {
		eprintln('SKIP: DESIGN-70 S5 bar read runs only with CX_CONNECTOR_70_BAR=1')
		return
	}
	r := pace_drive_per('bar-refuse', '1m')
	assert r.calls == 20, 'S5 REFUSE: nothing is sent past the vendor window — the mock saw ${r.calls} calls, not 20: ${r.walk}'
	assert r.walk.contains('WALK err code=cx-err:CXER6307 scope=vendor'), 'S5 REFUSE: the answer is CXER6307 scope=:vendor at call 21: ${r.walk} ${r.out}'
	ra := pace_ms(r.walk.all_after('retry-after=').all_before(' '))
	assert ra > 0 && ra <= 60000, 'S5 REFUSE: retry-after (${ra} ms) is within the 1 m window: ${r.walk}'
	assert r.walk.all_after('resume=').contains('cur-0021') && !r.walk.all_after('resume=').contains('cur-0022'), 'cx-platform-connector#70 (S5 REFUSE): the refusal carries page 21\'s [resume] (cur-0021): ${r.walk}'
}
