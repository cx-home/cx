module main

import os
import testenv
import time

// connector_kept_facts_test.v — connector-58-kept-003: K, the kept call facts
// (cx-platform-connector#58, DESIGN design-conn58a 08:54 section 3 C1;
// connector.md §3.1 "What a handle keeps between calls"; JUDGED
// design-connector45k 09:34 (4)). K's every field is the answer today's own
// defs give — c--send-name, c--attempt-key, c--vendor-key, the binding's
// retry / timeout / breaker / limits, c--verb-replay, c--keystore-of — on ONE
// handle carrying a gateway of each of the twelve registered kinds (http, mock,
// db, bus, webhook, imap, stream, ftp, sftp, graphql, soap, smtp). The module
// read gains one public probe (appended to a copy) that builds the expected
// [kept] from those defs, independently of c--kept-of, and compares it with K
// as c--kept answers it the first time (built) and the second (read back from
// the handle's session token). No network is touched: open binds, nothing is
// sent.
//
// CX_CONNECTOR_LIB names the module read (default: this repository's
// stdlib/connector.cx); CONNECTOR_CX the cx binary.

fn kf_cx() string {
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

fn kf_src() string {
	p := os.getenv('CX_CONNECTOR_LIB')
	if p != '' {
		return p
	}
	return os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'stdlib', 'connector.cx'))
}

const kf_probe = r'
[?def zz-kept-check scope=public impure [returns any] ($conn $verb::string)
  [?let [= $f [$session-binding-doc [$c--attr $conn "id"]]]
        [= $v [$c--verb-of-feature $f $verb]]
        [= $g [$c--gateway-for-verb $f $v]]
        [= $b [$c--binding-for $conn [$c--attr $g "name"]]]
        [= $k1 [$c--kept $conn $g $v $b]]
        [= $k2 [$c--kept $conn $g $v $b]]
        [= $gname [$c--attr $g "name"]]
        [= $name [$c--send-name $conn $g]]
        [= $rt [$c--retry-of $b]]
        [= $to [$c--timeout-of $b]]
        [= $cb [$c--breaker-of $b]]
        [= $tl [$c--limits-of $b "tenant"]]
        [= $want [?element "kept"
                   [?attr "id" [$c--attr $conn "id"]]
                   [?attr "gateway" $gname]
                   [?attr "verb" [$c--attr $v "name"]]
                   [?attr "kind" [$c--kind-key [$c--attr $g "kind"]]]
                   [?attr "tenant" [$c--attr $conn "tenant"]]
                   [?attr "feature" [$c--attr $conn "feature"]]
                   [?attr "name" $name]
                   [?attr "rl-key" [$concat $name [$concat "/" [$c--attr $conn "tenant"]]]]
                   [?attr "ledger-key" [$c--attempt-key $name]]
                   [?attr "vendor-key" [$c--vendor-key $conn $gname]]
                   [?attr "httpish" [$c--in-words "http graphql soap" [$c--kind-key [$c--attr $g "kind"]]]]
                   [?element "policy"
                     [?attr "max" [$c--attr-int $rt "max" 1]]
                     [?attr "delay" [$cx:parse [$c--attr $rt "delay"]]]
                     [?attr "backoff" [$str-trim-chars [$c--attr $rt "backoff"] ":"]]
                     [?attr "jitter" [$str-trim-chars [$c--attr $rt "jitter"] ":"]]
                     [?attr "timeout" [$cx:parse [$c--attr $to "per-attempt"]]]
                     [?attr "reset" [$cx:parse [$c--attr $cb "reset"]]]
                     [?attr "minsamples" [$c--attr-int $cb "failures" 10]]
                     [?attr "rlmax" [?if [= [$count [?to-sequence $tl]] 0] [then 1000000] [else [$c--attr-int $tl "max" 1000000]]]]
                     [?attr "replay" [$c--verb-replay $v]]]
                   [?element "limits"
                     [?attr "vendor" [> [$count [?to-sequence [$c--limits-of $b "vendor"]]] 0]]
                     [?attr "tenant" [> [$count [?to-sequence $tl]] 0]]]
                   [$c--keystore-of $conn]]]
        [= $ws [$cx:serialize $want]]
    [?if [and [= [$cx:serialize $k1] $ws] [= [$cx:serialize $k2] $ws]]
      [then [$concat "KCHECK " [$concat [$string $k1@kind] " ok"]]]
      [else [$concat "KCHECK " [$concat [$c--kind-key [$c--attr $g "kind"]] [$concat " DIFF kept=" [$concat [$cx:serialize $k1] [$concat " want=" $ws]]]]]]]]]
'

const kf_program = r"[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib '@LIB@' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?let [= $f [feature name=rows version='1'
              [nouns [noun name=row [field name=id type=text]]]
              [verbs
   [verb name=http-v effect=observe via=g-http [summary 'Read.'] [intent [do :http-v]]]
   [verb name=mock-v effect=observe via=g-mock [summary 'Read.'] [intent [do :mock-v]]]
   [verb name=db-v effect=observe via=g-db statement=list-rows target='main.rows' [summary 'Read.'] [intent [do :db-v]]]
   [verb name=bus-v effect=observe via=g-bus [summary 'Read.'] [intent [do :bus-v]]]
   [verb name=webhook-v effect=observe via=g-webhook [summary 'Read.'] [intent [do :webhook-v]]]
   [verb name=imap-v effect=observe via=g-imap [summary 'Read.'] [intent [do :imap-v]]]
   [verb name=stream-v effect=observe via=g-stream [summary 'Read.'] [intent [do :stream-v]]]
   [verb name=ftp-v effect=observe via=g-ftp [summary 'Read.'] [intent [do :ftp-v]]]
   [verb name=sftp-v effect=observe via=g-sftp [summary 'Read.'] [intent [do :sftp-v]]]
   [verb name=graphql-v effect=observe via=g-graphql [summary 'Read.'] [intent [do :graphql-v]]]
   [verb name=soap-v effect=observe via=g-soap [summary 'Read.'] [intent [do :soap-v]]]
   [verb name=smtp-v effect=observe via=g-smtp [summary 'Read.'] [intent [do :smtp-v]]]]
              [source
   [gateway name=g-http kind=http auth=none rung=snapshot-diff]
   [gateway name=g-mock kind=mock auth=none [paginate style=mock max-pages=3]]
   [gateway name=g-db kind=db backend=sqlite isolation=serializable schema=main [statement name=list-rows op=read sql='SELECT id FROM rows ORDER BY id']]
   [gateway name=g-bus kind=bus auth=none rung=complete-ordered subject='cx.orders.*' group=order-consumers ack=on-process backend=nats [paginate style=sequence max-pages=500 size=256]]
   [gateway name=g-webhook kind=webhook auth=none path='/hooks/crm' delivery-id='header:x-delivery-id' replay-window='5m' [paginate style=queue max-pages=50 size=100]]
   [gateway name=g-imap kind=imap auth=none rung=complete-ordered folders='INBOX' resume=modseq items='envelope,flags,uid,modseq' peek=true]
   [gateway name=g-stream kind=stream auth=none protocol=ws path='/v1/stream' heartbeat='30s' resume='/cursor']
   [gateway name=g-ftp kind=ftp auth=anonymous root='/srv/drop' tls=:explicit]
   [gateway name=g-sftp kind=sftp auth=password known-hosts='drop-known-hosts' root='/srv/drop']
   [gateway name=g-graphql kind=graphql auth=none document='catalog.graphql' schema='catalog.sdl' path='/graphql' [paginate kind=graphql style=connection max-pages=100 path='/products' size=2]]
   [gateway name=g-soap kind=soap auth=none wsdl='orders.wsdl' service=OrderService port=OrderPort path='/OrderService' version='1.1']
   [gateway name=g-smtp kind=smtp envelope-from='ops@example.test' max-rcpt=10 defer-wait='2m' tls=required]]]]
      [= $j [$journal:open 'mem://k/audit' 'tenant-17']]
      [= $sink [$audit:bind $j {stream: 'cx:audit'}]]
      [= $dep [deployment name=rows [runtime
                  [secrets [provider name=os kind=env]]
                  [authz tenant=tenant-17
                    [delegation d-k [tenant tenant-17] [from [principal k-operator]] [to [module 'cx-platform/connector']]
                      [capabilities [secrets:resolve]] [over 'handle:os'] [assurance :t1] [signature s]]]
                  [connectors [connector feature=rows
                      [gateway name=g-http base-url='http://127.0.0.1:9' allow-insecure=true [retry max=2 delay=10ms backoff=exponential jitter=none]]
                      [gateway name=g-sftp host='127.0.0.1']
                      [tenant name=tenant-17
                        [credential gateway=g-sftp handle='handle:os/home']
]]]]]]
      [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
      [= $c [$connector:open $host 'rows' {tenant: 'tenant-17'}]]
  [?do
       [$env:write-line [$connector:zz-kept-check $c 'http-v']]
       [$env:write-line [$connector:zz-kept-check $c 'mock-v']]
       [$env:write-line [$connector:zz-kept-check $c 'db-v']]
       [$env:write-line [$connector:zz-kept-check $c 'bus-v']]
       [$env:write-line [$connector:zz-kept-check $c 'webhook-v']]
       [$env:write-line [$connector:zz-kept-check $c 'imap-v']]
       [$env:write-line [$connector:zz-kept-check $c 'stream-v']]
       [$env:write-line [$connector:zz-kept-check $c 'ftp-v']]
       [$env:write-line [$connector:zz-kept-check $c 'sftp-v']]
       [$env:write-line [$connector:zz-kept-check $c 'graphql-v']]
       [$env:write-line [$connector:zz-kept-check $c 'soap-v']]
       [$env:write-line [$connector:zz-kept-check $c 'smtp-v']]]]
"

const kf_kinds = ['http', 'mock', 'db', 'bus', 'webhook', 'imap', 'stream', 'ftp', 'sftp', 'graphql',
	'soap', 'smtp']

fn kf_run(lib_src string, tag string) string {
	dir := os.join_path(os.temp_dir(), 'cx-kf-${tag}-${os.getpid()}-${time.now().unix_milli()}')
	os.mkdir_all(dir) or { panic('kept-facts ${tag}: cannot create ${dir}: ${err}') }
	defer {
		os.rmdir_all(dir) or {}
	}
	lib := os.join_path(dir, 'connector.cx')
	os.write_file(lib, lib_src + kf_probe) or { panic(err) }
	prog := os.join_path(dir, 'kept.cx')
	os.write_file(prog, kf_program.replace('@LIB@', lib)) or { panic(err) }
	r := os.execute('${kf_cx()} --allow-read --allow-write --allow-clock --allow-env --allow-net=127.0.0.1:9 ${prog} 2>&1')
	return r.output
}

fn test_kept_facts_equal_todays_defs_for_every_registered_kind() {
	if !os.exists(kf_cx()) {
		eprintln('skip: no cx binary at ${kf_cx()}')
		return
	}
	src := os.read_file(kf_src()) or { panic('kept-facts: cannot read ${kf_src()}: ${err}') }
	out := kf_run(src, 'k')
	for k in kf_kinds {
		assert out.contains('KCHECK ${k} ok\n'), 'connector-58-kept-003: K of the kind=${k} gateway equals today\'s defs\' answers, built and read back: ${out}'
	}
}

// The probe is not vacuous: a K whose breaker min-samples is not the
// binding's reads DIFF.
fn test_a_kept_field_that_differs_reads_diff() {
	if !os.exists(kf_cx()) {
		eprintln('skip: no cx binary at ${kf_cx()}')
		return
	}
	src := os.read_file(kf_src()) or { panic(err) }
	needle := '[?attr "minsamples" [\$map-get \$sp "minsamples"]]'
	assert src.count(needle) == 1, 'kept-facts mutant: c--kept-of reads minsamples from the send plan'
	out := kf_run(src.replace(needle, '[?attr "minsamples" 11]'), 'm')
	assert out.contains('KCHECK http DIFF'), 'kept-facts mutant: a K field that is not today\'s def\'s answer reads DIFF: ${out}'
}
