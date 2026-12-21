module main

import code
import encoding.hex
import net
import os
import testenv
import time

// sync_placed_test.v — A SYNC WHOSE HOST STORE IS A PLACED STORE
// (sync.md §2.4, §3.1 step 2; distributed_store.md §5.5).
//
//   #78  over a placed store the first capture commits a watermark naming a
//        snapshot index it put with store:put-doc, and every later run is
//        refused CXER6403 'the store does not hold it' — the store DOES hold
//        it; a placed store answers store:get-doc CXER5012 (not served over
//        groups yet), and sync.cx read ANY err of that read as "absent"
//        (https://github.com/cx-home/cx-platform-connector/issues/78).
//
// The bar (the issue's Close): the capture, run twice in one process and
// once more in a NEW process, over a placed store at each voter's URL (the
// group's leader and voters that are not) either equals the file://
// transcript, or is refused with CXER5012 named — at open or before run one
// commits — and NEVER answers CXER6403 after a committed watermark.
//
// THE CLUSTER is the fabric suite's (fabric_placement_test.v fpl_up_as):
// three `cx store-serve` daemons voting in the placement group and in
// groups g1 / g2 over a two-slot map, tenant t. The source is a kind=http
// polling-diff capture (kind=instant, since-param=, overlap=5m) over a
// python3 vendor mock serving six records — the defect is the store's index
// read, whatever the source. The file:// arm is the control transcript.
//
// CX_SYNC_LIB, when set, is the path of a sync.cx the programs import, and
// CONNECTOR_CX the cx the programs and the daemons run under. Both unset in
// every lane. Skipped (named) without python3 / curl.

fn spl_cx() string {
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

fn spl_sync_lib() string {
	p := os.getenv('CX_SYNC_LIB')
	if p != '' {
		return p
	}
	return 'cx-platform/sync'
}

fn spl_tools() bool {
	return os.execute('which python3').exit_code == 0 && os.execute('which curl').exit_code == 0
}

const spl_store_seeds = ['9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
	'4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
	'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7']
const spl_mount_seed = '1111111111111111111111111111111111111111111111111111111111111111'

fn spl_did(seed string) string {
	return code.did_key_from_seed(hex.decode(seed) or { panic(err) }) or { panic(err) }
}

fn spl_ports(mut taken []int) int {
	for _ in 0 .. 64 {
		mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { continue }
		a := l.addr() or {
			l.close() or {}
			continue
		}
		base := int(a.port() or { 0 })
		l.close() or {}
		if base <= 0 || base + 2 > 65535 || taken.any((it - base) < 2 && (base - it) < 2) {
			continue
		}
		mut m := net.listen_tcp(.ip, '127.0.0.1:${base + 1}') or { continue }
		m.close() or {}
		taken << base
		return base
	}
	panic('no two free consecutive ports')
}

struct SplCluster {
mut:
	root   string
	pids   []int
	xports []int
	vurls  string
	mdid   string
}

fn (mut c SplCluster) down() {
	for p in c.pids {
		os.execute('kill -9 ${p} 2>/dev/null')
	}
}

// spl_up: three store daemons (placement, g1, g2 over a two-slot map, tenant t)
fn spl_up(root string) SplCluster {
	mut pids := []int{}
	mut taken := []int{}
	sdids := spl_store_seeds.map(spl_did(it))
	for i, s in spl_store_seeds {
		os.setenv('CX_SPL_STORE_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_SPL_MOUNT_SEED', spl_mount_seed, true)
	mdid := spl_did(spl_mount_seed)
	mut hports := []int{}
	mut xports := []int{}
	for _ in 0 .. 3 {
		b := spl_ports(mut taken)
		hports << b
		xports << b + 1
	}
	mut voters := ''
	for i in 0 .. 3 {
		voters += ' [voter id=${i + 1} url="xsp://127.0.0.1:${xports[i]}" did="${sdids[i]}"]'
	}
	vurls := xports.map('xsp://127.0.0.1:${it}').join(' ')
	for i in 0 .. 3 {
		dir := os.join_path(root, 's${i + 1}')
		os.mkdir_all(dir) or { panic(err) }
		cfg := '[cxstore-service
  [bind addr="127.0.0.1:${hports[i]}"]
  [stores [store name="m" url="file://${dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xports[i]}"
    [identity did="${sdids[i]}" seed-env="CX_SPL_STORE_SEED_${i + 1}"]
    [group name="placement" node=${i + 1} mount="m" tenant="system" dir="${dir}/group"${voters}]
    [group name="g1" node=${i + 1} mount="m" tenant="t" dir="${dir}/group"${voters}]
    [group name="g2" node=${i + 1} mount="m" tenant="t" dir="${dir}/group"${voters}]]]'
		os.write_file(os.join_path(dir, 'serve.cx'), cfg) or { panic(err) }
		r := os.execute('${spl_cx()} store-serve --config ${dir}/serve.cx --allow-all >>${dir}/serve.log 2>&1 & echo \$!')
		pids << r.output.trim_space().int()
	}
	mut c := SplCluster{
		root:   root
		pids:   pids
		xports: xports
		vurls:  vurls
		mdid:   mdid
	}
	for g in ['placement', 'g1', 'g2'] {
		mut led := false
		for _ in 0 .. 200 {
			for i in 0 .. 3 {
				if (os.read_file(os.join_path(root, 's${i + 1}', 'serve.log')) or { '' }).contains('leads group ${g} in term ') {
					led = true
				}
			}
			if led {
				break
			}
			time.sleep(50 * time.millisecond)
		}
		if !led {
			c.down()
		}
		assert led, 'no voter leads group ${g}: ${os.read_file(os.join_path(root, 's1', 'serve.log')) or { '' }}'
	}
	sopts := 'group-voters: "${vurls}" xsp-did: "${mdid}" xsp-seed-env: "CX_SPL_MOUNT_SEED"'
	p := os.join_path(root, 'setup.cx')
	os.write_file(p, "[?lib 'cx-platform/journal']\n" +
		'[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${xports[0]}/m" "system" {group: "placement" ${sopts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${vurls}"] [group name="g2" voters="${vurls}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n') or {
		panic(err)
	}
	setup := os.execute('${spl_cx()} --allow-all ${p}').output
	if !setup.contains('[entry') {
		c.down()
	}
	assert setup.contains('[entry'), 'the slot map was not written: ${setup}'
	time.sleep(500 * time.millisecond)
	return c
}

const spl_mock = r'
import sys, json, threading
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
from urllib.parse import urlparse, parse_qs
PORTFILE = sys.argv[1]; N = 6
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
        if u.path == "/quit":
            self.out(200, "{}")
            threading.Thread(target=self.server.shutdown).start()
            return
        if u.path == "/records":
            page = int(q.get("page", ["1"])[0]); per = int(q.get("per-page", ["100"])[0])
            lo = (page - 1) * per
            items = [{"id": "r-%02d" % i, "name": "record %d" % i, "updated_at": "2026-09-13T09:00:%02dZ" % i}
                     for i in range(lo, min(lo + per, N))]
            return self.out(200, json.dumps({"items": items}))
        return self.out(404, "{\"error\":\"not found\"}")
srv = ThreadingHTTPServer(("127.0.0.1", 0), H)
srv.daemon_threads = True
open(PORTFILE + ".tmp", "w").write(str(srv.server_address[1]))
import os
os.rename(PORTFILE + ".tmp", PORTFILE)
srv.serve_forever()
'

// argv: store-url, the voters' URLs ('-' = not placed), the mount DID, feature
// name, mode (run2 = two runs in one process | run = one run), mock base URL.
const spl_driver = r"
[?lib '@SYNC@' as=sync]
[?lib 'cx-platform/store']
[?lib 'cx-platform/journal']
[?lib 'cx-platform/audit']
[?lib 'cx-stdlib/env']
[?def run-line ($r)
  [?match $r
    [case [err] [$concat 'RUN err code=' [$string $r@code]]]
    [else [$concat 'RUN status=' [$concat [$string $r@status]
            [$concat ' create=' [$concat [$string [$first [?for [in $k $r/counts] [yield $k]]]@create]
              [$concat ' change=' [$string [$first [?for [in $k $r/counts] [yield $k]]]@change]]]]]]]]]
[?let [= $argv [$env:argv]]
      [= $url [$nth $argv 2]]
      [= $vurls [$nth $argv 3]]
      [= $mdid [$nth $argv 4]]
      [= $fname [$nth $argv 5]]
      [= $mode [$nth $argv 6]]
      [= $base [$nth $argv 7]]
      [= $f [feature name=$fname version='1'
              [nouns [noun name=record [field name=id type=text] [field name=name type=text] [field name=updated_at type=text]]]
              [verbs [verb name=list-records effect=observe via=api path='/records'
                       [summary 'Read the records, a page at a time.']
                       [intent [do :list-records [since]]] [reads record]
                       [paginate style=page max-pages=10 param=page start=1 size-param=per-page size=100]]]
              [source [gateway name=api kind=http auth=none rung=snapshot-diff doc='records'
                        [capture mode=polling-diff kind=instant key='/id' version='/updated_at' since-param=since overlap=5m]]]]]
      [= $dep [deployment name=$fname
                [runtime
                  [connectors
                    [connector feature=$fname
                      [gateway name=api base-url=$base allow-insecure=true [retry max=1 delay=10ms backoff=constant jitter=none]]
                      [tenant name=t]]]]]]
      [= $s [?if [= $vurls '-'] [then [$store:open $url]]
               [else [$store:open-opts $url {placement: 'true', tenant: 't', group-voters: $vurls, xsp-did: $mdid, xsp-seed-env: 'CX_SPL_MOUNT_SEED'}]]]]
      [= $stream [$concat $fname '/records']]
      [= $writer [$concat 'service:' [$concat $fname '-sync']]]
      [= $decl [adapter-stream stream=$stream rung=':snapshot-diff' writer=$writer]]
      [= $j [?if [= $vurls '-'] [then [$journal:attach $s 't' {declare: $decl}]]
               [else [$journal:open $url 't' {placement: 'true', group-voters: $vurls, group-read: 'linearizable', xsp-did: $mdid, xsp-seed-env: 'CX_SPL_MOUNT_SEED', declare: $decl}]]]]
      [= $u [$audit:unbind]]
      [= $b [$audit:bind $j {tenant: 't'}]]
      [= $h [?element 'host' [?attr 'tenant' 't'] [features $f] $dep $j $s]]
      [= $sy [$sync:open $h [$concat $fname '/api'] {stream: $stream}]]
  [?if [?match $sy [case [err] true] [else false]]
    [then [$env:write-line [$concat 'OPEN err code=' [$string $sy@code]]]]
    [else [?let [= $r1 [$sync:run $sy]]
                [= $l1 [$env:write-line [?match $r1 [case [err] [$concat 'RUN err code=' [$string $r1@code]]] [else [$run-line $r1]]]]]
                [= $r2 [?if [= $mode 'run2'] [then [$sync:run $sy]] [else ()]]]
                [= $l2 [?if [= $mode 'run2'] [then [$env:write-line [?match $r2 [case [err] [$concat 'RUN err code=' [$string $r2@code]]] [else [$run-line $r2]]]]] [else ()]]]
                [= $st [$sync:status $sy]]
                [= $l3 [$env:write-line [$concat 'STATUS cursor=' [$string $st@cursor]]]]
            [$sync:close $sy]]]]]
"

// spl_capture runs the transcript: two runs in one process, then one run in a
// new process; answers the output lines, joined.
fn spl_capture(driver string, url string, vurls string, mdid string, fname string, base string) string {
	cmd := '${spl_cx()} --allow-read --allow-write --allow-env --allow-random --allow-subprocess --allow-clock --allow-net=127.0.0.1 ${driver} "${url}" "${vurls}" "${mdid}" ${fname}'
	one := os.execute('${cmd} run2 ${base} 2>&1').output
	two := os.execute('${cmd} run ${base} 2>&1').output
	return 'P1:\n${one}\nP2:\n${two}'
}

fn spl_runs(out string) []string {
	return out.split_into_lines().filter(it.starts_with('RUN ') || it.starts_with('OPEN '))
}

fn test_78_a_sync_over_a_placed_store_never_answers_cxer6403_after_a_committed_watermark() {
	if !spl_tools() || !os.exists(spl_cx()) {
		eprintln('SKIP: python3, curl or the cx binary not available')
		return
	}
	root := os.join_path(os.temp_dir(), 'cx-sync-placed-${os.getpid()}-${time.now().unix_nano()}')
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	mock := os.join_path(root, 'mock.py')
	portfile := os.join_path(root, 'port')
	driver := os.join_path(root, 'placed.cx')
	os.write_file(mock, spl_mock) or { panic(err) }
	os.write_file(driver, spl_driver.replace('@SYNC@', spl_sync_lib())) or { panic(err) }
	res := os.execute('python3 -I ${mock} ${portfile} >${root}/mock.out 2>&1 </dev/null & echo \$!')
	assert res.exit_code == 0, 'mock spawn failed: ${res.output}'
	mpid := res.output.trim_space().int()
	defer {
		os.execute('kill -9 ${mpid} 2>/dev/null')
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
	assert port != '', 'mock never bound:\n${os.read_file('${root}/mock.out') or { '' }}'
	base := 'http://127.0.0.1:${port}'

	// THE CONTROL: file:// — r-1 creates six, r-2 (same process) and r-3 (a new
	// process) complete with nothing new.
	fdir := os.join_path(root, 'file')
	os.mkdir_all(fdir) or { panic(err) }
	ctl := spl_capture(driver, 'file://${fdir}/store', '-', '-', 'vendorf', base)
	want := ['RUN status=complete create=6 change=0', 'RUN status=complete create=0 change=0',
		'RUN status=complete create=0 change=0']
	assert spl_runs(ctl) == want, 'the file:// control transcript: ${ctl}'

	// THE PLACED STORE, through each voter's URL (one leads the groups, two do not).
	mut c := spl_up(os.join_path(root, 'cluster'))
	defer {
		c.down()
	}
	for i, xp in c.xports {
		out := spl_capture(driver, 'cx-store+xsp://127.0.0.1:${xp}/m', c.vurls, c.mdid, 'vendor${i + 1}',
			base)
		runs := spl_runs(out)
		assert !out.contains('CXER6403'), 'cx-platform-connector#78: a sync over a placed store (voter ${i + 1}\'s URL) answered CXER6403 "the store does not hold it" — the store does; its get-doc refusal is never renamed an invalid watermark (sync.md §2.4): ${out}'
		if runs == want {
			continue
		}
		// The other admitted answer: refused BY NAME (CXER5012) at open or at run
		// one, before any watermark is committed.
		assert runs.len > 0 && runs[0].contains('CXER5012'), 'cx-platform-connector#78: over a placed store (voter ${i + 1}) the capture neither equals the file:// transcript ${want} nor is refused CXER5012 at open / run one: ${out}'
		assert out.contains('STATUS cursor=\n') || !out.contains('STATUS cursor=2'), 'cx-platform-connector#78: a refused capture commits no watermark (voter ${i + 1}): ${out}'
		assert !runs.any(it.contains('status=complete') || it.contains('status=:complete')), 'cx-platform-connector#78: a store that cannot serve the index read is refused BEFORE a run commits, never after (voter ${i + 1}): ${out}'
	}
}
