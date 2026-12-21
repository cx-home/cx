module main

import os
import testenv
import time

// connector_webhook_test.v — THE LIVE LANE for the connector kit's INBOUND
// transport (spec/03-approved/platform/connector.md §3.10; #1460,
// RULED: 1430-e, 1430-d, 1430-g).
//
// Every DECISION this round trip takes is already graded hermetically by
// connector-400 … 424 and 430 … 449: the walk's four stop reasons over a
// drained queue, the classification of a forged signature and a stale
// delivery, the dedup identity, the record's projection, the declaration
// refusals, the event-catalog discovery and the AsyncAPI ingest. Eight of
// §3.9.4's twelve hooks are pure and that is where those live.
//
// What this file adds is THE DOOR. `kind=webhook` is the first kind that does
// not dial: the deployment's `[?http-service]` mounts the gateway's DECLARED
// route (composition.md S-29), the vendor pushes, and the adapter verifies,
// dedupes and lands. Nothing about that is observable without a socket, and
// nothing about it is the corpus's job — the stdlib corpus is hermetic and a
// fixture that binds a port contends with every other suite under -j, which is
// the `http` / `net` precedent connector_live_test.v already follows.
//
// Four things are asserted, and no more:
//
//   1. a deployment whose only gateway is `kind=webhook` OPENS — the kind is
//      registered, its fragment validates, and `open`'s own refusal for a
//      fragment attribute the kind requires does not fire on a complete row;
//   2. the DECLARED route is what is mounted and an undeclared one is 404 —
//      the reach `confine` protects for this kind is a route and not a host;
//   3. a correctly signed delivery is ACCEPTED, and the signature is verified
//      by re-signing the received bytes with the bound key (§3.10.1: there is
//      no second signer and no `verify` verb);
//   4. the SAME delivery pushed twice lands once — at-least-once from the
//      sender, exactly-once-effective from the kit (§3.10.2) — and a
//      well-formed MAC made with a rotated key is refused.
//
// The door program is written into a temp directory at run time rather than
// checked in: it is test material for one lane and not a reference deployment,
// and the directory is removed with the run (#1511 — a runner leaves nothing
// under os.temp_dir()).

// wh_pick_port draws from a disjoint PID + nanosecond-salted band (25700-25799),
// the shape connector_live_test.v and http_service_real_socket_test.v both use,
// so concurrent `v test vcx/tests/` processes do not collide.
fn wh_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 25700 + int(salt)
}

fn wh_root() string {
	mut d := os.abs_path('.')
	if os.base(d) == 'vcx' {
		d = os.dir(d)
	}
	return d
}

// wh_cx is the RELEASE binary this branch's own build produced, not whatever
// `testenv.cx_bin()` finds first: a live lane graded against a stale `cx-dev`
// is a lane that proves nothing about this tree. It is the `cx` beside the
// `cx-dev` testenv resolves from its own @VMODROOT — the tree that compiled
// this test, deps/cx-core-code/vcx/target/ under the front door — and never
// <root>/vcx/target/cx, which nothing has built since the core-code
// extraction: a leftover there graded 36ee2bb1e's lanes with a pre-SEC-1
// binary (#1682).
fn wh_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

fn wh_tool(name string) bool {
	return os.execute('which ${name}').exit_code == 0
}

// The fixture the corpus states once (connector.cxd, the kind=webhook band):
// one key, one body, and the HMAC-SHA256 of that body under that key. The
// signature is recomputed here with openssl rather than pasted, so the lane
// fails loudly if the two ever stop agreeing.
const wh_key = 'whsec_1460_fixed_key'

const wh_body = '{"id":"d-1001","type":"order.created","order":"o-77"}'

// A well-formed MAC over the RIGHT bytes with the WRONG key — the forgery a
// real estate meets: a key that rotated and a sender that did not (§3.10.8
// class 1).
const wh_rotated_sig = '09253dfd84e45341dc6c2cf6b126217f5068aa3dfab84c5f3fe27569eec33a52'

fn wh_sign(body string, key string) string {
	res := os.execute("printf '%s' '${body}' | openssl dgst -sha256 -hmac '${key}' -r")
	if res.exit_code != 0 {
		panic('openssl hmac failed: ${res.output}')
	}
	return res.output.trim_space().all_before(' ')
}

// wh_door is the DEPLOYMENT's work, written out: a feature declaring one
// `kind=webhook` gateway, a binding naming the service and the verification
// key HANDLE, and an ordinary `[?http-service]` mounting the gateway's declared
// route. Nothing about the route is special-cased in cx-platform/connector —
// the listener, the address and the TLS are the deployment's, and the kit
// opens no socket of its own (§3.10.7).
const wh_door = "[?lib 'cx-stdlib/io'          as=io]
[?lib 'cx-stdlib/env'         as=env]
[?lib 'cx-platform/journal'   as=journal]
[?lib 'cx-platform/audit'     as=audit]
[?lib 'cx-platform/connector' as=connector]

[?def wh-port scope=private impure [effects [read] [env]] [returns int] ()
  [?let [= \$s [?else [\$env:var \"CX_WEBHOOK_PORT\"] \"25701\"]]
    [?match [\$str-to-int \$s] [case [err] 25701] [else [\$str-to-int \$s]]]]]

[?def wh-seen-file scope=private impure [effects [read] [env]] [returns string] ()
  [?else [\$env:var \"CX_WEBHOOK_SEEN\"] \"/tmp/cx-webhook-seen\"]]

[?def wh-raw scope=private impure [effects [read] [env]] [returns string] ()
  [?else [\$io:read-file [\$wh-seen-file]] \"\"]]

[?def wh-seen scope=private impure [effects [read] [env]] [returns element] ()
  [?let [= \$raw [\$wh-raw]]
    [?element \"seen\"
      [?splice [?for [in \$l [\$str-split \$raw \"\\n\"]]
                 [where [not [= [\$str-trim [\$string \$l]] \"\"]]]
                 [yield [?element \"cursor\" [\$str-trim [\$string \$l]]]]]]]]]

[?def wh-remember scope=private impure [effects [read] [write] [env]] [returns string] (\$id::string)
  [?let [= \$raw [\$wh-raw]]
    [\$io:write-file [\$wh-seen-file] [\$concat \$raw [\$concat \$id \"\\n\"]]]]]

[?def wh-header scope=private pure [returns string] (\$req \$nm::string)
  [?let [= \$hits [?for [in \$h \$req/headers/header]
                   [where [= [\$str-lower [\$string \$h@name]] \$nm]] [yield \$h]]]
    [?if [= [\$count \$hits] 0] [then \"\"] [else [\$string [\$first \$hits]@value]]]]]

[?def wh-body scope=private pure [returns string] (\$req)
  [?let [= \$b [?for [in \$c \$req/body] [yield \$c]]]
    [?if [= [\$count \$b] 0] [then \"\"] [else [\$string [\$first \$b]]]]]]

[?def wh-feature scope=private pure [returns element] ()
  [feature name=orders version=1
    [nouns [noun name=order [field name=id]]]
    [verbs
      [verb name=order-created effect=act via=orders-hook
        [summary 'One order-created delivery the vendor pushes at the declared route.']
        [intent [do :order-created [delivery]]]]]
    [source
      [gateway name=orders-hook kind=webhook signing=hmac-sha256-header
        path='/hooks/orders' method=POST
        signature-header='x-signature' timestamp-header='x-timestamp'
        delivery-id='header:x-delivery-id' replay-window='15m']]]]

[?def wh-host scope=private pure [returns element] (\$j)
  [?element \"host\"
    [?attr \"tenant\" \"tenant-17\"]
    [?element \"features\" [\$wh-feature]]
    \$j
    [?element \"connector\"
      [binding feature=orders gateway=orders-hook tenant='tenant-17'
        route='/hooks/orders'
        verification-key='handle:orders/hook'
        [limits max=1000 per='60s' scope=vendor]
        [limits max=1000 per='60s' scope=tenant]
        [retry max=1 delay='10ms' backoff=constant jitter=none]
        [timeout per-attempt='5s']]]
    [deployment name=orders
      [runtime
        [secrets [provider name=orders kind=env]]
        [authz tenant=orders
          [delegation d-orders [tenant orders] [from [principal orders-operator]]
            [to [module 'cx-platform/connector']] [capabilities [secrets:resolve]]
            [over 'handle:orders'] [assurance :t1] [signature s]]]]]]]

[?def wh-answer scope=private pure [returns element] (\$status::int \$body::string)
  [response status=\$status
    [headers [header name=\"Content-Type\" value=\"application/json\"]]
    [body \$body]]]

[?def wh-receive scope=private impure [effects [read] [write] [net] [clock] [env]] [returns element] (\$req \$j)
  [?let [= \$c [\$connector:open [\$wh-host \$j] 'orders' {tenant: 'tenant-17'}]]
        [= \$id [\$wh-header \$req \"x-delivery-id\"]]
        [= \$out [\$connector:run \$c 'orders/order-created'
                  [?element \"do\"
                    [?attr \"name\" \"orders/order-created\"]
                    [?element \"delivery\"
                      [?attr \"id\" \$id]
                      [?attr \"at\" [\$wh-header \$req \"x-timestamp\"]]
                      [?attr \"signature\" [\$wh-header \$req \"x-signature\"]]
                      [?element \"body\" [\$wh-body \$req]]]
                    [\$wh-seen]]
                  {}]]
    [?match \$out
      [case [err] [\$wh-answer 422 \"{\\\"outcome\\\":\\\"refused\\\"}\"]]
      [else [?let [= \$dup [\$string \$out@duplicate]]
                  [= \$_ [?if [= \$dup \"true\"] [then \"\"] [else [\$wh-remember \$id]]]]
        [\$wh-answer 200 [\$concat \"{\\\"outcome\\\":\\\"\" [\$concat [?if [= \$dup \"true\"] [then \"duplicate\"] [else \"accepted\"]] \"\\\"}\"]]]]]]]]

[; The journal and the audit sink are the DEPLOYMENT's boot, not a request's
   (audit.md §2.6: one sink per process, installed at boot). They were opened
   and bound inside `wh-receive`, which made every delivery re-point the sink:
   each `[$journal:open 'mem://…']` answers a NEW in-process store (store.md
   §2.2.1 — mem:// keeps no bytes at rest and an open creates its own state),
   so the second request bound a DIFFERENT destination after the first had
   emitted a record, and §1.2 invariant 2 refuses that with CXER6204. Before
   #1537 the refusal was discarded with the unread `$sink`; now it propagates
   and the boundary answers 500 (#1557).
   \$boot-sink is READ here rather than bound and ignored: a boot whose audit
   sink refuses must fail at boot, which is §5.1's rule that a sink unable to
   append is refused at BOOT and not at the first record. ]
[?let [= \$boot-j [\$journal:open 'mem://cx-webhook-door' 'tenant-17' {}]]
      [= \$boot-sink [\$audit:bind \$boot-j {stream: 'cx:audit'}]]
  [?match \$boot-sink
    [case [err] [\$io:write-line [\$env:stderr]
      [\$concat \"orders-door: the audit sink refused at boot: \" [\$string \$boot-sink@message]]]]
    [else
      [?http-service on=http port=[\$wh-port] name=\"orders-door\"
        [bind-host \"127.0.0.1\"]
        [block true]
        [resource [get \"/__ping__\"] [\$wh-answer 200 \"{\\\"ok\\\":true}\"]]
        [resource [post \"/hooks/orders\"] [\$wh-receive \$request \$boot-j]]]]]]
"

// wh_spawn_door launches the door and waits for its readiness probe. ONE
// command, backgrounded, with every standard descriptor redirected and no `cd`
// in front of it — the shape is load-bearing, and connector_live_test.v records
// why (a `cd X && CMD >f 2>&1 &` backgrounds a SUBSHELL whose own stdout is
// still the pipe `os.execute` created, so the execute blocks until it exits).
fn wh_spawn_door(cx string, door string, port int, seen string, outlog string) int {
	cmd := 'CX_WEBHOOK_PORT=${port} CX_WEBHOOK_SEEN=${seen} HOOK=${wh_key} ${cx} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:${port} ${door} >${outlog} 2>&1 </dev/null & echo \$!'
	res := os.execute(cmd)
	if res.exit_code != 0 {
		panic('webhook door spawn failed: ${res.output}')
	}
	pid := res.output.trim_space().int()
	mut waited := 0
	for waited < 80 {
		probe := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 1 http://127.0.0.1:${port}/__ping__')
		if probe.exit_code == 0 && probe.output.trim_space() == '200' {
			return pid
		}
		time.sleep(100 * time.millisecond)
		waited++
	}
	panic('the door never bound on ${port} (pid ${pid})\n${os.read_file(outlog) or {
		'(no output)'
	}}')
}

fn wh_push(port int, path string, id string, stamp string, sig string) (int, string) {
	cmd := 'curl -s -w "\\n%{http_code}" -X POST -H "x-delivery-id: ${id}" -H "x-timestamp: ${stamp}" -H "x-signature: ${sig}" -H "Content-Type: application/json" --data \'${wh_body}\' http://127.0.0.1:${port}${path}'
	res := os.execute(cmd)
	lines := res.output.trim_space().split('\n')
	if lines.len == 0 {
		return -1, ''
	}
	code := lines[lines.len - 1].trim_space().int()
	body := if lines.len > 1 { lines[..lines.len - 1].join('\n') } else { '' }
	return code, body
}

// ── the one live round trip ───────────────────────────────────────────────

fn test_connector_webhook_door_over_a_real_socket() {
	if !wh_tool('curl') || !wh_tool('openssl') {
		eprintln('SKIP: curl or openssl not available')
		return
	}
	if !os.exists(wh_cx()) {
		eprintln('SKIP: cx binary not built')
		return
	}
	port := wh_pick_port()
	dir := os.join_path(os.temp_dir(), 'cx-webhook-live-${time.now().unix_milli()}-${os.getpid()}')
	os.mkdir_all(dir) or { panic(err) }
	defer {
		os.rmdir_all(dir) or {}
	}
	door := os.join_path(dir, 'webhook-door.cx')
	os.write_file(door, wh_door) or { panic(err) }
	seen := os.join_path(dir, 'seen')
	outlog := os.join_path(dir, 'door.out')

	// 1. The deployment BOOTS. `open` runs the declaration checker, the kind
	//    table's registration check and the fragment's own requiredness check
	//    before a customer's first delivery ever arrives (§6.2, §3.10.6); a
	//    door that answers its readiness probe has passed all three.
	pid := wh_spawn_door(wh_cx(), door, port, seen, outlog)
	defer {
		if pid > 0 {
			os.execute('kill -9 ${pid} 2>/dev/null')
		}
	}

	stamp := time.utc().format_rfc3339()
	sig := wh_sign(wh_body, wh_key)

	// 3. A correctly signed push is ACCEPTED. The MAC is verified by re-signing
	//    the RECEIVED bytes with the bound key and comparing — the same
	//    function `sign` runs outbound, run the other way (§3.10.1).
	code1, body1 := wh_push(port, '/hooks/orders', 'd-1001', stamp, sig)
	assert code1 == 200, 'the signed delivery was not accepted (${code1}):\n${body1}\n${os.read_file(outlog) or {
		''
	}}'
	assert body1.contains('"outcome":"accepted"'), 'expected an accepted delivery, got: ${body1}'

	// 4. The SAME delivery again lands NOTHING and is still answered 200: a
	//    duplicate is not an error, it is the at-least-once a sender is
	//    entitled to, and exactly-once-effective is the guarantee (§3.10.2).
	code2, body2 := wh_push(port, '/hooks/orders', 'd-1001', stamp, sig)
	assert code2 == 200, 'the replayed delivery was not answered 200 (${code2}):\n${body2}'
	assert body2.contains('"outcome":"duplicate"'), 'expected a deduped delivery, got: ${body2}'

	// 4b. A well-formed MAC over the right bytes with the ROTATED key is
	//     REFUSED — never accepted and never landed (§3.10.8 class 1). The
	//     hermetic twin connector-430 pins the code and that it is not
	//     retryable; what the socket adds is that the door does not admit it.
	code3, body3 := wh_push(port, '/hooks/orders', 'd-1009', stamp, wh_rotated_sig)
	assert code3 != 200, 'a forged signature was ADMITTED (${code3}):\n${body3}'
	assert !body3.contains('"outcome":"accepted"'), 'a forged signature was accepted: ${body3}'

	// 2. The DECLARED route is what is mounted. A path the feature never
	//    declared reaches no gateway at all — the door answers 404 and the kit
	//    lands nothing (§3.10.7; the hermetic twins are connector-433 and 424,
	//    which pin CXER6327 for a route the binding did not mount).
	code4, _ := wh_push(port, '/hooks/payments', 'd-1002', stamp, sig)
	assert code4 == 404, 'an undeclared route was served (${code4})'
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
	assert wh_cx() == want, 'the lane would run ${wh_cx()}, not this tree\'s release build ${want}'
}
