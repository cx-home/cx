module main

import os
import testenv
import time

// xap_host_courier_test.v — the deployment host as a live process: its
// blocking park is the boot fiber's sched SAFEPOINT (RULED: XAP-1b, 1358-a;
// cx-home/cx-platform-xap#2) and the flow runner it embeds boots, reports and
// refuses as the distribution spec §6.3.1 says (RULED: XAP-1a).
//
// Black-box, like xap_fulfilment_test.v: every program is a cx program run by
// the real binary, and each binds a loopback socket, so this is a real-socket
// step (INT-8). It imports no cx module, so it costs no whole-graph link.

fn xhc_cx_binary() string {
	return testenv.cx_bin()
}

// Disjoint port band (27100-27199) from http (26400) / store-wire (26600) /
// wire (26700) / xap-host (26800) / fulfilment (26900) / serve-cap (27000).
fn xhc_pick_port() int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano())) % 100
	return 27100 + int(salt)
}

fn xhc_tmp(tag string) string {
	tmp := os.join_path(os.temp_dir(), 'cx-xap-host-courier-${tag}-${os.getpid()}')
	os.rmdir_all(tmp) or {}
	os.mkdir_all(tmp) or { panic('mkdir ${tmp}: ${err}') }
	return tmp
}

fn xhc_write(dir string, name string, content string) string {
	p := os.join_path(dir, name)
	os.write_file(p, content) or { panic('write ${p}: ${err}') }
	return p
}

// xhc_run_bounded runs `cx ARGS` and answers (exit code, log text, whether it
// ENDED inside `limit`). A process still alive at the limit is killed and
// reported as not ended — which is exactly the pre-fix behavior of a blocking
// host whose park never fired a timer.
fn xhc_run_bounded(cxbin string, args []string, log string, limit time.Duration) (int, string, bool) {
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c', 'exec ${cxbin} ${args.join(' ')} > ${log} 2>&1'])
	proc.run()
	deadline := time.now().add(limit)
	for proc.is_alive() && time.now() < deadline {
		time.sleep(20 * time.millisecond)
	}
	if proc.is_alive() {
		proc.signal_kill()
		proc.wait()
		proc.close()
		return -1, os.read_file(log) or { '' }, false
	}
	proc.wait()
	code := proc.code
	proc.close()
	return code, os.read_file(log) or { '' }, true
}

// ── cx-home/cx-platform-xap#2 — a blocking host fires the timers it holds ──
//
// A hosted deployment arms ONE `[$sched:after 100ms …]` timer and then blocks
// in `[$xap:host …]`. The callback exits the process with 7, so the process
// ENDING with 7 inside the wait is the timer having fired at the host's park.
// Red before XAP-1b: the park was `time.sleep(time.hour)` with no `sch_pump`,
// so the process parked for the whole limit and was killed.
fn test_blocking_host_park_is_a_sched_safepoint() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('timer')
	defer {
		os.rmdir_all(tmp) or {}
	}
	prog := xhc_write(tmp, 'timer.cx', "[?lib 'cx-platform/xap' as=xap]\n" +
		"[?lib 'cx-platform/store' as=store]\n" + "[?lib 'cx-stdlib/sched' as=sched]\n" +
		"[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$t [\$sched:after 100ms [?fn () [\$env:exit 7]]]]\n' +
		'      [= \$s [\$store:open "mem://xap-host-courier-timer"]]\n' +
		'  [\$xap:host [xap name=timer] {url: "http://127.0.0.1:${port}" store: \$s}]]\n')
	code, log, ended := xhc_run_bounded(cxbin, ['--allow-net=127.0.0.1:${port}', '--allow-clock',
		prog], os.join_path(tmp, 'timer.log'), 10 * time.second)
	assert ended, 'a blocking [\$xap:host] parked for 10s with a 100ms timer armed — its park is not a sched safepoint (cx-home/cx-platform-xap#2): ${log}'
	assert code == 7, 'the armed timer\'s callback did not run inside the wait (exit ${code}): ${log}'
}

// ── RULED: SYNC-6 — the host arms a [sync] row's cadence at boot ──────────
//
// A deployment whose `[connector feature=toy]` row carries
// `[sync source=items every=1s]` (and, in a second deployment, `cron='0 3 * * *'`)
// boots: each source is opened at the binding boot by cx-platform/sync's
// REAL `open` (sync.md §6.2), armed through sched at the ARM point — durably,
// over the host's journal — and the boot report names each armed timer beside
// the opened connector (the distribution spec §6.3.1, xap.md §8;
// sync-l55-006a, sync-l55-006b). Each tick of the every= source is one real
// `sync:run` over the seeded sqlite source: the first commits three creates
// and the watermark (09:30 less the 5m overlap), the next ones advance
// nothing; one audit record per run. One host per tenant (KIT4-2), so the
// source's watermark stream is `sync:<deployment>/<feature>/<gateway>/<verb>` and its
// deltas land on `<feature>/<gateway>/<verb>` (cx-platform-connector#26), in the
// host's own tenant journal. A row naming a gateway the feature does not
// declare, and a gateway `open` refuses (no [capture]), both refuse the BOOT.

const xhs_toy_spec = "[feature name=toy version=1.0.0
 [summary 'A toy item book the host captures on a cadence.']
 [nouns [noun name=item [summary 'One item.'] [field name=id type=text] [field name=label type=text] [field name=updated-at type=instant]]]
 [verbs
  [verb name=list-items effect=observe via=items statement=list-items target='main.items'
   [summary 'Walk the item book by its cursor column.'] [intent [do :list-items [since]]] [reads item]]
  [verb name=count-items effect=observe via=plain statement=count-items target='main.items'
   [summary 'Count the items.'] [intent [do :count-items]] [reads item]]]
 [source
  [gateway name=items kind=db priority=1 backend=sqlite isolation=serializable schema=main rung=snapshot-diff doc='the item book'
   [paginate style=cursor max-pages=50 path=walk_key param=after size=2]
   [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m deletes=unobservable]
   [statement name=list-items op=read
     sql=\"SELECT id, label, updated_at, updated_at || '|' || id AS walk_key FROM items WHERE updated_at >= coalesce(:since, '') AND updated_at || '|' || id > coalesce(:after, '') ORDER BY updated_at, id LIMIT 2\"]]
  [gateway name=plain kind=db priority=3 backend=sqlite isolation=serializable schema=main rung=snapshot-diff doc='the item book, read with no capture'
   [statement name=count-items op=read sql='SELECT count(*) AS n FROM items']]]
 [governance [grant verb=list-items to=any] [grant verb=count-items to=any]]
 [requirements
  [requirement kind=functional as=resident traces=list-items [want 'to see the items'] [so 'the list is current']]
  [requirement kind=functional as=resident traces=count-items [want 'to count the items'] [so 'the total is known']]]]"

// the test key the deployment's sealed provider reads through key-from=; it
// guards nothing but this case's own fixture.
const xhs_key = '000102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f'

const xhs_publish = r"[?lib 'cx-platform/xap' as=xap]
[?lib 'cx-platform/store' as=store]
[?lib 'cx-stdlib/crypto' as=crypto]
[?lib 'cx-stdlib/did' as=did]
[?lib 'cx-stdlib/io' as=io]
[?let [= $s [$store:open 'file://./registry']]
 [= $kp [$crypto:ed25519-keypair]]
 [= $pub [$did:key-create $kp@public]]
 [= $t [$xap:pkg-tree [?element 'entry' [?attr 'path' 'toy.feature.cxd'] [$io:read-file 'toy.feature.cxd']]]]
 [= $d [?element 'package' [?attr 'name' 'toy'] [?attr 'version' '1.0.0'] [?attr 'kind' 'feature'] [?element 'publisher' [?attr 'did' $pub]]]]
 [= $sl [$xap:pkg-seal $s $t $d]]
 [= $m [$store:put-doc $s [$xap:pkg-sign [$store:get-doc $s $sl@manifest] $kp@private]]]
 [$xap:pkg-publish $s 'toy' '1.0.0' $m]]
"

const xhs_install = r"[?lib 'cx-platform/xap' as=xap]
[?lib 'cx-platform/store' as=store]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?let [= $argv [$env:argv]]
      [= $s [$store:open 'file://./registry']]
      [= $x0 [$first [$cx:select [$cx:parse [$io:read-file [$nth $argv 2]]] '//xap']]]
      [; the test filed toy itself: it accepts the publisher it made (cx-platform-xap#33, DESIGN-33 §2) ]
      [= $pubs {'*': [$xap:pkg-fetch $s 'toy@1.0.0']/publisher@did}]
      [= $i [$xap:pkg-install $x0 $s 'toy@1.0.0' {publishers: $pubs}]]
      [= $w [$io:write-file [$nth $argv 3] [$cx:emit [$first [$cx:select $i '//xap']]]]]
  [installed]]
"

// the source: three items in a sqlite file (i-2 and i-3 share an instant),
// and the file's URL sealed behind the credential handle the binding names —
// never on a row (connector.md §3.8.6, I-5).
const xhs_seed = r"[?lib 'cx-platform/secrets' as=secrets]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?let [= $argv [$env:argv]]
      [= $x [$first [$cx:select [$cx:parse [$io:read-file [$nth $argv 2]]] '//xap']]]
      [= $db [$sql-open 'sqlite://./var/items.db']]
      [= $t [$sql-exec $db 'CREATE TABLE IF NOT EXISTS items (id TEXT PRIMARY KEY NOT NULL, label TEXT, updated_at TEXT NOT NULL)']]
      [= $r [$sql-exec $db 'INSERT OR REPLACE INTO items VALUES (?, ?, ?), (?, ?, ?), (?, ?, ?)'
              'i-1' 'anvil' '2026-09-13T09:00:00Z' 'i-2' 'bellows' '2026-09-13T09:30:00Z' 'i-3' 'chisel' '2026-09-13T09:30:00Z']]
      [= $c [$sql-close $db]]
      [= $b [$audit:bind [$journal:open 'mem://sync-lane-seed-audit' 'tenant-north'] {stream: 'cx:audit'}]]
      [= $d [?element 'deployment' [?attr 'name' [$string $x@name]] [?splice [?for [in $r $x/runtime] [yield $r]]]]]
      [= $p [$secrets:put [$secrets:open $d] 'handle:toy/lane/items' 'sqlite://./var/items.db']]
  [seeded items=3]]
"

// the host: booted non-blocking, then held with a `[?sleep]` — the embedding
// program's own blocking point, the boot fiber's safepoint the ticks fire at.
const xhs_host = r"[?lib 'cx-platform/xap' as=xap]
[?lib 'cx-platform/store' as=store]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?let [= $argv [$env:argv]]
      [= $x [$first [$cx:select [$cx:parse [$io:read-file [$nth $argv 2]]] '//xap']]]
      [= $s [$store:open 'file://./var/store']]
      [= $rt [$xap:host $x {url: [$concat 'http://127.0.0.1:' [$nth $argv 3]] store: $s block: false tenant: 'tenant-north'}]]
      [= $w [?sleep 3500ms]]
  $rt]
"

// what the host left on its journal after it exited: the pending sched
// intents, the source's watermark stream, the adapter stream's deltas, and
// the audit records of the sync module.
const xhs_readback = r"[?lib 'cx-platform/journal' as=journal]
[?let [= $j [$journal:open 'file://./var/journal' 'tenant-north']]
      [= $pending [?to-sequence [?for [in $i [$cx:select [$journal:since $j 1 ''] '//sched-intent']]
                                  [where [= [$string $i/status] 'pending']] [yield [$string $i/name]]]]]
      [= $wms [?to-sequence [?for [in $e [$journal:since $j 1 'sync:demo/toy/items/list-items']] [in $w $e//watermark] [yield $w]]]]
      [= $deltas [?to-sequence [?for [in $e [$journal:since $j 1 'toy/items/list-items']] [yield $e]]]]
      [= $audits [?to-sequence [?for [in $e [$journal:since $j 1 'cx:audit']] [in $a $e//audit] [where [= [$string $a@module] 'sync']] [yield $a]]]]
      [= $w0 [?if [$empty $wms] [then [watermark]] [else [$first $wms]]]]
  [readback pending-every=[$count [?to-sequence [?for [in $n $pending] [where [= $n 'sync:demo/toy/items']] [yield $n]]]]
            watermarks=[$count $wms] first-seq=[$string $w0@seq] cursor=[$string $w0@cursor]
            status=[$string $w0@status] tenant=[$string $w0@tenant]
            deltas=[$count $deltas] audits=[$count $audits]]]
"

fn xhs_authored(sync_rows string) string {
	return "[xap name=demo
  [roles [role name=resident rank=1]]
  [features [feature name=toy package='./toy.feature.cxd']]
  [runtime [journal url='file://./var/journal' stream=acts]
           [secrets [provider name=toy kind=sealed path='./var/toy.sealed' key-from='env:CX_SYNC_LANE_KEY']]
           [authz tenant=demo
             [delegation d-toy [tenant demo] [from [principal toy-operator]]
               [to [module 'cx-platform/connector']] [capabilities [secrets:resolve]]
               [over 'handle:toy/lane'] [assurance :t1] [signature s]]]
           [connectors [connector feature=toy
                         [gateway name=items schema=main] [gateway name=plain schema=main]
                         [tenant name=tenant-north
                           [credential gateway=items handle='handle:toy/lane/items']
                           [credential gateway=plain handle='handle:toy/lane/items']]
                         ${sync_rows}]]]]"
}

fn xhs_env(tmp string) string {
	return 'CX_REGISTRY=file://${tmp}/registry CX_SYNC_LANE_KEY=${xhs_key}'
}

fn xhs_exec(cxbin string, tmp string, args string) os.Result {
	return os.execute('cd ${tmp} && ${xhs_env(tmp)} ${cxbin} --allow-all ${args}')
}

// xhs_stage writes the case's directory: the package published into its own
// registry, and one installed deployment per name, its source seeded.
fn xhs_stage(cxbin string, tmp string, name string, rows string) {
	xhc_write(tmp, 'toy.feature.cxd', xhs_toy_spec)
	xhc_write(tmp, 'publish.cx', xhs_publish)
	xhc_write(tmp, 'install.cx', xhs_install)
	xhc_write(tmp, 'seed.cx', xhs_seed)
	xhc_write(tmp, 'host.cx', xhs_host)
	xhc_write(tmp, 'readback.cx', xhs_readback)
	os.mkdir_all(os.join_path(tmp, 'registry')) or { panic(err) }
	os.mkdir_all(os.join_path(tmp, 'var')) or { panic(err) }
	pub_res := xhs_exec(cxbin, tmp, 'publish.cx')
	assert pub_res.exit_code == 0, 'publishing the toy package failed: ${pub_res.output}'
	xhc_write(tmp, '${name}.authored.cxd', xhs_authored(rows))
	ins := xhs_exec(cxbin, tmp, 'install.cx ${name}.authored.cxd ${name}.xap.cxd')
	assert ins.exit_code == 0, 'installing ${name} failed: ${ins.output}'
	sd := xhs_exec(cxbin, tmp, 'seed.cx ${name}.xap.cxd')
	assert sd.exit_code == 0 && sd.output.contains('seeded items=3'), 'seeding the source failed: ${sd.output}'
}

// xhs_bound: how long a host run may take before the case calls it hung. The
// hosts hold 3.5 s; 20 s was hit at load ~800 on the loop's 3c2523d22 tick
// (the host killed mid-run, its buffered stdout lost: "did not return from its
// hold" with an empty log, cx-platform-xap#24). A hang still fails, at 60 s.
const xhs_bound = 60 * time.second

// xhs_run_bounded is xhc_run_bounded run from the case's directory, where its
// relative paths resolve.
fn xhs_run_bounded(cxbin string, tmp string, args string, log string, limit time.Duration) (int, string, bool) {
	mut proc := os.new_process('/bin/sh')
	proc.set_args(['-c', 'cd ${tmp} && exec env ${xhs_env(tmp)} ${cxbin} --allow-all ${args} > ${log} 2>&1'])
	proc.run()
	deadline := time.now().add(limit)
	for proc.is_alive() && time.now() < deadline {
		time.sleep(20 * time.millisecond)
	}
	if proc.is_alive() {
		proc.signal_kill()
		proc.wait()
		proc.close()
		return -1, os.read_file(log) or { '' }, false
	}
	proc.wait()
	code := proc.code
	proc.close()
	return code, os.read_file(log) or { '' }, true
}

fn test_host_arms_a_sync_row_and_each_tick_calls_sync_run() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('sync')
	defer {
		os.rmdir_all(tmp) or {}
	}
	xhs_stage(cxbin, tmp, 'demo', '[sync source=items every=1s]')
	log := os.join_path(tmp, 'host.log')
	code, out, ended := xhs_run_bounded(cxbin, tmp, 'host.cx demo.xap.cxd ${port}', log, xhs_bound)
	assert ended, 'the host did not return from its hold: ${out}'
	assert code == 0, 'the deployment did not boot (exit ${code}): ${out}'
	// the boot report: each armed timer beside the opened connector.
	assert out.contains('cx-xap host: connector toy opened for tenant-north — sync toy/items armed every 1s, timer sync:demo/toy/items armed'), 'the boot report does not name the every= timer beside its connector: ${out}'
	assert !out.contains('refused its run'), 'a tick\'s sync:run refused: ${out}'
	rb := xhs_exec(cxbin, tmp, 'readback.cx')
	assert rb.exit_code == 0, 'reading the host journal back failed: ${rb.output}'
	got := rb.output
	// durable: both timers are pending intents on the host's journal.
	assert !got.contains('pending-every=0 '), 'the every= timer is not a pending intent on the host journal: ${got}'
	// each tick is one real run: the first commits the three creates and the
	// watermark at max(updated_at) less the overlap, in the host's tenant.
	assert got.contains("first-seq='1' cursor='2026-09-13T09:25:00Z' status=complete tenant=tenant-north"), 'the first tick did not commit the source\'s watermark: ${got}\n---\n${out}'
	wms := got.all_after('watermarks=').all_before(' ').int()
	audits := got.all_after('audits=').all_before(']').trim_space().int()
	assert wms >= 2, 'a 1s cadence held for 3.5s committed ${wms} watermark(s) — each tick must be one sync:run: ${got}\n---\n${out}'
	assert audits == wms, 'one audit record per run: ${audits} records for ${wms} runs: ${got}'
	assert got.contains('deltas=3 '), 'the source\'s three items did not land once each on the adapter stream: ${got}'
}

fn test_host_refuses_a_sync_row_naming_a_source_the_feature_does_not_declare() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('sync-undeclared')
	defer {
		os.rmdir_all(tmp) or {}
	}
	xhs_stage(cxbin, tmp, 'bad', '[sync source=orders every=5m]')
	log := os.join_path(tmp, 'host.log')
	code, out, ended := xhs_run_bounded(cxbin, tmp, 'host.cx bad.xap.cxd ${port}', log, xhs_bound)
	assert ended, 'the refused boot did not end: ${out}'
	assert code != 0, 'a [sync] row naming an undeclared source booted: ${out}'
	assert out.contains('CXER4852'), 'the boot refusal is not the binding row code: ${out}'
	assert out.contains('names a source feature toy does not declare') && out.contains('items, plain'), 'the refusal must name the source and the gateways the feature declares: ${out}'
	assert !out.contains('serving tenant'), 'a refused boot bound its listener: ${out}'
}

// sync:open's own boot refusal refuses the host's boot (sync.md §6.2: "every
// boot refusal happens here" — a gateway with no [capture] is CXER6400).
fn test_host_refuses_the_boot_when_sync_open_refuses() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('sync-open')
	defer {
		os.rmdir_all(tmp) or {}
	}
	xhs_stage(cxbin, tmp, 'uncaptured', '[sync source=plain every=5m]')
	log := os.join_path(tmp, 'host.log')
	code, out, ended := xhs_run_bounded(cxbin, tmp, 'host.cx uncaptured.xap.cxd ${port}', log, xhs_bound)
	assert ended, 'the refused boot did not end: ${out}'
	assert code != 0, 'a source sync:open refuses booted: ${out}'
	assert out.contains('CXER6400') && out.contains('declares no [capture]'), 'the boot must answer open\'s own refusal: ${out}'
	assert !out.contains('serving tenant'), 'a refused boot bound its listener: ${out}'
}

// cron= is armed the same way: the boot report names the cron timer beside
// the opened connector, the timer is a pending intent on the host journal,
// and a source whose schedule is not due inside the hold never runs.
fn test_host_arms_a_cron_sync_row_that_does_not_run_before_it_is_due() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('sync-cron')
	defer {
		os.rmdir_all(tmp) or {}
	}
	xhs_stage(cxbin, tmp, 'demo', "[sync source=items cron='0 3 * * *']")
	log := os.join_path(tmp, 'host.log')
	code, out, ended := xhs_run_bounded(cxbin, tmp, 'host.cx demo.xap.cxd ${port}', log, xhs_bound)
	assert ended, 'the host did not return from its hold: ${out}'
	assert code == 0, 'the deployment did not boot (exit ${code}): ${out}'
	assert out.contains("cx-xap host: connector toy opened for tenant-north — sync toy/items armed cron '0 3 * * *', timer sync:demo/toy/items armed"), 'the boot report does not name the cron= timer beside its connector: ${out}'
	rb := xhs_exec(cxbin, tmp, 'readback.cx')
	assert rb.exit_code == 0, 'reading the host journal back failed: ${rb.output}'
	assert !rb.output.contains('pending-every=0 '), 'the cron= timer is not a pending intent on the host journal: ${rb.output}'
	assert rb.output.contains('watermarks=0 ') && rb.output.contains('deltas=0 '), 'a cron source ran before it was due: ${rb.output}'
}

// ── cx-private#1735 item 1 — the host MOUNTS a kind=webhook gateway's route ──
//
// composition.md S-29: "the kit mounts a route on a service the deployment
// bound". A deployment binding a feature whose [source] declares a
// `kind=webhook` gateway (`path='/hooks/orders' method=POST`) boots with that
// route MOUNTED on its own listener, beneath the binding's `mount-prefix=`:
// each push is read by the kit's `door-delivery`, handed to the feature's own
// `apply` as one act `[do 'hook/receive-order' DELIVERY]` (connector.md
// §3.10.10), and answered by `door-answer` — a signed push 200 accepted, a
// forged one 401 (CXER6328), a GET on the mounted route 405. The route is
// authenticated by the gateway's own verification, never by the host's
// session (the sender holds none). Red before: the host knew the route only to
// refuse a colliding flow row, and the push was a 404.

const xhw_spec = "[feature name=hook version=1.0.0
 [summary 'A vendor pushes order events at a route the deployment mounts.']
 [nouns [noun name=delivery [summary 'One pushed order event.'] [field name=id type=text] [field name=kind type=text]]]
 [verbs
  [verb name=receive-order effect=act scope=shared consequence=reversible via=hook
   [summary 'Admit one pushed order event.'] [intent [do :receive-order [delivery]]] [writes delivery]]
  [verb name=list-deliveries effect=observe via=hook
   [summary 'List the deliveries.'] [intent [do :list-deliveries [since]]] [reads delivery]]]
 [source
  [gateway name=hook kind=webhook priority=1 signing=hmac-sha256-header rung=snapshot-diff
    path='/hooks/orders' method=POST signature-header='x-signature' timestamp-header='x-timestamp'
    delivery-id='header:x-delivery-id' replay-window='5m' doc='the inbound route'
    [paginate style=queue max-pages=5 size=10]]]
 [requirements
  [requirement kind=functional as=operator traces=receive-order [want 'to accept signed pushes'] [so 'each is on record']]
  [requirement kind=functional as=operator traces=list-deliveries [want 'to see the pushes'] [so 'they are readable']]]]"

// the package's §1.2 module: apply runs the kit (`op=receive` for the act);
// readout counts nothing it did not land.
const xhw_module = r"[?lib 'cx-platform/connector' as=connector]
[?def apply scope=public impure [effects [read] [write] [net] [clock] [env]] [returns any]
     ($verb::string $intent::element $host::element)
  [$connector:run [$connector:open $host 'hook'] $verb $intent]]
[?def readout scope=public pure [returns element] ($host::element $t::datetime)
  [readout title='Pushes']]
"

const xhw_publish = r"[?lib 'cx-platform/xap' as=xap]
[?lib 'cx-platform/store' as=store]
[?lib 'cx-stdlib/crypto' as=crypto]
[?lib 'cx-stdlib/did' as=did]
[?lib 'cx-stdlib/io' as=io]
[?let [= $s [$store:open 'file://./registry']]
 [= $kp [$crypto:ed25519-keypair]]
 [= $pub [$did:key-create $kp@public]]
 [= $t [$xap:pkg-tree [?element 'entry' [?attr 'path' 'hook.feature.cxd'] [$io:read-file 'hook.feature.cxd']]
                      [?element 'entry' [?attr 'path' 'hook.cx'] [$io:read-file 'hook.cx']]]]
 [= $d [?element 'package' [?attr 'name' 'hook'] [?attr 'version' '1.0.0'] [?attr 'kind' 'feature'] [?element 'publisher' [?attr 'did' $pub]]
          [?element 'exports' [?element 'def' [?attr 'name' 'hook/readout']] [?element 'def' [?attr 'name' 'hook/apply']]]]]
 [= $sl [$xap:pkg-seal $s $t $d]]
 [= $m [$store:put-doc $s [$xap:pkg-sign [$store:get-doc $s $sl@manifest] $kp@private]]]
 [$xap:pkg-publish $s 'hook' '1.0.0' $m]]
"

const xhw_install = r"[?lib 'cx-platform/xap' as=xap]
[?lib 'cx-platform/store' as=store]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?let [= $argv [$env:argv]]
      [= $s [$store:open 'file://./registry']]
      [= $x0 [$first [$cx:select [$cx:parse [$io:read-file [$nth $argv 2]]] '//xap']]]
      [; the test filed hook itself: it accepts the publisher it made (cx-platform-xap#33, DESIGN-33 §2) ]
      [= $pubs {'*': [$xap:pkg-fetch $s 'hook@1.0.0']/publisher@did}]
      [= $i [$xap:pkg-install $x0 $s 'hook@1.0.0' {publishers: $pubs}]]
      [= $w [$io:write-file [$nth $argv 3] [$cx:emit [$first [$cx:select $i '//xap']]]]]
  [installed]]
"

// the verification key, sealed behind the handle the tenant's credential row
// names — never on a row (connector.md §3.10.6, I-5).
const xhw_seed = r"[?lib 'cx-platform/secrets' as=secrets]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?let [= $argv [$env:argv]]
      [= $x [$first [$cx:select [$cx:parse [$io:read-file [$nth $argv 2]]] '//xap']]]
      [= $b [$audit:bind [$journal:open 'mem://webhook-mount-seed-audit' 'tenant-north'] {stream: 'cx:audit'}]]
      [= $d [?element 'deployment' [?attr 'name' [$string $x@name]] [?splice [?for [in $r $x/runtime] [yield $r]]]]]
      [= $p [$secrets:put [$secrets:open $d] 'handle:hook/lane/key' 'whsec-lane']]
  [seeded]]
"

// the host, booted non-blocking, then three requests at its own listener: a
// signed push, a forged one, and a GET on the mounted route.
const xhw_host = r"[?lib 'cx-platform/xap' as=xap]
[?lib 'cx-platform/store' as=store]
[?lib 'cx-stdlib/http-client' as=http]
[?lib 'cx-stdlib/crypto' as=crypto]
[?lib 'cx-stdlib/bytes' as=bytes]
[?lib 'cx-stdlib/json' as=json]
[?lib 'cx-stdlib/io' as=io]
[?lib 'cx-stdlib/env' as=env]
[?def line ($tag $r) [answer tag=$tag status=$r@status body=[$http:body-text $r]]]
[?let [= $argv [$env:argv]]
      [= $x [$first [$cx:select [$cx:parse [$io:read-file [$nth $argv 2]]] '//xap']]]
      [= $base [$concat 'http://127.0.0.1:' [$nth $argv 3]]]
      [= $s [$store:open 'file://./var/store']]
      [= $rt [$xap:host $x {url: $base store: $s block: false tenant: 'tenant-north'}]]
      [= $body [$json:emit {type: 'order.created' order: 'o-1'}]]
      [= $mac [$bytes:to-hex [$crypto:hmac-sha256 [$bytes:from-string-utf8 'whsec-lane'] [$bytes:from-string-utf8 $body]]]]
      [= $url [$concat $base '/in/hooks/orders']]
      [= $ok [$http:post $url $body {headers: {x-delivery-id: 'd-1', x-signature: $mac}}]]
      [= $forged [$http:post $url $body {headers: {x-delivery-id: 'd-2', x-signature: 'deadbeef'}}]]
      [= $get [$http:get $url {}]]
  ([$line 'signed' $ok], [$line 'forged' $forged], [$line 'get' $get])]
"

fn xhw_authored(prefix string) string {
	return "[xap name=wh
  [roles [role name=resident rank=1]]
  [features [feature name=hook package='./hook.feature.cxd']]
  [runtime [journal url='file://./var/journal' stream=acts]
           [secrets [provider name=hook kind=sealed path='./var/hook.sealed' key-from='env:CX_SYNC_LANE_KEY']]
           [authz tenant=wh
             [delegation d-hook [tenant wh] [from [principal hook-operator]]
               [to [module 'cx-platform/connector']] [capabilities [secrets:resolve]]
               [over 'handle:hook/lane'] [assurance :t1] [signature s]]]
           [connectors [connector feature=hook
                         [gateway name=hook service=host ${prefix}]
                         [tenant name=tenant-north [credential gateway=hook handle='handle:hook/lane/key']]]]]]"
}

fn xhw_stage(cxbin string, tmp string, prefix string) {
	xhc_write(tmp, 'hook.feature.cxd', xhw_spec)
	xhc_write(tmp, 'hook.cx', xhw_module)
	xhc_write(tmp, 'publish.cx', xhw_publish)
	xhc_write(tmp, 'install.cx', xhw_install)
	xhc_write(tmp, 'seed.cx', xhw_seed)
	xhc_write(tmp, 'host.cx', xhw_host)
	os.mkdir_all(os.join_path(tmp, 'registry')) or { panic(err) }
	os.mkdir_all(os.join_path(tmp, 'var')) or { panic(err) }
	pub_res := xhs_exec(cxbin, tmp, 'publish.cx')
	assert pub_res.exit_code == 0, 'publishing the hook package failed: ${pub_res.output}'
	xhc_write(tmp, 'wh.authored.cxd', xhw_authored(prefix))
	ins := xhs_exec(cxbin, tmp, 'install.cx wh.authored.cxd wh.xap.cxd')
	assert ins.exit_code == 0, 'installing wh failed: ${ins.output}'
	sd := xhs_exec(cxbin, tmp, 'seed.cx wh.xap.cxd')
	assert sd.exit_code == 0 && sd.output.contains('seeded'), 'sealing the verification key failed: ${sd.output}'
}

fn test_host_mounts_a_kind_webhook_gateways_route() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('webhook-mount')
	defer {
		os.rmdir_all(tmp) or {}
	}
	xhw_stage(cxbin, tmp, "mount-prefix='/in'")
	log := os.join_path(tmp, 'host.log')
	code, out, ended := xhs_run_bounded(cxbin, tmp, 'host.cx wh.xap.cxd ${port}', log, xhs_bound)
	assert ended, 'the host program did not end: ${out}'
	assert code == 0, 'the deployment did not boot or a request failed (exit ${code}): ${out}'
	assert out.contains('cx-xap host: webhook hook/hook mounted at POST /in/hooks/orders'), 'the boot report does not name the mounted route: ${out}'
	assert out.contains("[answer tag=signed status=200 body='{\"delivery\":\"d-1\",\"outcome\":\"accepted\"}']"), 'a signed push was not admitted through the feature\'s apply: ${out}'
	assert out.contains('[answer tag=forged status=401 ') && out.contains('CXER6328'), 'a forged push was not refused 401 CXER6328: ${out}'
	assert out.contains('[answer tag=get status=405 '), 'a GET on the mounted POST route was not refused 405: ${out}'
}

// A mounted route that would collide with a route the host already answers
// refuses the boot — a delivery must never be shadowed or shadow (S-29).
fn test_host_refuses_a_webhook_route_that_collides() {
	cxbin := xhc_cx_binary()
	port := xhc_pick_port()
	tmp := xhc_tmp('webhook-collide')
	defer {
		os.rmdir_all(tmp) or {}
	}
	// '/surface' prefix + '/hooks/orders' is beneath the host's /surface/ route
	xhw_stage(cxbin, tmp, "mount-prefix='/surface'")
	log := os.join_path(tmp, 'host.log')
	code, out, ended := xhs_run_bounded(cxbin, tmp, 'host.cx wh.xap.cxd ${port}', log, xhs_bound)
	assert ended, 'the refused boot did not end: ${out}'
	assert code != 0, 'a webhook route beneath /surface/ booted: ${out}'
	assert out.contains('CXER4852') && out.contains('/surface/hooks/orders'), 'the refusal must be the binding row code naming the route: ${out}'
}
