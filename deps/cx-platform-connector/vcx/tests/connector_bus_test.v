module main

import net
import net.http
import os
import testenv
import time

// connector_bus_test.v — THE LIVE LANE for the connector kit's MESSAGE-BUS
// transport (spec/03-approved/platform/connector.md §3.18; #1463,
// RULED: 1430-e, 1430-d, 1430-g).
//
// Every DECISION this round trip takes is already graded hermetically by
// connector-1200 … 1224, 1230 … 1237 and 1240 … 1249: the sequence walk and
// its four stop reasons, the backward sequence as :cycle, the classification,
// the three escapes, the record's projection, the declaration refusals, the
// discovery bound and the AsyncAPI ingest. What this file adds is the BUS
// ITSELF: the kit's executing half driving `cx-platform/fabric` for real, so
// the positions, the cumulative ack, the consumer groups and the dead-letter
// policy compose into the answers §3.18 says they do.
//
// THE TRANSPORT IS THE IN-TREE FABRIC, and that is stated rather than implied:
// this box carries no `nats-server`, so the lane runs the EMBEDDED fabric over
// a `mem://` journal — the deployment's boot opens the journal, binds the
// audit sink to it and opens the fabric over it, and hands the `[fabric]`
// handle to `open` (connector.md §3.18.6), which is exactly the shape the
// order-pipeline reference binds (deployment-topology.md §2.1). The NATS
// bridge is an integration edge to a non-CX party and is not booted here. No
// socket is bound and `net` is NOT granted — the lane fails if the embedded
// plane ever dials.
//
// Seven things are asserted, in one transcript compared byte for byte:
//
//   1. three publishes answer fabric's receipts, seq 1…3 (publish is the verb);
//   2. an `ack=on-process` drain walks the three in batches of two, the ack
//      riding each next pull and the final commit on one last pull, so a
//      SECOND drain of the same group reads nothing — the group is the
//      resume identity and the commit happened;
//   3. a second group under `ack=on-receive` reads all three independently;
//   4. a publish to an undeclared subject is CXER6327 at plan, and one over
//      max-message-bytes= is CXER6323, refused locally;
//   5. THE REDELIVERY STORM, bounded: a walk that never gets to commit its
//      head (page-bound 1) is redelivered twice more and then dead-lettered
//      at max-deliveries=3 — the fourth walk reads nothing and the DLQ holds
//      one [dead-letter attempts=3] envelope (fabric.md §9.1); the second and
//      third walks count the head as redelivered=1 — fabric's received entry
//      carries attempts=, the count its §9.1 policy keeps (cx-private#1684);
//   6. the TRANSIENT plane (`ack=none`) is latest-wins: two emits, no
//      receipt, and a read answers the second;
//   7. describe answers the stream info and one [bus] record per call lands
//      on the audit stream — sixteen of them, the counts and never the
//      traffic.
//
// The program is written into a temp directory at run time rather than
// checked in: it is test material for one lane and not a reference
// deployment, and the directory is removed with the run (#1511).

// bus_cx is the RELEASE binary the build that compiled this test produced: the
// `cx` beside the `cx-dev` testenv resolves from its own @VMODROOT —
// deps/cx-core-code/vcx/target/ under the front door — and never
// <root>/vcx/target/cx, which nothing has built since the core-code
// extraction and where a leftover graded 36ee2bb1e's lanes with a pre-SEC-1
// binary (#1682). A live lane graded against a stale binary proves nothing
// about this tree.
fn bus_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

const bus_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/fabric' as=fabric]
[?lib 'cx-platform/connector' as=connector]

[?def feature-doc scope=private pure [returns element] ()
  [feature name=order-events version='1'
    [verbs
      [verb name=publish-order via=order-events effect=act
        [summary 'Publish one order event on the declared subject.']
        [intent [do :publish-order]]]
      [verb name=drain-orders via=order-events effect=observe
        [summary 'Drain the order events the consumer group has not committed.']
        [intent [do :drain-orders]]]
      [verb name=publish-signal via=order-signal effect=act
        [summary 'Emit the latest signal on the transient plane.']
        [intent [do :publish-signal]]]
      [verb name=read-signal via=order-signal effect=observe
        [summary 'Read the latest signal, latest-wins.']
        [intent [do :read-signal]]]
      [verb name=audit-orders via=order-audit effect=observe
        [summary 'Read the same stream under a second, independent group.']
        [intent [do :audit-orders]]]]
    [source
      [gateway name=order-events kind=bus auth=none rung=complete-ordered
        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
        [paginate style=sequence max-pages=50 size=2]
        [dead-letter max-deliveries=3 dlq='orders.dlq']
        [limits max-message-bytes=4096]]
      [gateway name=order-audit kind=bus auth=none rung=snapshot-diff
        subject='cx.orders.*' group=order-auditors ack=on-receive backend=nats
        [paginate style=sequence max-pages=50 size=10]]
      [gateway name=order-signal kind=bus auth=none rung=coalesced-rescan
        subject='cx.signal' ack=none backend=nats]]]]

[?def host-of scope=private pure [returns element] ($f $j $fab)
  [?element 'host' [?attr 'tenant' 'tenant-17']
    [?element 'features' $f] $j $fab
    [connector
      [binding feature=order-events gateway=order-events fabric='mem://order-pipeline/bus' stream=orders]
      [binding feature=order-events gateway=order-audit fabric='mem://order-pipeline/bus' stream=orders]
      [binding feature=order-events gateway=order-signal fabric='mem://order-pipeline/bus' stream=signals]]]]

[?def outcomes scope=private pure [returns any] ($walk)
  [?for [in $o $walk] [where [?match $o [case [outcome] true] [else false]]] [yield $o]]]

[?def walk-line scope=private pure [returns element] ($name::string $walk)
  [?let [= $os [$outcomes $walk]]
        [= $es [?for [in $e $walk] [where [?match $e [case [err] true] [else false]]]
                 [yield [?match $e [case [err @code=$c] [$string $c]] [else '']]]]]
    [?element 'walk' [?attr 'name' $name]
      [?attr 'pulls' [$count $os]]
      [?attr 'messages' [$sum [?to-sequence [?for [in $o $os] [yield [$count [?to-sequence $o/message]]]]]]]
      [?attr 'seqs' [$str-join [?to-sequence [?for [in $o $os] [in $m $o/message] [yield [$string $m@seq]]]] ',']]
      [?attr 'redelivered' [$sum [?to-sequence [?for [in $o $os] [yield [?else $o@redelivered 0]]]]]]
      [?attr [?if [= [$count $es] 0] [then ()] [else 'stop']] [?if [= [$count $es] 0] [then ''] [else [$first $es]]]]]]]

[?let [= $j [$journal:open 'mem://order-pipeline/bus' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $fab [$fabric:open $j]]
      [= $c [$connector:open [$host-of [$feature-doc] $j $fab] 'order-events']]
      [= $pub [?fn ($i) [?match [$connector:run $c 'order-events/publish-order' $i]
                          [case [err @code=$e] [$string $e]]
                          [case [outcome @seq=$s] [$concat 'seq=' [$string $s]]]
                          [else '?']]]]
      [= $p1 [$pub [do 'order-events/publish-order' [order 4471]]]]
      [= $p2 [$pub [do 'order-events/publish-order' [subject 'cx.orders.new'] [order 4472]]]]
      [= $p3 [$pub [do 'order-events/publish-order' [order 4473]]]]
      [= $w1 [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders']]]
      [= $w2 [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders']]]
      [= $a1 [$connector:walk $c 'order-events/audit-orders' [do 'order-events/audit-orders']]]
      [= $x1 [$pub [do 'order-events/publish-order' [subject 'cx.payroll.run'] [order 1]]]]
      [= $x2 [$pub [do 'order-events/publish-order' [note [$str-repeat 'x' 5000]]]]]
      [= $p4 [$pub [do 'order-events/publish-order' [order 4474]]]]
      [= $b1 [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders'] {page-bound: 1}]]
      [= $b2 [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders'] {page-bound: 1}]]
      [= $b3 [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders'] {page-bound: 1}]]
      [= $b4 [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders'] {page-bound: 1}]]
      [= $dq [$fabric:subscribe $fab 'orders.dlq' 'dead-letter']]
      [= $dl [?receive from=$dq max=9]]
      [= $t1 [$connector:run $c 'order-events/publish-signal' [do 'order-events/publish-signal' [level 1]]]]
      [= $t2 [$connector:run $c 'order-events/publish-signal' [do 'order-events/publish-signal' [level 2]]]]
      [= $t3 [$connector:run $c 'order-events/read-signal' [do 'order-events/read-signal']]]
      [= $sch [$connector:describe $c 'order-events']]
      [= $recs [$journal:since $j 1 'cx:audit']]
  [lane
    [publish $p1 $p2 $p3]
    [$walk-line 'drain' $w1]
    [$walk-line 'drain-again' $w2]
    [$walk-line 'audit-group' $a1]
    [refused undeclared=$x1 oversized=$x2]
    [storm $p4 [$walk-line 'bounded-1' $b1] [$walk-line 'bounded-2' $b2] [$walk-line 'bounded-3' $b3] [$walk-line 'bounded-4' $b4]
      [dead-letter [?splice [?for [in $d $dl] [in $x $d/event/dead-letter] [yield [dl seq=$x@seq attempts=$x@attempts group=$x@group]]]]]]
    [transient receipts=[$count [?to-sequence [?for [in $t ($t1, $t2)] [where [$present $t@seq]] [yield $t]]]] delivered=$t3@delivered [?splice $t3/message/*]]
    [describe [?splice $sch/node] empty=[$string [?else $sch@empty false]]]
    [audit records=[$count $recs]
      [?splice [?for [in $r $recs] [in $b $r/event/audit/detail/outbound/bus] [yield [bus direction=$b@direction messages=$b@messages]]]]]]]
"

const bus_expected = r"
[lane [publish 'seq=1' 'seq=2' 'seq=3'] [walk name=drain pulls=3 messages=3 seqs='1,2,3' redelivered=0] [walk name=drain-again pulls=1 messages=0 seqs='' redelivered=0] [walk name=audit-group pulls=1 messages=3 seqs='1,2,3' redelivered=0] [refused undeclared=cx-err:CXER6327 oversized=cx-err:CXER6323] [storm 'seq=4' [walk name=bounded-1 pulls=1 messages=1 seqs='4' redelivered=0 stop=cx-err:CXER6302] [walk name=bounded-2 pulls=1 messages=1 seqs='4' redelivered=1 stop=cx-err:CXER6302] [walk name=bounded-3 pulls=1 messages=1 seqs='4' redelivered=1 stop=cx-err:CXER6302] [walk name=bounded-4 pulls=1 messages=0 seqs='' redelivered=0] [dead-letter [dl seq=4 attempts=3 group=order-consumers]]] [transient receipts=0 delivered=1 [do :cx.signal [level 2]]] [describe empty='false' [node name='cx.orders.*']] [audit records=16 [bus direction=:outbound messages=1] [bus direction=:outbound messages=1] [bus direction=:outbound messages=1] [bus direction=:inbound messages=3] [bus direction=:inbound messages=0] [bus direction=:inbound messages=3] [bus direction=:inbound messages=0] [bus direction=:inbound messages=0] [bus direction=:outbound messages=1] [bus direction=:inbound messages=1] [bus direction=:inbound messages=1] [bus direction=:inbound messages=1] [bus direction=:inbound messages=0] [bus direction=:outbound messages=1] [bus direction=:outbound messages=1] [bus direction=:inbound messages=1]]]"

fn test_connector_bus_over_the_embedded_fabric() {
	dir := os.join_path(os.temp_dir(), 'cx-bus-lane-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('bus lane: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'bus_lane.cx')
	os.write_file(prog, bus_program) or { panic('bus lane: cannot write the program: ${err}') }
	res := os.execute('${bus_cx()} --allow-read --allow-write --allow-clock --allow-env ${prog} 2>&1')
	got := res.output.trim_space()
	want := bus_expected.trim_space()
	if res.exit_code != 0 || got != want {
		eprintln('bus lane: exit ${res.exit_code}')
		eprintln('--- expected')
		eprintln(want)
		eprintln('--- got')
		eprintln(got)
	}
	assert res.exit_code == 0
	assert got == want
}

// ── the binary the lane grades (#1682, RULED: CXF-8) ─────────────────────
// The lane runs the release build of the tree that compiled it, the shape
// connector_live_test.v and connector_webhook_test.v pin for themselves.
fn test_the_bus_lane_runs_this_trees_release_build() {
	want := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if !os.exists(want) {
		eprintln('SKIP: cx binary not built')
		return
	}
	assert bus_cx() == want, 'the lane would run ${bus_cx()}, not this tree\'s release build ${want}'
}

// ── an identity-bearing bus session over a SERVED fabric (cx-private#1684) ──
// connector.md §3.18.6: a kind=bus binding to a served fabric whose deployment
// names a credential and xsp-did= dials as that DID — the credential resolves
// through the secrets seam (an env provider here) and fabric's remote open
// CONSUMES it as a [?secret] at the proof; the kit never holds the seed. Over
// the served tier the session principal commits, so the kit claims no actor
// (fabric.md §4.8). A credential holding the wrong seed fails the proof by
// name. Before: a credential on a served binding refused at open-link
// (CXER6320), so only an anonymous session dialled.
const bus_served_did = 'did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw' // RFC 8032 TEST 1

const bus_served_seed = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'

const bus_served_program = r"
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/connector' as=connector]
[?let [= $j [$journal:open 'mem://bus-served/audit' 'tenant-17']]
  [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
  [= $f [feature name=order-events version='1'
    [verbs
      [verb name=publish-order via=order-events effect=act
        [summary 'Publish one order event on the declared subject.']
        [intent [do :publish-order]]]
      [verb name=drain-orders via=order-events effect=observe
        [summary 'Drain the order events the consumer group has not committed.']
        [intent [do :drain-orders]]]]
    [source
      [gateway name=order-events kind=bus auth=none rung=snapshot-diff
        subject='cx.orders.*' group=order-consumers ack=on-receive backend=nats
        [paginate style=sequence max-pages=50 size=10]]]]]
  [= $dep [deployment name=bus-served
            [runtime
              [secrets [provider name=bus kind=env]]
              [authz tenant=tenant-17
                [delegation d-bus [tenant tenant-17] [from [principal bus-operator]] [to [module 'cx-platform/connector']]
                  [capabilities [secrets:resolve]] [over 'handle:bus'] [assurance :t1] [signature s]]]
              [connectors
                [connector feature=order-events
                  [gateway name=order-events fabric='xsp://127.0.0.1:@PORT@' xsp-did='did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw' stream=orders]
                  [tenant name=tenant-17
                    [credential gateway=order-events handle='handle:bus/bus-seed']]]]]]]
  [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
  [= $c [$connector:open $host 'order-events' {tenant: 'tenant-17'}]]
  [= $p [$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [order 4471]]]]
  [= $w [$connector:walk $c 'order-events/drain-orders' [do 'order-events/drain-orders']]]
  [probe [publish $p] [walk [?splice [?match $w [case [err] ($w)] [else [?to-sequence $w]]]]]]]
"

fn test_connector_bus_dials_a_served_fabric_as_the_deployments_did() {
	mut d, port, dir := bus_kept_daemon(0, 'served')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'served.cx')
	os.write_file(prog, bus_served_program.replace('@PORT@', port.str()).replace("'cx-platform/connector' as=connector", "'${bus_connector_lib()}' as=connector")) or { panic('bus served: program: ${err}') }
	flags := '--allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write'
	ok := os.execute('BUS_SEED=${bus_served_seed} ${bus_cx()} ${flags} ${prog} 2>&1')
	assert ok.exit_code == 0 && ok.output.contains('[walk [outcome delivered=1 next=1 through=1 head=1 stream=orders') && ok.output.contains('[message seq=1 bytes=29 [do :cx.orders [order 4471]]]'), '#1684: the bus must publish and drain over the served fabric as the deployment DID: exit ${ok.exit_code}: ${ok.output}'
	bad := os.execute('BUS_SEED=${'0'.repeat(64)} ${bus_cx()} ${flags} ${prog} 2>&1')
	assert bad.exit_code != 0 && bad.output.contains('CXER-XSP-AUTH-SIG'), '#1684: a credential holding the wrong seed must fail the proof by name: ${bad.output}'
}

// ── the same served session with one order of ~4 MB (cx-platform-connector#45) ──
// #1684's program as written, but its one order carries a 4,000,000-octet
// payload, so the daemon's first pump (journal read + render of the entry)
// cannot put it on the wire inside the 1 ms a served poll waits after the
// subscribe reply. The drain's poll must still be handed the entry the
// subscription is owed: the served tier answers what is committed, as the
// embedded tier does. Before cx-platform-fabric#14 the daemon answered the
// subscribe ahead of its first pump and this walk read `delivered=0 head=1`
// every time, with no load — the race the gate lost at load1 ~46 in #1684's
// case, made deterministic by size.
fn bus_big_payload(n int) string {
	alphabet := 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
	mut b := []u8{len: n}
	mut x := u32(2463534242)
	for i in 0 .. n {
		x ^= x << 13
		x ^= x >> 17
		x ^= x << 5
		b[i] = alphabet[int(x & 63)]
	}
	return b.bytestr()
}

fn test_connector_bus_drains_a_4mb_order_over_a_served_fabric() {
	mut d, port, dir := bus_kept_daemon(0, 'servedbig')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	prog := os.join_path(dir, 'served-big.cx')
	os.write_file(prog, bus_served_program.replace('@PORT@', port.str()).replace("'cx-platform/connector' as=connector", "'${bus_connector_lib()}' as=connector").replace('[order 4471]',
		'[order "${bus_big_payload(4000000)}"]')) or { panic('bus served big: program: ${err}') }
	flags := '--allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write'
	ok := os.execute('BUS_SEED=${bus_served_seed} ${bus_cx()} ${flags} ${prog} 2>&1')
	at := ok.output.index('[walk [outcome') or { -1 }
	shown := if at >= 0 { ok.output#[at..at + 200] } else { ok.output#[..400] }
	assert ok.exit_code == 0 && ok.output.contains('[walk [outcome delivered=1 next=1 through=1 head=1 stream=orders'), 'cx-platform-connector#45: a 4 MB order published over the served fabric must be drained by the walk that follows: exit ${ok.exit_code}: ${shown}'
}

// ── a walk of several pages over a SERVED fabric reads what the embedded tier reads (cx-platform-connector#46) ──
// An ack=on-receive drain whose backlog is larger than one page: (i) three
// orders, size=1; (ii) twenty-five orders, size=10. On the embedded tier the
// walk reads delivered 1 / 1 / 1 (through 1 / 2 / 3) and 10 / 10 / 5 (through
// 10 / 20 / 25). Over the served fabric the second page must read the same.
// Before the fix it was refused: the walk's next page subscribed again with
// from=<last + 1> beside group=, which the daemon refuses on a group
// subscription (CXER4926, xsp.md §5.3), and the walk ended in CXER6307.
const bus_pages_feature = "[feature name=order-events version='1'
    [verbs
      [verb name=publish-order via=order-events effect=act
        [summary 'Publish one order event on the declared subject.']
        [intent [do :publish-order]]]
      [verb name=drain-orders via=order-events effect=observe
        [summary 'Drain the order events the consumer group has not committed.']
        [intent [do :drain-orders]]]]
    [source
      [gateway name=order-events kind=bus auth=none rung=snapshot-diff
        subject='cx.orders.*' group=order-consumers ack=on-receive backend=nats
        [paginate style=sequence max-pages=50 size=@SIZE@]]]]"

// bus_pages_program: publish n orders, walk them, print one [pull delivered= through=]
// per page (or the walk's error). served: over xsp://127.0.0.1:<port> as #1684's
// deployment; else over an embedded fabric on a mem:// journal.
fn bus_pages_program(served bool, port int, stream string, n int, size int) string {
	feature := bus_pages_feature.replace('@SIZE@', size.str())
	mut pubs := ''
	for k in 1 .. n + 1 {
		pubs += "  [= \$p${k} [\$connector:run \$c 'order-events/publish-order' [do 'order-events/publish-order' [order ${k}]]]]\n"
	}
	tail := pubs + "  [= \$w [\$connector:walk \$c 'order-events/drain-orders' [do 'order-events/drain-orders']]]\n" +
		"  [probe [walk [?splice [?match \$w [case [err] (\$w)] [else [?for [in \$o [?to-sequence \$w]]\n" +
		"    [yield [?match \$o [case [outcome] [?element 'pull' [?attr 'delivered' [\$string \$o@delivered]] [?attr 'through' [\$string [?else \$o@through '']]]]] [else \$o]]]]]]]]]]\n"
	if served {
		return "[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '${bus_connector_lib()}' as=connector]
[?let [= \$j [\$journal:open 'mem://bus-pages/audit' 'tenant-17']]
  [= \$sink [\$audit:bind \$j {stream: 'cx:audit'}]]
  [= \$f ${feature}]
  [= \$dep [deployment name=bus-served
            [runtime
              [secrets [provider name=bus kind=env]]
              [authz tenant=tenant-17
                [delegation d-bus [tenant tenant-17] [from [principal bus-operator]] [to [module 'cx-platform/connector']]
                  [capabilities [secrets:resolve]] [over 'handle:bus'] [assurance :t1] [signature s]]]
              [connectors
                [connector feature=order-events
                  [gateway name=order-events fabric='xsp://127.0.0.1:${port}' xsp-did='${bus_served_did}' stream=${stream}]
                  [tenant name=tenant-17
                    [credential gateway=order-events handle='handle:bus/bus-seed']]]]]]]
  [= \$host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' \$f] \$dep \$j]]
  [= \$c [\$connector:open \$host 'order-events' {tenant: 'tenant-17'}]]
" +
			tail
	}
	return "[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/fabric' as=fabric]
[?lib '${bus_connector_lib()}' as=connector]
[?let [= \$j [\$journal:open 'mem://bus-pages/bus' 'tenant-17']]
  [= \$sink [\$audit:bind \$j {stream: 'cx:audit'}]]
  [= \$fab [\$fabric:open \$j]]
  [= \$f ${feature}]
  [= \$host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' \$f] \$j \$fab
     [connector [binding feature=order-events gateway=order-events fabric='mem://bus-pages/bus' stream=${stream}]]]]
  [= \$c [\$connector:open \$host 'order-events']]
" +
		tail
}

fn test_connector_bus_walks_pages_over_a_served_fabric_as_the_embedded_tier_does() {
	mut d, port, dir := bus_kept_daemon(0, 'pages')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	flags := '--allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write'
	walks := [
		[3, 1],
		[25, 10],
	]
	wants := [
		"[walk [pull delivered='1' through='1'] [pull delivered='1' through='2'] [pull delivered='1' through='3']]",
		"[walk [pull delivered='10' through='10'] [pull delivered='10' through='20'] [pull delivered='5' through='25']]",
	]
	for i, w in walks {
		stream := 'pages${i}'
		emb := os.join_path(dir, 'embedded-${i}.cx')
		os.write_file(emb, bus_pages_program(false, port, stream, w[0], w[1])) or { panic(err) }
		e := os.execute('${bus_cx()} --allow-read --allow-write --allow-clock --allow-env ${emb} 2>&1')
		assert e.exit_code == 0 && e.output.contains(wants[i]), 'cx-platform-connector#46: the embedded walk of ${w[0]} orders, size=${w[1]}: exit ${e.exit_code}: ${e.output}'
		srv := os.join_path(dir, 'served-${i}.cx')
		os.write_file(srv, bus_pages_program(true, port, stream, w[0], w[1])) or { panic(err) }
		s := os.execute('BUS_SEED=${bus_served_seed} ${bus_cx()} ${flags} ${srv} 2>&1')
		assert s.exit_code == 0 && s.output.contains(wants[i]), 'cx-platform-connector#46: the served walk of ${w[0]} orders, size=${w[1]} must read what the embedded tier reads (${wants[i]}): exit ${s.exit_code}: ${s.output}'
	}
}

// ── ack=on-process on a consumer group over a SERVED fabric walks as the embedded tier does (cx-platform-connector#46 S46-3, #47) ──
// Its commit of page N rides page N+1's call. With a subscription per page that
// call came after page N's subscription was released, so a fresh subscribe
// REDELIVERED page N (the walk read through=1 twice and ended in CXER6303
// E_CONNECTOR_WALK_CYCLE), and S46-3 refused the binding by name (CXER6320)
// until a subscription kept across the walk's pages existed. #47 keeps it: the
// same walk reads delivered 1 / 1 / 1 on both tiers.
fn test_connector_bus_walks_ack_on_process_on_a_served_group_as_the_embedded_tier_does() {
	mut d, port, dir := bus_kept_daemon(0, 'onproc')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	flags := '--allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write'
	emb := os.join_path(dir, 'embedded.cx')
	os.write_file(emb, bus_pages_program(false, port, 'onproc', 3, 1).replace('ack=on-receive', 'ack=on-process')) or { panic(err) }
	e := os.execute('${bus_cx()} --allow-read --allow-write --allow-clock --allow-env ${emb} 2>&1')
	assert e.exit_code == 0 && e.output.contains("[pull delivered='1' through='1'] [pull delivered='1' through='2'] [pull delivered='1' through='3']"), 'cx-platform-connector#46: ack=on-process on the embedded tier walks 1 / 1 / 1: exit ${e.exit_code}: ${e.output}'
	srv := os.join_path(dir, 'served.cx')
	os.write_file(srv, bus_pages_program(true, port, 'onproc', 3, 1).replace('ack=on-receive', 'ack=on-process')) or { panic(err) }
	s := os.execute('BUS_SEED=${bus_served_seed} ${bus_cx()} ${flags} ${srv} 2>&1')
	assert s.exit_code == 0 && s.output.contains("[pull delivered='1' through='1'] [pull delivered='1' through='2'] [pull delivered='1' through='3']"), 'cx-platform-connector#47: ack=on-process on a consumer group over a served fabric walks 1 / 1 / 1 as the embedded tier does, on the kept subscription: exit ${s.exit_code}: ${s.output}'
}

// ════════════════════════════════════════════════════════════════════════════
// THE KEPT SUBSCRIPTION (cx-platform-connector#47; RULING (OPERATOR) CONN-1).
// A kind=bus gateway with a consumer group and ack=on-process, bound to a SERVED
// fabric: a message whose processing returned is committed exactly once, one
// whose processing did not return (the callback's err, a consumer death) is
// redelivered to the group's next consumer, and a walk never spends a §9.1
// delivery attempt on a message it processed. The walk holds ONE link and ONE
// group subscription across its pages; the embedded tier is the oracle and is
// asserted beside the served one wherever one process can show it.
//
// CX_CONNECTOR_LIB, when set, is the path of a connector.cx the programs import
// instead of the built-in cx-platform/connector — so an unbuilt connector.cx is
// graded by these same assertions (no rebuild per edit). Unset in every lane.
fn bus_connector_lib() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/connector'
}

// bus_free_port_pair answers a port p such that p and p+1 are both free on
// 127.0.0.1 as the OS reports it now: a bind to each, p held while p+1 is
// tried, so a port another process holds is never chosen (cx-platform-connector#81).
// The pair comes from 10000..19999, UNDER the ephemeral ranges (Linux 32768,
// macOS 49152): a pair the OS handed out from :0 lives where every outgoing
// connection on the box takes its source port, so in the window between the
// probe and the daemon's bind another socket took it — merge 479 read
// 'bind health 127.0.0.1:60027: E_NET_ADDR_IN_USE' (cx-private merge-speed-a,
// 12-11). Below the ephemeral range only a listener can hold a port, and a
// boot that still loses its pair is booted again on a fresh one
// (bus_kept_daemon). A CURSOR in this process's environment
// (CX_BUS_PORT_CURSOR) walks the 5,000 pairs from a pid- and clock-salted
// start, so no pair repeats inside one run: a pair an earlier case used still
// has that case's TIME_WAIT links on it, which held55 counts (a probe binds
// through them; the :0 pick skipped them). Concurrent test processes start
// apart.
fn bus_free_port_pair() int {
	cur := os.getenv('CX_BUS_PORT_CURSOR')
	mut k := if cur != '' {
		cur.int()
	} else {
		int((u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano() / 1000)) % 5000)
	}
	for _ in 0 .. 5000 {
		p := 10000 + (k % 5000) * 2
		k = (k + 1) % 5000
		mut l := net.listen_tcp(.ip, '127.0.0.1:${p}') or { continue }
		mut l2 := net.listen_tcp(.ip, '127.0.0.1:${p + 1}') or {
			l.close() or {}
			continue
		}
		l2.close() or {}
		l.close() or {}
		os.setenv('CX_BUS_PORT_CURSOR', k.str(), true)
		return p
	}
	panic('connector_bus_test: no free port pair on 127.0.0.1 in 10000..19999')
}

// bus_kept_daemon boots fabric-serve on a port pair the OS reports free
// (bus_free_port_pair; `base` is kept for the call sites' reading, no longer a
// port) and answers the process, the port and the work directory; the caller
// kills it and removes the directory. A boot that still loses its port to
// another process between the probe and the bind (E_NET_ADDR_IN_USE in the
// daemon's log) is retried on a fresh pair, three boots at most (#81).
fn bus_kept_daemon(base int, tag string) (&os.Process, int, string) {
	for boot in 1 .. 4 {
		mut d, port, dir, up := bus_kept_daemon_try(tag, boot)
		if up {
			return d, port, dir
		}
		log := os.read_file(os.join_path(dir, 'daemon.log')) or { '' }
		d.signal_kill()
		if boot < 3 && log.contains('E_NET_ADDR_IN_USE') {
			os.rmdir_all(dir) or {}
			continue
		}
		assert up, 'fabric-serve never came up: ${log}'
	}
	panic('unreachable')
}

fn bus_kept_daemon_try(tag string, boot int) (&os.Process, int, string, bool) {
	port := bus_free_port_pair()
	hport := port + 1
	dir := os.join_path(os.temp_dir(), 'cx-bus-${tag}-${boot}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('bus ${tag}: cannot create ${dir}: ${err}') }
	cfg := os.join_path(dir, 'fabric.service.cx')
	os.write_file(cfg, '[fabric-service
  [bind addr="127.0.0.1:${port}"]
  [health addr="127.0.0.1:${hport}"]
  [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_FABRIC_SEED"]
  [policy mode="mutual"]
  [limits pending-window=32 liveness-ms=30000]
  [fabrics [fabric name="main" store="mem://bus${tag}" tenant="tenant-17"]]
  [principals
    [principal did="${bus_served_did}"
      [grant action="publish" scope="*"]
      [grant action="consume" scope="*"]
      [grant action="observe" scope="*"]]]]') or {
		panic('bus ${tag}: config: ${err}')
	}
	mut d := os.new_process('/bin/sh')
	d.set_args(['-c',
		'CX_FABRIC_SEED=4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb exec "${bus_cx()}" fabric-serve --config "${cfg}" --allow-net=127.0.0.1:${port} --allow-net=127.0.0.1:${hport} --allow-env >"${dir}/daemon.log" 2>&1'])
	d.run()
	testenv.reap_with_parent(d.pid.str())
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		r := http.get('http://127.0.0.1:${hport}/ready') or { continue }
		if r.status_code == 200 && r.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	return d, port, dir, up
}

const bus_kept_feature = "[feature name=order-events version='1'
    [verbs
      [verb name=publish-order via=order-events effect=act
        [summary 'Publish one order event on the declared subject.']
        [intent [do :publish-order]]]
      [verb name=drain-orders via=order-events effect=observe
        [summary 'Drain the order events the consumer group has not committed.']
        [intent [do :drain-orders]]]]
    [source
      [gateway name=order-events kind=bus auth=none rung=complete-ordered
        subject='cx.orders.*' group=order-consumers ack=on-process backend=nats
        [paginate style=sequence max-pages=50 size=@SIZE@]@DLQ@]]]"

// bus_kept_program: the feature above (size=, and max-deliveries=/dlq= when md
// > 0) opened on one handle, a raw fabric link `$raw` beside it on the same
// fabric (the DLQ read and the holder read), the helpers `walk-line` / `pubs`
// / `dlq-line`, and `body` — the case's own bindings and its [probe …] — last.
fn bus_kept_program(served bool, port int, stream string, size int, md int, body string) string {
	dlq := if md > 0 {
		"\n        [dead-letter max-deliveries=${md} dlq='${stream}-dlq']"
	} else {
		''
	}
	feature := bus_kept_feature.replace('@SIZE@', size.str()).replace('@DLQ@', dlq)
	helpers := "[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/fabric' as=fabric]
[?lib 'cx-stdlib/bytes' as=bytes]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/io' as=io]
[?lib '${bus_connector_lib()}' as=connector]

[?def walk-line scope=private pure [returns element] (\$name::string \$walk)
  [?let [= \$os [?to-sequence [?for [in \$o [?to-sequence \$walk]] [where [?match \$o [case [outcome] true] [else false]]] [yield \$o]]]]
        [= \$es [?to-sequence [?for [in \$e [?to-sequence \$walk]] [where [?match \$e [case [err] true] [else false]]]
                 [yield [?match \$e [case [err @code=\$c] [\$string \$c]] [else '']]]]]]
    [?element 'walk' [?attr 'name' \$name]
      [?attr 'pulls' [\$count \$os]]
      [?attr 'delivered' [\$str-join [?to-sequence [?for [in \$o \$os] [yield [\$string \$o@delivered]]]] ',']]
      [?attr 'seqs' [\$str-join [?to-sequence [?for [in \$o \$os] [in \$m \$o/message] [yield [\$string \$m@seq]]]] ',']]
      [?attr 'redelivered' [\$sum [?to-sequence [?for [in \$o \$os] [yield [?else \$o@redelivered 0]]]]]]
      [?attr [?if [= [\$count \$es] 0] [then ()] [else 'stop']] [?if [= [\$count \$es] 0] [then ''] [else [\$first \$es]]]]]]]

[?def seqs-of scope=private pure [returns string] (\$o)
  [\$str-join [?to-sequence [?for [in \$m \$o/message] [yield [\$string \$m@seq]]]] ',']]

[?def dlq-line scope=private impure [returns element] (\$raw \$st::string)
  [?let [= \$d [\$fabric:subscribe \$raw \$st :dead-letter {group: 'dq'}]]
        [= \$ds [?match \$d [case [err] ()] [else [?receive from=\$d max=50 deadline=1500]]]]
    [?element 'dlq' [?attr 'n' [\$count [?to-sequence \$ds]]]
      [?attr 'seqs' [\$str-join [?to-sequence [?for [in \$x \$ds] [in \$y \$x/event/dead-letter] [yield [\$string \$y@seq]]]] ',']]]]]

"
	if served {
		return helpers +
			"[?let [= \$j [\$journal:open 'mem://bus-kept/audit' 'tenant-17']]
  [= \$sink [\$audit:bind \$j {stream: 'cx:audit'}]]
  [= \$f ${feature}]
  [= \$dep [deployment name=bus-served
            [runtime
              [secrets [provider name=bus kind=env]]
              [authz tenant=tenant-17
                [delegation d-bus [tenant tenant-17] [from [principal bus-operator]] [to [module 'cx-platform/connector']]
                  [capabilities [secrets:resolve]] [over 'handle:bus'] [assurance :t1] [signature s]]]
              [connectors
                [connector feature=order-events
                  [gateway name=order-events fabric='xsp://127.0.0.1:${port}' xsp-did='${bus_served_did}' stream=${stream}]
                  [tenant name=tenant-17
                    [credential gateway=order-events handle='handle:bus/bus-seed']]]]]]]
  [= \$host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' \$f] \$dep \$j]]
  [= \$c [\$connector:open \$host 'order-events' {tenant: 'tenant-17'}]]
  [= \$raw [\$fabric:open 'xsp://127.0.0.1:${port}' {tenant: 'tenant-17', did: '${bus_served_did}', seed: [\$bytes:from-hex '${bus_served_seed}']}]]
" +
			body + ']\n'
	}
	return helpers +
		"[?let [= \$j [\$journal:open 'mem://bus-kept/bus' 'tenant-17']]
  [= \$sink [\$audit:bind \$j {stream: 'cx:audit'}]]
  [= \$raw [\$fabric:open \$j]]
  [= \$f ${feature}]
  [= \$host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' \$f] \$j \$raw
     [connector [binding feature=order-events gateway=order-events fabric='mem://bus-kept/bus' stream=${stream}]]]]
  [= \$c [\$connector:open \$host 'order-events']]
" +
		body + ']\n'
}

fn bus_kept_pubs(from int, to int) string {
	mut pubs := ''
	for k in from .. to + 1 {
		pubs += "  [= \$p${k} [\$connector:run \$c 'order-events/publish-order' [do 'order-events/publish-order' [order ${k}]]]]\n"
	}
	return pubs
}

// bus_kept_run writes `prog` into dir/name and runs it on the tier it was
// written for; it answers the exit code and the output.
fn bus_kept_run(served bool, port int, dir string, name string, prog string) (int, string) {
	path := os.join_path(dir, name)
	os.write_file(path, prog) or { panic(err) }
	cmd := if served {
		'BUS_SEED=${bus_served_seed} ${bus_cx()} --allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write ${path} 2>&1'
	} else {
		'${bus_cx()} --allow-read --allow-write --allow-clock --allow-env ${path} 2>&1'
	}
	r := os.execute(cmd)
	return r.exit_code, r.output
}

const bus_kept_drain = "'order-events/drain-orders' [do 'order-events/drain-orders']"

// ── T1: walk-each and walk with ack=on-process over a served group read what the
// embedded tier reads — pulls 1/1/1 and 10/10/5 — and commit every processed
// message: a second walk of the group reads nothing (the committed offset is the
// head, 3 and 25). Today: the named refusal (S46-3) or CXER4926 on page 2.
fn test_connector_bus_kept_subscription_walks_on_process_over_a_served_group() {
	mut d, port, dir := bus_kept_daemon(29000, 'kept1')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	cases := [[3, 1], [25, 10]]
	// the embedded tier's reads (the oracle): an on-process walk's last, empty
	// pull is the one that commits the last processed page
	pulls := [
		"[walk name=walk pulls=4 delivered='1,1,1,0' seqs='1,2,3' redelivered=0]",
		"[walk name=walk pulls=4 delivered='10,10,5,0' seqs='1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23,24,25' redelivered=0]",
	]
	eaches := ['[each [walked pages=4 rows=3]]', '[each [walked pages=4 rows=25]]']
	again := "[walk name=again pulls=1 delivered='0' seqs='' redelivered=0]"
	for i, c in cases {
		for served in [false, true] {
			tier := if served { 'served' } else { 'embedded' }
			walk_body := bus_kept_pubs(1, c[0]) +
				"  [= \$w [\$connector:walk \$c ${bus_kept_drain}]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [\$walk-line 'walk' \$w] [\$walk-line 'again' \$a]]"
			rc1, o1 := bus_kept_run(served, port, dir, 't1w-${i}-${tier}.cx', bus_kept_program(served,
				port, 't1w${i}${tier}', c[1], 0, walk_body))
			assert rc1 == 0 && o1.contains(pulls[i]) && o1.contains(again), 'cx-platform-connector#47 T1: an on-process walk of ${c[0]} orders size=${c[1]} on the ${tier} tier must read ${pulls[i]} and then ${again}: exit ${rc1}: ${o1}'
			each_body := bus_kept_pubs(1, c[0]) +
				"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain} [?fn (\$o) \$o]]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [each \$e] [\$walk-line 'again' \$a]]"
			rc2, o2 := bus_kept_run(served, port, dir, 't1e-${i}-${tier}.cx', bus_kept_program(served,
				port, 't1e${i}${tier}', c[1], 0, each_body))
			assert rc2 == 0 && o2.contains(eaches[i]) && o2.contains(again), 'cx-platform-connector#47 T1: an on-process walk-each of ${c[0]} orders size=${c[1]} on the ${tier} tier must read ${eaches[i]} and then ${again}: exit ${rc2}: ${o2}'
		}
	}
}

// ── T2: T1's 25-order walk-each with max-deliveries=1: one subscription per walk
// spends no §9.1 attempt on a processed message, so the DLQ stays empty.
fn test_connector_bus_kept_subscription_dead_letters_no_processed_message() {
	mut d, port, dir := bus_kept_daemon(29100, 'kept2')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		st := 't2${tier}'
		body := bus_kept_pubs(1, 25) +
			"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain} [?fn (\$o) \$o]]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [each \$e] [\$walk-line 'again' \$a] [\$dlq-line \$raw '${st}-dlq']]"
		rc, o := bus_kept_run(served, port, dir, 't2-${tier}.cx', bus_kept_program(served, port,
			st, 10, 1, body))
		assert rc == 0 && o.contains('[each [walked pages=4 rows=25]]')
			&& o.contains("[walk name=again pulls=1 delivered='0' seqs='' redelivered=0]")
			&& o.contains("[dlq n=0 seqs='']"), 'cx-platform-connector#47 T2: 25 processed orders at max-deliveries=1 on the ${tier} tier must leave the DLQ empty and the group committed through 25: exit ${rc}: ${o}'
	}
}

// ── T3: a consumer death. Process A takes page 1 (2 messages) and dies inside its
// callback (its connection drops; nothing was committed). Process B walks the
// group: at max-deliveries=2 B is redelivered both, the head counted twice and
// nothing dead-lettered, and B's commit moves the offset to 2; at max-deliveries=1
// the head (delivered once, never confirmed) is in the DLQ ONCE and the second is
// delivered — nothing lost. Served only: the embedded tier cannot share a group
// across two processes.
fn test_connector_bus_kept_subscription_redelivers_after_a_consumer_death() {
	mut d, port, dir := bus_kept_daemon(29200, 'kept3')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	for md in [2, 1] {
		st := 't3md${md}'
		took := os.join_path(dir, 'took-${md}')
		a_body := bus_kept_pubs(1, 2) +
			"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain}
           [?fn (\$o) [?let [= \$_w [\$io:write-file '${took}' [\$seqs-of \$o]]] [\$env:exit 3]]]]]
  [probe [each \$e]]"
		rca, oa := bus_kept_run(true, port, dir, 't3a-${md}.cx', bus_kept_program(true, port, st,
			2, md, a_body))
		took_seqs := os.read_file(took) or { '' }
		assert rca == 3 && took_seqs == '1,2', 'cx-platform-connector#47 T3: process A must take page 1 (seqs 1,2) and die inside its callback: exit ${rca}, took "${took_seqs}": ${oa}'
		b_body := "  [= \$w [\$connector:walk \$c ${bus_kept_drain}]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [\$walk-line 'b' \$w] [\$walk-line 'again' \$a] [\$dlq-line \$raw '${st}-dlq']]"
		rcb, ob := bus_kept_run(true, port, dir, 't3b-${md}.cx', bus_kept_program(true, port, st,
			2, md, b_body))
		want := if md == 2 {
			"[walk name=b pulls=2 delivered='2,0' seqs='1,2' redelivered=1] [walk name=again pulls=1 delivered='0' seqs='' redelivered=0] [dlq n=0 seqs='']"
		} else {
			"[walk name=b pulls=2 delivered='1,0' seqs='2' redelivered=0] [walk name=again pulls=1 delivered='0' seqs='' redelivered=0] [dlq n=1 seqs='1']"
		}
		assert rcb == 0 && ob.contains(want), 'cx-platform-connector#47 T3: after A died holding page 1, B at max-deliveries=${md} must read ${want}: exit ${rcb}: ${ob}'
	}
}

// ── T4: the callback answers an err on page 2: the walk stops with that err and
// commits page 1 only; a second walk in the SAME process is the group's holder
// and is handed page 2 again (then page 3), as on the embedded tier.
fn test_connector_bus_kept_subscription_callback_err_leaves_its_page_uncommitted() {
	mut d, port, dir := bus_kept_daemon(29300, 'kept4')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		body := bus_kept_pubs(1, 3) +
			"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain}
           [?fn (\$o) [?if [= [\$seqs-of \$o] '2'] [then [err code='cx-err:T4' message='page 2 not processed']] [else \$o]]]]]
  [= \$w [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [each [?match \$e [case [err @code=\$k] [\$string \$k]] [else \$e]]] [\$walk-line 'second' \$w]]"
		rc, o := bus_kept_run(served, port, dir, 't4-${tier}.cx', bus_kept_program(served, port,
			't4${tier}', 1, 0, body))
		want := "[each cx-err:T4] [walk name=second pulls=3 delivered='1,1,0' seqs='2,3' redelivered=0]"
		assert rc == 0 && o.contains(want), 'cx-platform-connector#47 T4: a callback err on page 2 on the ${tier} tier must leave page 2 uncommitted and hand it to the next walk: ${want}: exit ${rc}: ${o}'
	}
}

// ── T5: two walks in a row on one handle: the second is the holder and reads on,
// and after each walk the group has no holder left (a fresh subscribe of the
// group on another link is assigned=true) — the walk released its subscription.
fn test_connector_bus_kept_subscription_is_released_after_every_walk() {
	mut d, port, dir := bus_kept_daemon(29400, 'kept5')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	holder := "[?with-open [= \$h [\$fabric:subscribe \$raw '@ST@' :cx.orders.* {group: 'order-consumers'}]] [\$string [?else \$h@assigned 'n/a']]]"
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		st := 't5${tier}'
		h := holder.replace('@ST@', st)
		body := bus_kept_pubs(1, 2) +
			'  [= \$w1 [\$connector:walk \$c ${bus_kept_drain}]]
  [= \$h1 ${h}]
' +
			bus_kept_pubs(3, 4) +
			"  [= \$w2 [\$connector:walk \$c ${bus_kept_drain}]]
  [= \$h2 ${h}]
  [probe [\$walk-line 'first' \$w1] [holder \$h1] [\$walk-line 'second' \$w2] [holder \$h2]]"
		rc, o := bus_kept_run(served, port, dir, 't5-${tier}.cx', bus_kept_program(served, port,
			st, 2, 0, body))
		want := if served {
			"[walk name=first pulls=2 delivered='2,0' seqs='1,2' redelivered=0] [holder 'true'] [walk name=second pulls=2 delivered='2,0' seqs='3,4' redelivered=0] [holder 'true']"
		} else {
			"[walk name=first pulls=2 delivered='2,0' seqs='1,2' redelivered=0] [holder n/a] [walk name=second pulls=2 delivered='2,0' seqs='3,4' redelivered=0] [holder n/a]"
		}
		assert rc == 0 && o.contains(want), 'cx-platform-connector#47 T5: two walks in a row on the ${tier} tier must each read on and release the group: ${want}: exit ${rc}: ${o}'
	}
}

// bus_kept_attempts: a probe child [attempts '…'] naming each message's
// delivery attempt count (§9.1), in delivery order, over a walk's pulls.
fn bus_kept_attempts(walk string) string {
	return "[attempts [\$str-join [?to-sequence [?for [in \$o [?to-sequence ${walk}]] [where [?match \$o [case [outcome] true] [else false]]] [in \$m \$o/message] [yield [\$string [?else \$m@attempts 0]]]]] ',']]"
}

// ── T6: the commit of page N reaches the daemon BEFORE page N+1 is read. Process A
// walks 3 orders size=1 and dies inside its callback on page 2 (seq 2): no release
// runs, so page 1 is committed only if its ack was on the fabric before page 2 was
// handed over. Process B is then never handed seq 1. And seq 2, delivered once to A
// and never confirmed, is charged that delivery (§9.1; cx-platform-connector#50,
// cx-platform-fabric#19): at max-deliveries=2 B reads seq 2 at attempts=2 and seq 3
// at attempts=1; at max-deliveries=1 seq 2 is in the DLQ once and B is handed seq 3
// only. Both tiers: the embedded one shares the group across the two processes
// through a file:// journal. A commit deferred to the walk's release, or riding a
// fresh subscription, hands B seq 1 again.
fn test_connector_bus_kept_subscription_commits_page_n_before_page_n_plus_one_is_read() {
	mut d, port, dir := bus_kept_daemon(29500, 'kept6')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	for md in [2, 1] {
		for served in [false, true] {
			tier := if served { 'served' } else { 'embedded' }
			st := 't6md${md}${tier}'
			took := os.join_path(dir, 'took-6-${md}-${tier}')
			journal := 'file://${dir}/t6-${md}-journal'
			a_body := bus_kept_pubs(1, 3) +
				"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain}
           [?fn (\$o) [?if [= [\$seqs-of \$o] '2'] [then [?let [= \$_w [\$io:write-file '${took}' [\$seqs-of \$o]]] [\$env:exit 3]]] [else \$o]]]]]
  [probe [each \$e]]"
			rca, oa := bus_kept_run(served, port, dir, 't6a-${md}-${tier}.cx', bus_kept_program(served,
				port, st, 1, md, a_body).replace('mem://bus-kept/bus', journal))
			took_seqs := os.read_file(took) or { '' }
			assert rca == 3 && took_seqs == '2', 'cx-platform-connector#47 T6 (${tier}): process A must process page 1 (seq 1), be handed page 2 (seq 2) and die inside its callback: exit ${rca}, took "${took_seqs}": ${oa}'
			b_body := "  [= \$w [\$connector:walk \$c ${bus_kept_drain}]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [\$walk-line 'b' \$w] ${bus_kept_attempts('$w')} [\$walk-line 'again' \$a] [\$dlq-line \$raw '${st}-dlq']]"
			rcb, ob := bus_kept_run(served, port, dir, 't6b-${md}-${tier}.cx', bus_kept_program(served,
				port, st, 1, md, b_body).replace('mem://bus-kept/bus', journal))
			want := if md == 2 {
				"[walk name=b pulls=3 delivered='1,1,0' seqs='2,3' redelivered=1] [attempts '2,1'] [walk name=again pulls=1 delivered='0' seqs='' redelivered=0] [dlq n=0 seqs='']"
			} else {
				"[walk name=b pulls=2 delivered='1,0' seqs='3' redelivered=0] [attempts '1'] [walk name=again pulls=1 delivered='0' seqs='' redelivered=0] [dlq n=1 seqs='2']"
			}
			assert rcb == 0 && ob.contains(want), 'cx-platform-connector#47 + #50 T6 (${tier}): A died on page 2 after page 1 was processed: B at max-deliveries=${md} must never see seq 1 and must count A\'s delivery of seq 2 (§9.1): ${want}: exit ${rcb}: ${ob}'
		}
	}
}

// ── T7: the walk releases its link and its subscription on the error paths too —
// (a) a callback err on page 2 and (b) the page bound (max-pages=2 over 5 orders
// size=1). After each, a fresh subscribe of the group on another link is the
// holder (assigned=true: no leaked subscription), and a second walk in the same
// process is handed the uncommitted page again, as on the embedded tier.
fn test_connector_bus_kept_subscription_is_released_at_an_err_and_at_the_page_bound() {
	mut d, port, dir := bus_kept_daemon(29600, 'kept7')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	holder := "[?with-open [= \$h [\$fabric:subscribe \$raw '@ST@' :cx.orders.* {group: 'order-consumers'}]] [\$string [?else \$h@assigned 'n/a']]]"
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		hv := if served { "'true'" } else { 'n/a' }
		// (a) the callback's err
		sta := 't7a${tier}'
		body_a := bus_kept_pubs(1, 3) +
			"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain}
           [?fn (\$o) [?if [= [\$seqs-of \$o] '2'] [then [err code='cx-err:T7' message='page 2 not processed']] [else \$o]]]]]
  [= \$h ${holder.replace('@ST@', sta)}]
  [= \$w [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [each [?match \$e [case [err @code=\$k] [\$string \$k]] [else \$e]]] [holder \$h] [\$walk-line 'second' \$w]]"
		rca, oa := bus_kept_run(served, port, dir, 't7a-${tier}.cx', bus_kept_program(served,
			port, sta, 1, 0, body_a))
		want_a := "[each cx-err:T7] [holder ${hv}] [walk name=second pulls=3 delivered='1,1,0' seqs='2,3' redelivered=0]"
		assert rca == 0 && oa.contains(want_a), 'cx-platform-connector#47 T7 (a): after a callback err on page 2 on the ${tier} tier the walk must have released its subscription (a fresh subscriber is the holder) and page 2 must be handed on: ${want_a}: exit ${rca}: ${oa}'
		// (b) the page bound
		stb := 't7b${tier}'
		body_b := bus_kept_pubs(1, 5) +
			"  [= \$w1 [\$connector:walk \$c ${bus_kept_drain}]]
  [= \$h ${holder.replace('@ST@', stb)}]
  [= \$w2 [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [\$walk-line 'first' \$w1] [holder \$h] [\$walk-line 'second' \$w2]]"
		prog_b := bus_kept_program(served, port, stb, 1, 0, body_b).replace('max-pages=50',
			'max-pages=2')
		rcb, ob := bus_kept_run(served, port, dir, 't7b-${tier}.cx', prog_b)
		want_b := "[walk name=first pulls=2 delivered='1,1' seqs='1,2' redelivered=0 stop=cx-err:CXER6302] [holder ${hv}] [walk name=second pulls=2 delivered='1,1' seqs='2,3' redelivered=0 stop=cx-err:CXER6302]"
		assert rcb == 0 && ob.contains(want_b), 'cx-platform-connector#47 T7 (b): a walk ended by its page bound (max-pages=2) on the ${tier} tier must leave its last page uncommitted, release its subscription and hand that page to the next walk: ${want_b}: exit ${rcb}: ${ob}'
	}
}

// ── cx-platform-connector#48 + #55: outside a held walk every kind=bus attempt
// over a SERVED fabric opened its own fabric link and nothing closed it — 20 `run`
// publishes left 20 client connections open beside the program's own raw link.
// The gateway's link is now held per (handle, gateway) in the session slot across
// runs (#55) and released at $connector:close. The program stops at three points
// — after 1 publish, after 20, after $connector:close — each a FIFO handshake
// (`r<i>` says "counted state reached", `g<i>` blocks until the count is taken),
// so the client's ESTABLISHED sockets to the daemon are counted (lsof on the cx
// pid) while it is alive, with no sleep: 2 and 2 (raw + the held link; the count
// does not grow with N) and then 1 (raw only). Both arms: no group (red on
// 5dae6e8: 2 / 21 / 21) and a group (the held span closes nothing twice).
fn test_connector_bus_served_publishes_leave_no_link_open() {
	mut d, port, dir := bus_kept_daemon(29700, 'link48')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	lsof := os.find_abs_path_of_executable('lsof') or { '' }
	assert lsof != '', 'cx-platform-connector#48: lsof is needed to count the client sockets'
	for arm in ['nogroup', 'group'] {
		mut fifos := []string{}
		for i in 1 .. 4 {
			for k in ['r', 'g'] {
				f := os.join_path(dir, '${arm}-${k}${i}')
				mk := os.execute('mkfifo "${f}"')
				assert mk.exit_code == 0, 'mkfifo ${f}: ${mk.output}'
				fifos << f
			}
		}
		r1, g1, r2, g2, r3 := fifos[0], fifos[1], fifos[2], fifos[3], fifos[4]
		ack := if arm == 'group' { 'group=order-consumers ack=on-receive' } else { 'ack=on-receive' }
		body := "  [= \$s [\$fabric:subscribe \$raw 'idle48' :cx.idle.* {group: 'idle'}]]\n" +
			bus_kept_pubs(1, 1) + "  [= \$r1 [\$io:write-file '${r1}' [\$string \$p1@seq]]]
  [= \$g1 [\$io:write-file '${g1}' 'go']]
" +
			bus_kept_pubs(2, 20) + "  [= \$r2 [\$io:write-file '${r2}' [\$string \$p20@seq]]]
  [= \$g2 [\$io:write-file '${g2}' 'go']]
  [= \$cl [\$connector:close \$c]]
  [= \$r3 [\$io:write-file '${r3}' 'closed']]
  [= \$w [?receive from=\$s max=1 deadline=600000]]
  [probe [parked]]"
		// ack=on-receive honors snapshot-diff, not complete-ordered (CXER6321), and a
		// kind=bus gateway without a group carries no [paginate] (CXER6300, §3.9.3)
		mut prog := bus_kept_program(true, port, 'l48${arm}', 1, 0, body).replace('group=order-consumers ack=on-process',
			ack).replace('rung=complete-ordered', 'rung=snapshot-diff')
		if arm == 'nogroup' {
			prog = prog.replace('\n        [paginate style=sequence max-pages=50 size=1]', '')
			assert !prog.contains('[paginate'), '#48: the group-less gateway must carry no [paginate]'
		}
		path := os.join_path(dir, 'l48-${arm}.cx')
		os.write_file(path, prog) or { panic(err) }
		out := os.join_path(dir, 'l48-${arm}.out')
		// its own process group, stopped as one after the counts; the shell's last
		// step opens every FIFO read-write (never blocks); bus_fifo_within bounds a
		// read for a cx that died or hung (a red), never a wait relied on
		mut sh := os.new_process('/bin/sh')
		sh.use_pgroup = true
		sh.set_args(['-c',
			'BUS_SEED=${bus_served_seed} perl -e "alarm 120; exec @ARGV" "${bus_cx()}" --allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write "${path}" >"${out}" 2>&1; for f in ${fifos.map('"' + it + '"').join(' ')}; do : 1<>"\$f"; done'])
		sh.run()
		testenv.reap_with_parent(sh.pid.str())
		mut seen := []string{}
		mut counts := []string{}
		for i, rf in [r1, r2, r3] {
			got, ok := bus_fifo_within(rf)
			seen << got
			kid := os.execute('pgrep -P ${sh.pid}').output.trim_space()
			counts << if ok && kid != '' {
				os.execute('"${lsof}" -nP -a -p ${kid} -iTCP:${port} -sTCP:ESTABLISHED | tail -n +2 | wc -l').output.trim_space()
			} else {
				'no cx process'
			}
			if i < 2 && ok {
				bus_fifo_within([g1, g2][i])
			}
		}
		sh.signal_pgkill()
		sh.wait()
		sh.close()
		assert seen == ['1', '20', 'closed'] && counts == ['2', '2', '1'], 'cx-platform-connector#48 + #55 (${arm}): the client must hold its raw link + ONE held gateway link after 1 and after 20 served publishes (2, 2 — never one per publish) and its raw link only after \$connector:close (1): read ${seen}, ESTABLISHED ${counts}: ${os.read_file(out) or {
			''
		}}'
	}
}

// bus_kept_daemon_on boots fabric-serve on `port` (health on port+1) over the
// fabric `store` (file:// survives a restart) with its log in `dir`, and answers
// once /ready reads accepting — the daemon T8 stops and boots again.
fn bus_kept_daemon_on(port int, dir string, store string, boot string) &os.Process {
	hport := port + 1
	cfg := os.join_path(dir, 'fabric.service.cx')
	os.write_file(cfg, '[fabric-service
  [bind addr="127.0.0.1:${port}"]
  [health addr="127.0.0.1:${hport}"]
  [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_FABRIC_SEED"]
  [policy mode="mutual"]
  [limits pending-window=32 liveness-ms=30000]
  [fabrics [fabric name="main" store="${store}" tenant="tenant-17"]]
  [principals
    [principal did="${bus_served_did}"
      [grant action="publish" scope="*"]
      [grant action="consume" scope="*"]
      [grant action="observe" scope="*"]]]]') or {
		panic('bus daemon: config: ${err}')
	}
	mut d := os.new_process('/bin/sh')
	d.set_args(['-c',
		'CX_FABRIC_SEED=4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb exec "${bus_cx()}" fabric-serve --config "${cfg}" --allow-net=127.0.0.1:${port} --allow-net=127.0.0.1:${hport} --allow-env --allow-read --allow-write >"${dir}/daemon-${boot}.log" 2>&1'])
	d.run()
	testenv.reap_with_parent(d.pid.str())
	mut up := false
	for _ in 0 .. 100 {
		time.sleep(100 * time.millisecond)
		r := http.get('http://127.0.0.1:${hport}/ready') or { continue }
		if r.status_code == 200 && r.body.contains('[accepting true]') {
			up = true
			break
		}
	}
	assert up, 'fabric-serve (${boot}) never came up: ${os.read_file(os.join_path(dir, 'daemon-${boot}.log')) or {
		''
	}}'
	return d
}

// ── T8: an attempt that errs on the HELD link is an exit of that attempt, so the
// walk releases its link and subscription before the gateway's declared retry,
// and the retry opens afresh. A served group walk (ack=on-process, size=1, 3
// orders, the binding's [retry max=3]) processes page 1; inside page 1's
// callback the harness stops the daemon and boots it again on the same port and
// the same file:// store (handshake by two FIFOs: the callback's first write
// says "page 1 is in hand", its second blocks until the daemon is back; only the
// FIRST processing of page 1 handshakes, so a walk that is handed seq 1 again
// reads processed '1 1 …', a red, never a hang). Page 2's
// call then meets a dead link: the walk must complete — every message processed
// exactly once (1 2 3), nothing left uncommitted (a second walk reads nothing),
// and no subscription of the handle held after (a fresh subscribe is assigned).
fn test_connector_bus_kept_subscription_retries_on_a_fresh_link_after_the_daemon_restarts() {
	port := bus_free_port_pair()
	dir := os.join_path(os.temp_dir(), 'cx-bus-kept8-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('bus kept8: cannot create ${dir}: ${err}') }
	store := 'file://${dir}/store'
	mut d := bus_kept_daemon_on(port, dir, store, 'first')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	st := 't8'
	inhand := os.join_path(dir, 'inhand')
	resume := os.join_path(dir, 'resume')
	done := os.join_path(dir, 'processed')
	for fifo in [inhand, resume] {
		mk := os.execute('mkfifo "${fifo}"')
		assert mk.exit_code == 0, 'mkfifo ${fifo}: ${mk.output}'
	}
	fresh := "[\$fabric:open 'xsp://127.0.0.1:${port}' {tenant: 'tenant-17', did: '${bus_served_did}', seed: [\$bytes:from-hex '${bus_served_seed}']}]"
	body := bus_kept_pubs(1, 3) +
		"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain}
           [?fn (\$o) [?let [= \$_a [\$io:append-file '${done}' [\$concat [\$seqs-of \$o] ' ']]]
                            [= \$_b [?if [= [\$io:read-file '${done}'] '1 ']
                                      [then [?let [= \$_1 [\$io:write-file '${inhand}' '1']] [\$io:write-file '${resume}' '1']]]
                                      [else '']]]
                        \$o]]]]
  [= \$raw2 ${fresh}]
  [= \$h [?with-open [= \$hs [\$fabric:subscribe \$raw2 '${st}' :cx.orders.* {group: 'order-consumers'}]] [\$string [?else \$hs@assigned 'n/a']]]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [each \$e] [holder \$h] [\$walk-line 'again' \$a]]"
	prog := bus_kept_program(true, port, st, 1, 0, body).replace("xsp-did='${bus_served_did}' stream=${st}]",
		"xsp-did='${bus_served_did}' stream=${st}\n                    [retry max=3 delay='100ms' backoff=exponential jitter=equal]]")
	assert prog.contains('[retry max=3'), 'T8: the binding must carry [retry max=3]'
	path := os.join_path(dir, 't8.cx')
	os.write_file(path, prog) or { panic(err) }
	out := os.join_path(dir, 't8.out')
	// the shell's last step opens both FIFOs read-write (never blocks), so a cx
	// that dies before a write still releases the reads below with an empty read;
	// alarm 120 is a ceiling for a cx that hangs (a red), never a wait relied on
	mut sh := os.new_process('/bin/sh')
	sh.set_args(['-c',
		'BUS_SEED=${bus_served_seed} perl -e "alarm 120; exec @ARGV" "${bus_cx()}" --allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write "${path}" >"${out}" 2>&1; echo \$? >"${dir}/rc"; : 1<>"${inhand}"; : 1<>"${resume}"'])
	sh.run()
	testenv.reap_with_parent(sh.pid.str())
	got, _ := bus_fifo_within(inhand)
	if got == '1' {
		// page 1 is in hand: stop the daemon, boot it again on the same port + store
		d.signal_kill()
		d.wait()
		d.close()
		d = bus_kept_daemon_on(port, dir, store, 'second')
		// the callback is blocked in its write of `resume` until this read
		bus_fifo_within(resume)
	}
	sh.wait()
	sh.close()
	rc := (os.read_file(os.join_path(dir, 'rc')) or { '' }).trim_space()
	o := os.read_file(out) or { '' }
	processed := os.read_file(done) or { '' }
	want := "[holder 'true'] [walk name=again pulls=1 delivered='0' seqs='' redelivered=0]"
	// the walk's last, empty pull also reaches the callback (an empty seqs entry)
	assert got == '1' && rc == '0' && processed.fields() == ['1', '2', '3'] && o.contains('rows=3]]')
		&& o.contains(want), 'cx-platform-connector#47 T8: a daemon restart between page 1 and page 2 must end in a walk that processed 1 2 3 exactly once, committed through 3 and holds no subscription: in-hand "${got}", processed "${processed}", exit ${rc}: ${o}'
}

// bus_fifo_within answers bus_fifo_read(fifo) and true, or '' and false when no
// writer has opened and closed the FIFO within the ceiling — a bound for a cx that
// died or hung before its write (a red), never a wait the green path relies on;
// the blocked reader is then released by a read-write open, which never blocks.
fn bus_fifo_within(fifo string) (string, bool) {
	return bus_fifo_within_for(fifo, 150)
}

// bus_fifo_within_for is bus_fifo_within with its own bound in seconds — #59's
// 6,000-call programs park well past 150 s at load, under their 600 s alarm.
fn bus_fifo_within_for(fifo string, secs int) (string, bool) {
	ch := chan string{cap: 1}
	spawn fn (fifo string, ch chan string) {
		ch <- bus_fifo_read(fifo)
	}(fifo, ch)
	select {
		got := <-ch {
			return got, true
		}
		secs * time.second {
			mut f := os.open_file(fifo, 'r+') or { return '', false }
			f.close()
			_ := <-ch
			return '', false
		}
	}
	return '', false
}

// bus_fifo_read opens a FIFO (blocking until its writer opens it) and answers
// everything written before the writer closed it.
fn bus_fifo_read(fifo string) string {
	mut f := os.open(fifo) or { panic('open ${fifo}: ${err}') }
	mut got := []u8{}
	mut buf := []u8{len: 64}
	for {
		n := f.read(mut buf) or { break }
		if n <= 0 {
			break
		}
		got << buf[..n]
	}
	f.close()
	return got.bytestr()
}

// ── cx-platform-connector#49: the daemon's pending-window (32 here) bounds what
// a served subscription holds delivered-unacked, so an on-process page larger than
// it was silently cut to 32. The walk now refuses at its first page, before
// anything is received, naming size= and the window (CXER6320): a size=100 walk
// commits nothing, and a size=32 walk of the same 250 orders then reads 32 x 7,
// 26 and the empty page, as the embedded tier reads at size=32.
fn test_connector_bus_served_walk_refuses_a_page_larger_than_the_daemon_window() {
	mut d, port, dir := bus_kept_daemon(29900, 'win49')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	walked := "[each [walked pages=9 rows=250]] [walk name=again pulls=1 delivered='0' seqs='' redelivered=0]"
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		st := 'w49${tier}'
		journal := 'file://${dir}/w49-journal'
		if served {
			ran := os.join_path(dir, 'w49a-fn-ran')
			a_body := bus_kept_pubs(1, 250) +
				"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain} [?fn (\$o) [?let [= \$_r [\$io:append-file '${ran}' 'x']] \$o]]]]
  [probe [each \$e]]"
			rca, oa := bus_kept_run(true, port, dir, 'w49a.cx', bus_kept_program(true, port, st,
				100, 0, a_body))
			// RULED design-connector45b 22:45: a refusal raised before any receive is an err
			// under the CXER0140 wrapper (exit != 0), as every refusal in this module; the
			// callback never ran
			assert rca != 0 && oa.contains('CXER6320') && oa.contains('size=') && oa.contains('100')
				&& oa.contains('32') && !oa.contains('[walked') && !os.exists(ran), 'cx-platform-connector#49: a served on-process walk with size=100 over a daemon pending-window of 32 must refuse at its first page naming size= and the window (CXER6320), never walk short pages, and never call \$fn: callback ran ${os.exists(ran)}, exit ${rca}: ${oa}'
		}
		pubs := if served { '' } else { bus_kept_pubs(1, 250) }
		b_body := pubs +
			"  [= \$e [\$connector:walk-each \$c ${bus_kept_drain} [?fn (\$o) \$o]]]
  [= \$a [\$connector:walk \$c ${bus_kept_drain}]]
  [probe [each \$e] [\$walk-line 'again' \$a]]"
		rcb, ob := bus_kept_run(served, port, dir, 'w49b-${tier}.cx', bus_kept_program(served,
			port, st, 32, 0, b_body).replace('mem://bus-kept/bus', journal))
		assert rcb == 0 && ob.contains(walked), 'cx-platform-connector#49 (${tier}): after the refused size=100 walk committed nothing, a size=32 walk of the 250 orders must read 32 x 7, 26 and the empty page: ${walked}: exit ${rcb}: ${ob}'
	}
}

// ── cx-platform-connector#51: a consuming kind=bus gateway with ack=on-receive and
// NO group= (no [paginate], so it validates) drained by failing every pull — the
// ack needs a group (CXER4923, hidden under CXER0140) — and, served, each failed
// drain left its link open. Its drain reads without committing (§3.18: it
// re-reads from its floor after a restart): 3 published, the first drain reads 3,
// the next ones 0, on both tiers, and a FRESH process re-reads the 3 (nothing was
// committed: the embedded tier keeps its stream in a file:// journal across the
// two processes); served, after seven drains the client holds ONE connection to
// the daemon (its raw link), counted as in #48's case.
fn test_connector_bus_groupless_gateway_drains_without_a_commit() {
	mut d, port, dir := bus_kept_daemon(29950, 'ng51')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	lsof := os.find_abs_path_of_executable('lsof') or { '' }
	assert lsof != '', 'cx-platform-connector#51: lsof is needed to count the client sockets'
	mut drains := ''
	for k in 1 .. 8 {
		drains += "  [= \$r${k} [\$connector:run \$c ${bus_kept_drain}]]
  [= \$s${k} [?match \$r${k} [case [err @code=\$q] [\$string \$q]] [else [\$string \$r${k}@delivered]]]]
"
	}
	line := "[\$concat \$s1 [\$concat ',' [\$concat \$s2 [\$concat ',' \$s7]]]]"
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		fifo := os.join_path(dir, 'ready-${tier}')
		park := if served {
			"  [= \$i [\$fabric:subscribe \$raw 'idle51' :cx.idle.* {group: 'idle'}]]
  [= \$wr [\$io:write-file '${fifo}' ${line}]]
  [= \$w [?receive from=\$i max=1 deadline=600000]]
  [probe [parked]]"
		} else {
			'  [probe [drains ${line}]]'
		}
		journal := 'file://${dir}/ng51-journal'
		prog := bus_kept_program(served, port, 'ng51${tier}', 1, 0, bus_kept_pubs(1, 3) + drains +
			park).replace('group=order-consumers ack=on-process', 'ack=on-receive').replace('rung=complete-ordered',
			'rung=snapshot-diff').replace('\n        [paginate style=sequence max-pages=50 size=1]',
			'').replace('mem://bus-kept/bus', journal)
		assert !prog.contains('[paginate') && !prog.contains('group=order-consumers'), '#51: the gateway must carry no group= and no [paginate]'
		fresh := bus_kept_program(served, port, 'ng51${tier}', 1, 0, drains + '  [probe [fresh \$s1]]').replace('group=order-consumers ack=on-process',
			'ack=on-receive').replace('rung=complete-ordered', 'rung=snapshot-diff').replace('\n        [paginate style=sequence max-pages=50 size=1]',
			'').replace('mem://bus-kept/bus', journal)
		if !served {
			rc, o := bus_kept_run(false, port, dir, 'ng51-embedded.cx', prog)
			assert rc == 0 && o.contains("[drains '3,0,0']"), 'cx-platform-connector#51 (embedded): a group-less on-receive drain must read 3, then 0, then 0 — never a spent retry budget: exit ${rc}: ${o}'
			rcf, of := bus_kept_run(false, port, dir, 'ng51-embedded-fresh.cx', fresh)
			assert rcf == 0 && of.contains("[fresh '3']"), 'cx-platform-connector#51 (embedded): a fresh process must re-read the 3 (no commit): exit ${rcf}: ${of}'
			continue
		}
		mk := os.execute('mkfifo "${fifo}"')
		assert mk.exit_code == 0, 'mkfifo ${fifo}: ${mk.output}'
		path := os.join_path(dir, 'ng51-served.cx')
		os.write_file(path, prog) or { panic(err) }
		out := os.join_path(dir, 'ng51-served.out')
		mut sh := os.new_process('/bin/sh')
		sh.use_pgroup = true
		sh.set_args(['-c',
			'BUS_SEED=${bus_served_seed} perl -e "alarm 120; exec @ARGV" "${bus_cx()}" --allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write "${path}" >"${out}" 2>&1; : 1<>"${fifo}"'])
		sh.run()
		testenv.reap_with_parent(sh.pid.str())
		ready, _ := bus_fifo_within(fifo)
		kid := os.execute('pgrep -P ${sh.pid}').output.trim_space()
		count := if kid != '' {
			os.execute('"${lsof}" -nP -a -p ${kid} -iTCP:${port} -sTCP:ESTABLISHED | tail -n +2 | wc -l').output.trim_space()
		} else {
			'no cx process'
		}
		sh.signal_pgkill()
		sh.wait()
		sh.close()
		rcf, of := bus_kept_run(true, port, dir, 'ng51-served-fresh.cx', fresh)
		// #55: raw link + the gateway's one held link
		assert ready == '3,0,0' && count == '2' && rcf == 0 && of.contains("[fresh '3']"), 'cx-platform-connector#51 (served): fresh process "${of}"; a group-less on-receive drain: a group-less on-receive drain must read 3, then 0, then 0, and seven drains must leave TWO connections (the raw link + the one held link of the gateway, #55): drains "${ready}", ESTABLISHED sockets ${count}: ${os.read_file(out) or {
			''
		}}'
	}
}

// bus_parked_sockets runs `prog` (served, on `port`) in its own process group;
// the program writes a line into `fifo` once its work is done and then parks.
// It answers that line, the cx client's ESTABLISHED sockets to the daemon port
// (lsof on the cx pid), the TIME_WAIT sockets on that port (closed links — a
// link per run leaves one each) and the program's output, then stops the group.
fn bus_parked_sockets(port int, dir string, name string, prog string, fifo string) (string, string, string, string) {
	lsof := os.find_abs_path_of_executable('lsof') or { '' }
	assert lsof != '', 'lsof is needed to count the client sockets'
	mk := os.execute('mkfifo "${fifo}"')
	assert mk.exit_code == 0, 'mkfifo ${fifo}: ${mk.output}'
	path := os.join_path(dir, '${name}.cx')
	os.write_file(path, prog) or { panic(err) }
	out := os.join_path(dir, '${name}.out')
	mut sh := os.new_process('/bin/sh')
	sh.use_pgroup = true
	sh.set_args(['-c',
		'BUS_SEED=${bus_served_seed} perl -e "alarm 240; exec @ARGV" "${bus_cx()}" --allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write "${path}" >"${out}" 2>&1; : 1<>"${fifo}"'])
	sh.run()
	testenv.reap_with_parent(sh.pid.str())
	ready, _ := bus_fifo_within(fifo)
	kid := os.execute('pgrep -P ${sh.pid}').output.trim_space()
	est := if kid != '' {
		os.execute('"${lsof}" -nP -a -p ${kid} -iTCP:${port} -sTCP:ESTABLISHED | tail -n +2 | wc -l').output.trim_space()
	} else {
		'no cx process'
	}
	tw := if os.exists_in_system_path('netstat') {
		os.execute("netstat -an | grep -E '127[.]0[.]0[.]1[.:]${port}[^0-9]' | grep -c TIME_WAIT").output.trim_space()
	} else {
		os.execute("ss -tan | grep -E '127[.]0[.]0[.]1:${port}[^0-9]' | grep -c TIME-WAIT").output.trim_space()
	}
	sh.signal_pgkill()
	sh.wait()
	sh.close()
	return ready, est, tw, os.read_file(out) or { '' }
}

// ── cx-platform-connector#55: a served kind=bus gateway's link is HELD per
// (handle, gateway) in the session slot across runs (released at
// $connector:close, dropped on an attempt's err), not opened and closed per run.
// 1,000 run publishes through a group-less served gateway, then parked: the
// client holds TWO sockets to the daemon (its raw link + the gateway's one held
// link) and NO link was closed on the way (0 TIME_WAIT on the daemon port; a link
// per run leaves ~1,000). The wall time per publish is reported, not asserted.
fn test_connector_bus_served_gateway_holds_one_link_across_runs() {
	mut d, port, dir := bus_kept_daemon(30000, 'held55')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	n := 1000
	fifo := os.join_path(dir, 'ready55')
	body := bus_kept_pubs(1, n) +
		"  [= \$s [\$fabric:subscribe \$raw 'idle55' :cx.idle.* {group: 'idle'}]]
  [= \$r [\$io:write-file '${fifo}' [\$string \$p${n}@seq]]]
  [= \$w [?receive from=\$s max=1 deadline=600000]]
  [probe [parked]]"
	prog := bus_kept_program(true, port, 'h55', 1, 0, body).replace('group=order-consumers ack=on-process',
		'ack=on-receive').replace('rung=complete-ordered', 'rung=snapshot-diff').replace('\n        [paginate style=sequence max-pages=50 size=1]',
		'')
	t0 := time.now()
	ready, est, tw, out := bus_parked_sockets(port, dir, 'h55', prog, fifo)
	per := f64(time.since(t0).microseconds()) / f64(n)
	println('cx-platform-connector#55: ${n} served publishes, ${per:.1f} us per publish (wall, startup included)')
	assert ready == '${n}' && est == '2' && tw == '0', 'cx-platform-connector#55: ${n} served run publishes must ride ONE held gateway link: read seq "${ready}", client ESTABLISHED ${est} (want 2: raw + held), TIME_WAIT on the daemon port ${tw} (want 0): ${out}'
}

// ── cx-platform-connector#62: a run's per-call cost does not depend on how many
// calls came before it. The attempt count of §4.4 was read as the delta of a
// spend window that gains one record per call, so every run materialized the
// whole history twice (O(N) a call). 3,000 embedded publishes on one handle: the
// last 300 cost under 1.5x the first 300 (wall per chunk, one process); every
// publish answers its receipt.
fn test_connector_run_cost_does_not_grow_with_the_calls_before_it() {
	dir := os.join_path(os.temp_dir(), 'cx-bus-62-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('bus 62: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	body := "  [= \$chunk [?fn (\$a \$b) [?let [= \$t0 [\$time:monotonic-now]]
       [= \$r [?to-sequence [?for [in \$k [\$range \$a \$b]] [yield [\$connector:run \$c 'order-events/publish-order' [do 'order-events/publish-order' [order \$k]]]]]]]
       [= \$t1 [\$time:monotonic-now]]
     [?element 'chunk' [?attr 'ns' [- \$t1 \$t0]] [?attr 'errs' [\$count [?to-sequence [?for [in \$x \$r] [where [?match \$x [case [err] true] [else false]]] [yield \$x]]]]]]]]]
  [= \$early [\$chunk 1 300]]
  [= \$mid [\$chunk 301 2700]]
  [= \$late [\$chunk 2701 3000]]
  [probe early=[\$string \$early@ns] late=[\$string \$late@ns] errs=[+ [+ \$early@errs \$mid@errs] \$late@errs]]"
	prog := "[?lib 'cx-stdlib/time' as=time]\n" + bus_kept_program(false, 0, 'run62', 1, 0, body)
	rc, out := bus_kept_run(false, 0, dir, 'r62.cx', prog)
	early := out.find_between("early='", "'").i64()
	late := out.find_between("late='", "'").i64()
	assert rc == 0 && out.contains('errs=0') && early > 0 && late > 0 && f64(late) < 1.5 * f64(early), 'cx-platform-connector#62: the last 300 of 3,000 runs on one handle must cost under 1.5x the first 300 (early ${early} ns, late ${late} ns, ratio ${f64(late) / f64(early)}), every publish answered: exit ${rc}: ${out}'
}

// ── #54: a publish over the bound its link can carry is refused BEFORE send, on both tiers ──
// FRAME-1 (a), design-connector45b 22:33: the bound a kind=bus publish holds is
// min(the adapter's declared max-message-bytes (64 MiB), the served link's
// max-frame-bytes (the [fabric] handle's, 16 MiB when the peer advertises none)).
// An event over it is refused before it is sent with CXER6323 — the bound class,
// retryable=false, under the CXER0140 'refused, not retried' wrapper — never the
// retryable CXER6307 a dropped connection reads as; the daemon never sees it (the
// next publish takes the next seq) and the SAME handle publishes again after it.
// Embedded (no frame): 1 MB and 20 MB publish, 70 MB is refused CXER6323.
// Served on a daemon advertising the default frame: 1 MB publishes, 20 MB and
// 70 MB are refused CXER6323 before send. Red on 5367cfe: the served 20 MB
// publish answers CXER6307 (retryable, 'the connection or the session dropped').
fn bus_bound_body() string {
	return "  [= \$pub [?fn (\$n) [?let [= \$r [\$connector:run \$c 'order-events/publish-order' [do 'order-events/publish-order' [order [\$str-repeat 'x' \$n]]]]]
                       [?match \$r
                         [case [err] [\$concat [\$string \$r@code] ' attempts=' [\$string [?else \$r@attempts '']] ' ' [\$string \$r@message]]]
                         [case [outcome @seq=\$s] [\$concat 'seq=' [\$string \$s]]]
                         [else '?']]]]]
  [= \$one [\$pub 1000000]]
  [= \$twenty [\$pub 20000000]]
  [= \$seventy [\$pub 70000000]]
  [= \$small [\$pub 1000]]
  [probe [one \$one] [twenty \$twenty] [seventy \$seventy] [small \$small]]"
}

fn bus_bound_field(out string, name string) string {
	at := out.index('[${name} ') or { return '' }
	rest := out[at + name.len + 2..]
	end := rest.index('] [') or { rest.index(']]') or { rest.len } }
	return rest[..end]
}

fn test_connector_bus_oversize_publish_is_refused_before_send_on_both_tiers() {
	mut d, port, dir := bus_kept_daemon(30100, 'bound54')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	for served in [false, true] {
		tier := if served { 'served' } else { 'embedded' }
		prog := bus_kept_program(served, port, 'b54${tier}', 1, 0, bus_bound_body()).replace('group=order-consumers ack=on-process',
			'ack=on-receive').replace('rung=complete-ordered', 'rung=snapshot-diff').replace('\n        [paginate style=sequence max-pages=50 size=1]',
			'')
		rc, out := bus_kept_run(served, port, dir, 'bound54-${tier}.cx', prog)
		shown := out#[..1200]
		assert rc == 0, '#54 ${tier}: the program must end with its probe: exit ${rc}: ${shown}'
		one := bus_bound_field(out, 'one')
		twenty := bus_bound_field(out, 'twenty')
		seventy := bus_bound_field(out, 'seventy')
		small := bus_bound_field(out, 'small')
		assert one.contains('seq=1'), '#54 ${tier}: a 1,000,000-octet order publishes as seq 1: ${shown}'
		assert !seventy.contains('CXER6307') && seventy.contains('CXER6323'), '#54 ${tier}: a 70,000,000-octet order is over the declared 64 MiB bound — CXER6323, never the retryable CXER6307: ${seventy}'
		if served {
			assert !twenty.contains('CXER6307'), '#54 served: a 20,000,000-octet order over the link\'s 16 MiB frame must be refused before send, not sent and dropped as the retryable CXER6307: ${twenty}'
			assert twenty.contains('CXER0140') && twenty.contains('refused, not retried: cx-err:CXER6323') && twenty.contains('attempts=1'), '#54 served: the refusal is CXER6323 under the CXER0140 wrapper, attempts=1: ${twenty}'
			assert small.contains('seq=2'), '#54 served: the daemon never saw the refused orders (the next publish is seq 2) and the SAME handle publishes after them: ${small}'
		} else {
			assert twenty.contains('seq=2'), '#54 embedded: a 20,000,000-octet order is under the declared 64 MiB bound and publishes as seq 2: ${twenty}'
			assert small.contains('seq=3'), '#54 embedded: the handle publishes after the refusal, seq 3: ${small}'
		}
	}
}

// ── cx-platform-connector#59: a long-lived served consumer does not grow per call ──
// One process runs a verb N times, then parks; its resident memory is read while
// parked, at N=1,000 and at N=6,000 (two processes, sweep-conn-a's lx.sh shape): the
// first 1,000 calls are the warm-up, and the measure is the growth over calls 1,000 ->
// 6,000 — the 100 -> 1,000 window held the collector's one-time heap step, so it read
// load, not growth (RULING (DISPATCHER, DECIDE-1) 02:52 ET 12-08: ONE test, alone AND
// at load). The program's audit journal is on file:// — a mem:// journal holds every §4.4 record
// in memory by construction, which is not the connector's to free. Bar: the growth
// from 1,000 to 6,000 is at most 20 KB a call, for run publish and for walk (group,
// ack=on-process), served and embedded, and the served client holds its raw link
// and at most one connector link while parked. Before the kept link (#55) a served publish
// grew ~175 KB a call and a served walk ~1.1 MB a call (sweep-conn-a, 5dae6e8);
// on 5367cfe it reads ~5 KB a call, LESS than the embedded tier.
fn bus_rss_body(arm string, n int, fifo string) string {
	call := if arm == 'pub' {
		"[?match [\$connector:run \$c 'order-events/publish-order' [do 'order-events/publish-order' [order \$i]]] [case [err] 0] [else 1]]"
	} else {
		"[?match [\$connector:walk \$c ${bus_kept_drain}] [case [err] 0] [else 1]]"
	}
	return "  [= \$p0 [\$connector:run \$c 'order-events/publish-order' [do 'order-events/publish-order' [order 0]]]]
  [= \$n [\$sum [?to-sequence [?for [in \$i [\$range 1 ${n}]] [yield ${call}]]]]]
  [= \$s [\$fabric:subscribe \$raw 'idle59' :cx.idle.* {group: 'idle'}]]
  [= \$r [\$io:write-file '${fifo}' [\$string \$n]]]
  [= \$w [?receive from=\$s max=1 deadline=600000]]
  [probe [parked]]"
}

// bus_parked_rss runs prog until it writes its FIFO (parked), then answers what it
// wrote, its resident KB and its ESTABLISHED sockets to port (0 when not served).
fn bus_parked_rss(served bool, port int, dir string, name string, prog string, fifo string) (string, int, string) {
	mk := os.execute('mkfifo "${fifo}"')
	assert mk.exit_code == 0, 'mkfifo ${fifo}: ${mk.output}'
	path := os.join_path(dir, '${name}.cx')
	os.write_file(path, prog) or { panic(err) }
	out := os.join_path(dir, '${name}.out')
	flags := if served {
		'--allow-net=127.0.0.1:${port} --allow-env --allow-clock --allow-read --allow-write'
	} else {
		'--allow-env --allow-clock --allow-read --allow-write'
	}
	mut sh := os.new_process('/bin/sh')
	sh.use_pgroup = true
	sh.set_args(['-c',
		'BUS_SEED=${bus_served_seed} perl -e "alarm 600; exec @ARGV" "${bus_cx()}" ${flags} "${path}" >"${out}" 2>&1; : 1<>"${fifo}"'])
	sh.run()
	testenv.reap_with_parent(sh.pid.str())
	ready, _ := bus_fifo_within_for(fifo, 540)
	kid := os.execute('pgrep -P ${sh.pid}').output.trim_space()
	rss := if kid != '' { os.execute('ps -o rss= -p ${kid}').output.trim_space().int() } else { 0 }
	est := if kid != '' && served {
		os.execute('lsof -nP -a -p ${kid} -iTCP:${port} -sTCP:ESTABLISHED | tail -n +2 | wc -l').output.trim_space()
	} else {
		'0'
	}
	sh.signal_pgkill()
	sh.wait()
	sh.close()
	o := os.read_file(out) or { '' }
	assert ready != '', '#59 ${name}: the program never parked: ${o#[..600]}'
	return ready, rss, est
}

fn test_connector_bus_long_lived_consumer_does_not_grow_per_call() {
	mut d, port, dir := bus_kept_daemon(30200, 'rss59')
	defer {
		d.signal_kill()
		os.rmdir_all(dir) or {}
	}
	for served in [true, false] {
		tier := if served { 'served' } else { 'embedded' }
		for arm in ['pub', 'walk'] {
			mut rss := []int{}
			for n in [1000, 6000] {
				name := '${tier}-${arm}-${n}'
				fifo := os.join_path(dir, 'ready-${name}')
				st := 'r59${tier}${arm}${n}'
				mut prog := bus_kept_program(served, port, st, 10, 0, bus_rss_body(arm, n, fifo))
				prog = prog.replace("'mem://bus-kept/audit'", "'file://${dir}/audit-${name}'")
				prog = prog.replace('mem://bus-kept/bus', 'file://${dir}/bus-${name}')
				if arm == 'pub' {
					prog = prog.replace('group=order-consumers ack=on-process', 'ack=on-receive').replace('rung=complete-ordered',
						'rung=snapshot-diff').replace('\n        [paginate style=sequence max-pages=50 size=10]', '')
				}
				ready, kb, est := bus_parked_rss(served, port, dir, name, prog, fifo)
				assert ready == '${n}', '#59 ${name}: every call must answer a value: ${ready} of ${n}'
				if served {
					assert est.int() in [1, 2], '#59 ${name}: the parked served client holds its raw link and at most ONE connector link (0 leaked): ${est}'
				}
				rss << kb
			}
			per := (rss[1] - rss[0]) / 5000
			println('cx-platform-connector#59 ${tier} ${arm}: rss ${rss[0]} KB at 1,000 -> ${rss[1]} KB at 6,000 = ${per} KB a call')
			assert per <= 20, '#59 ${tier} ${arm}: a long-lived consumer grows at most 20 KB a call from 1,000 to 6,000 calls (after the 1,000-call warm-up): ${rss[0]} KB -> ${rss[1]} KB = ${per} KB a call'
		}
	}
}

// merge-speed-a (12-11): the pair a served case boots on is free AND under the
// ephemeral ranges, so no outgoing connection's source port can take it between
// the probe and the daemon's bind (merge 479: 'bind health 127.0.0.1:60027:
// E_NET_ADDR_IN_USE'). Red on the :0 pairs (49152+ on macOS); a pair a
// listener holds is stepped over.
fn test_bus_free_port_pair_is_under_the_ephemeral_ranges_and_free() {
	for _ in 0 .. 20 {
		p := bus_free_port_pair()
		assert p >= 1024 && p + 1 < 32768, 'bus_free_port_pair answered ${p}, inside an ephemeral range (Linux 32768+, macOS 49152+)'
		mut l := net.listen_tcp(.ip, '127.0.0.1:${p}') or { panic('port ${p} was answered free and is held: ${err}') }
		mut l2 := net.listen_tcp(.ip, '127.0.0.1:${p + 1}') or {
			l.close() or {}
			panic('port ${p + 1} was answered free and is held: ${err}')
		}
		// held now: the next answer must step over this pair
		q := bus_free_port_pair()
		l2.close() or {}
		l.close() or {}
		assert q != p && q + 1 != p && q != p + 1, 'bus_free_port_pair answered ${q} while ${p}/${p + 1} were held'
	}
}

// merge-speed-a (12-11): no pair repeats inside one run — a pair an earlier
// served case used still carries that case's TIME_WAIT links, and held55
// counts TIME_WAIT on its daemon port (it read 7 and 15 under load when a
// clock salt in whole microseconds gave five starts a process).
fn test_bus_free_port_pair_never_repeats_inside_one_run() {
	mut seen := map[int]bool{}
	for i in 0 .. 40 {
		p := bus_free_port_pair()
		assert p !in seen, 'pair ${p} answered twice in one run (call ${i + 1})'
		seen[p] = true
	}
}
