module main

import code
import crypto.sha256
import encoding.hex
import net
import os
import sync
import testenv
import time

// fabric.md §10.1 (DRAFT, cx-platform-fabric#5): partitioned sequencers on the
// store's replication groups. Three `cx store-serve` daemons vote in the
// placement group and in groups g1 and g2 (a two-slot map); two `cx
// fabric-serve` nodes mount tenant t with placement=true. Observers attach to
// both nodes first; then one client publishes ten events through node 1 and
// another ten through node 2, at the same time. Each observer receives all
// twenty, seq 1..20 with no gap or repeat, and both receive the same event at
// every seq: one order for the stream, decided by its group's leaseholder,
// delivered on a node that did not take half of the publishes (its follower's
// waiting read, journal.md §3.3).

const fpl_store_seeds = ['9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
	'4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
	'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7']
const fpl_mount_seed = '1111111111111111111111111111111111111111111111111111111111111111' // the mounts' client identity at the store
const fpl_host_seed = '3333333333333333333333333333333333333333333333333333333333333333' // both fabric nodes
const fpl_client_seed = '5555555555555555555555555555555555555555555555555555555555555555'

fn fpl_did(seed string) string {
	return code.did_key_from_seed(hex.decode(seed) or { panic(err) }) or { panic(err) }
}

// fpl_boot_attempts: boots of one fabric node before a lost bind is a red
const fpl_boot_attempts = 4

// fpl_ports: two consecutive free ports (an ephemeral base the OS hands out),
// never one handed out before in this process
fn fpl_ports(mut taken []int) int {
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

fn fpl_wait_log(path string, needle string, secs int) bool {
	for _ in 0 .. secs * 20 {
		if (os.read_file(path) or { '' }).contains(needle) {
			return true
		}
		time.sleep(50 * time.millisecond)
	}
	return false
}

fn fpl_run(root string, name string, prog string, allow string) string {
	p := os.join_path(root, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	return os.execute('${testenv.cx_bin()} ${allow} ${p}').output
}

fn fpl_bg(root string, name string, prog string, allow string) int {
	p := os.join_path(root, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	r := os.execute('${testenv.cx_bin()} ${allow} ${p} >${root}/${name}.log 2>&1 & echo \$!')
	return r.output.trim_space().int()
}

fn fpl_wait_pid(pid int, secs int) {
	for _ in 0 .. secs * 10 {
		if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
			return
		}
		time.sleep(100 * time.millisecond)
	}
}

// fpl_got: the "GOT <seq> <topic>" lines of an observer's log, by seq
fn fpl_got(cl FplCluster, log string) map[int]string {
	mut got := map[int]string{}
	for l in log.split_into_lines() {
		if l.starts_with('GOT ') && l.contains('ev.n') {
			q := l.all_after('GOT ').all_before(' ').int()
			rest := l.all_after('ev.n')
			mut k := 0
			for k < rest.len && (rest[k].is_alnum()) {
				k++
			}
			if q in got {
				cl.fail('seq ${q} delivered twice: ${log}')
			}
			got[q] = 'n' + rest[..k]
		}
	}
	return got
}

struct FplCluster {
mut:
	root   string
	pids   []int // three store daemons, then the fabric nodes
	fports []int
	libs   string
	cdid   string
	hdid   string
	xports []int // the three store daemons' XSP ports
	vurls  string
	mdid   string
}

fn (c FplCluster) open(n int) string {
	return '[\$fabric:open "xsp://127.0.0.1:${c.fports[n - 1]}" {tenant: "t", did: "${c.cdid}", seed: [\$bytes:from-hex "${fpl_client_seed}"], responder: "${c.hdid}"}]'
}

fn (c FplCluster) down() {
	fpl_kill(c.pids, c.root)
}

// fpl_kill: the daemons `pids` killed and, unless CX_FPL_KEEP is set, `root`
// removed
fn fpl_kill(pids []int, root string) {
	for p in pids {
		os.execute('kill -9 ${p} 2>/dev/null')
	}
	if os.getenv('CX_FPL_KEEP') == '' {
		os.rmdir_all(root) or {}
	}
}

// (c FplCluster) fail: the case fails with `msg` after the cluster is down —
// an assert in a helper ends the case without its caller's deferred down()
// (cx-platform-fabric#27: a red 200-drains run left its six daemons up)
fn (c FplCluster) fail(msg string) {
	c.down()
	assert false, msg
}

// fpl_up: three store daemons (placement, g1, g2 over a two-slot map) and two
// fabric nodes mounting tenant t with placement=true
fn fpl_up(tag string) FplCluster {
	return fpl_up_as(tag, 2, false)
}

// the three regions of fpl_up_as(.., regions = true): store daemon i and
// fabric node i run in region fpl_regions[i - 1]
const fpl_regions = ['us', 'eu', 'ap']

// fpl_up_as: the cluster of fpl_up with `nodes` fabric nodes (1 to 3; node n
// mounts through store daemon n) and, with `regions`, every voter in a zone
// and a region of its own and every group under survive=region
// (distributed_store.md §5.2 Zones and regions): the voters outside any one
// region are a majority
fn fpl_up_as(tag string, nodes int, regions bool) FplCluster {
	root := os.join_path(os.temp_dir(), 'cx_fpl_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut pids := []int{}
	mut taken := []int{}
	sdids := fpl_store_seeds.map(fpl_did(it))
	for i, s in fpl_store_seeds {
		os.setenv('CX_FPL_STORE_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_FPL_MOUNT_SEED', fpl_mount_seed, true)
	os.setenv('CX_FPL_HOST_SEED', fpl_host_seed, true)
	mdid := fpl_did(fpl_mount_seed)
	hdid := fpl_did(fpl_host_seed)
	cdid := fpl_did(fpl_client_seed)
	mut hports := []int{}
	mut xports := []int{}
	for _ in 0 .. 3 {
		b := fpl_ports(mut taken)
		hports << b
		xports << b + 1
	}
	mut voters := if regions { ' survive="region"' } else { '' }
	for i in 0 .. 3 {
		place := if regions { ' zone="${fpl_regions[i]}-1" region="${fpl_regions[i]}"' } else { '' }
		voters += ' [voter id=${i + 1} url="xsp://127.0.0.1:${xports[i]}" did="${sdids[i]}"${place}]'
	}
	vurls := xports.map('xsp://127.0.0.1:${it}').join(' ')
	// three store daemons: placement (tenant system), g1 and g2 (tenant t)
	for i in 0 .. 3 {
		dir := os.join_path(root, 's${i + 1}')
		os.mkdir_all(dir) or { panic(err) }
		cfg := '[cxstore-service
  [bind addr="127.0.0.1:${hports[i]}"]
  [stores [store name="m" url="file://${dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${xports[i]}"
    [identity did="${sdids[i]}" seed-env="CX_FPL_STORE_SEED_${i + 1}"]
    [group name="placement" node=${i + 1} mount="m" tenant="system" dir="${dir}/group"${voters}]
    [group name="g1" node=${i + 1} mount="m" tenant="t" dir="${dir}/group"${voters}]
    [group name="g2" node=${i + 1} mount="m" tenant="t" dir="${dir}/group"${voters}]]]'
		os.write_file(os.join_path(dir, 'serve.cx'), cfg) or { panic(err) }
		r := os.execute('${testenv.cx_bin()} store-serve --config ${dir}/serve.cx --allow-all >>${dir}/serve.log 2>&1 & echo \$!')
		pids << r.output.trim_space().int()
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
			msg := 'no voter leads group ${g}: ${os.read_file(os.join_path(root, 's1', 'serve.log')) or { '' }}'
			fpl_kill(pids, root)
			assert false, msg
		}
	}
	sopts := 'group-voters: "${vurls}" xsp-did: "${mdid}" xsp-seed-env: "CX_FPL_MOUNT_SEED"'
	setup := fpl_run(root, 'setup', "[?lib 'cx-platform/journal']\n" +
		'[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${xports[0]}/m" "system" {group: "placement" ${sopts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${vurls}"] [group name="g2" voters="${vurls}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n',
		'--allow-all')
	if !setup.contains('[entry') {
		fpl_kill(pids, root)
		assert false, setup
	}
	time.sleep(500 * time.millisecond)
	// the fabric nodes, each mounting tenant t over the groups through the
	// store daemon of its number (its region's, with regions)
	mut fports := []int{}
	for n in 1 .. nodes + 1 {
		dir := os.join_path(root, 'f${n}')
		os.mkdir_all(dir) or { panic(err) }
		// the pick closes its listener before the daemon binds, so another
		// process (a store daemon's dial takes an ephemeral port) can take the
		// port in between: a node that lost its bind (it exits at once) boots
		// again on fresh ports (the fb_serve rule of fabric_umbrella_test.v,
		// cx-platform-fabric#6)
		mut fp := 0
		mut up := false
		mut dlog := ''
		mut pid := 0
		for _ in 0 .. fpl_boot_attempts {
			fp = fpl_ports(mut taken)
			cfg := '[fabric-service
  [bind addr="127.0.0.1:${fp}"]
  [health addr="127.0.0.1:${fp + 1}"]
  [identity did="${hdid}" seed-env="CX_FPL_HOST_SEED"]
  [policy mode="mutual"]
  [limits pending-window=64 liveness-ms=30000]
  [fabrics [fabric name="main" store="cx-store+xsp://127.0.0.1:${xports[n - 1]}/m" tenant="t" placement=true voters="${vurls}" xsp-did="${mdid}" xsp-seed-env="CX_FPL_MOUNT_SEED"]]
  [principals [principal did="${cdid}" [grant action="publish" scope="*"] [grant action="observe" scope="*"] [grant action="consume" scope="*"]]]]'
			os.write_file(os.join_path(dir, 'fabric.service.cx'), cfg) or { panic(err) }
			r := os.execute('${testenv.cx_bin()} fabric-serve --config ${dir}/fabric.service.cx --allow-all >${dir}/daemon.log 2>&1 & echo \$!')
			pid = r.output.trim_space().int()
			for _ in 0 .. 100 {
				h := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${fp + 1}/ready')
				if h.output.trim_space() == '200' {
					up = true
					break
				}
				dlog = os.read_file(os.join_path(dir, 'daemon.log')) or { '' }
				if dlog.contains('E_NET_ADDR_IN_USE') {
					break
				}
				time.sleep(100 * time.millisecond)
			}
			if up || !dlog.contains('E_NET_ADDR_IN_USE') {
				break
			}
			eprintln('FPL24 fabric node ${n} lost its bind on ${fp}/${fp + 1}; booting on fresh ports')
		}
		if !up {
			msg := 'fabric node ${n} did not come up: ${os.read_file(os.join_path(dir, 'daemon.log')) or { '' }}'
			pids << pid
			fpl_kill(pids, root)
			assert false, msg
		}
		pids << pid
		fports << fp
	}
	return FplCluster{
		root:   root
		pids:   pids
		fports: fports
		libs:   "[?lib 'cx-platform/fabric' as=fabric]\n[?lib 'cx-stdlib/bytes' as=bytes]\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/env' as=env]\n"
		cdid:   cdid
		hdid:   hdid
		xports: xports
		vurls:  vurls
		mdid:   mdid
	}
}

// (c FplCluster) tenure_log: the tenure stream of (stream, group) read
// linearizably through its group, one line per entry: "T <entry>"
fn (c FplCluster) tenure_log(stream string, group string) string {
	ts := 'fabric:tenure:${stream.len}:${stream}:${group}'
	return fpl_run(c.root, 'tenure-read', "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/env' as=env]\n" +
		'[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${c.xports[0]}/m" "t" {placement: "true" group-voters: "${c.vurls}" group-read: "linearizable" xsp-did: "${c.mdid}" xsp-seed-env: "CX_FPL_MOUNT_SEED"}]]\n' +
		'  [?for [in \$e [\$journal:since \$j 1 "${ts}"]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "T seq=" [\$string \$e@seq] " take-node=" [\$string \$e/event/tenure/@node] " take-offset=" [\$string \$e/event/tenure/@offset] " release-node=" [\$string \$e/event/tenure-release/@node] " release-offset=" [\$string \$e/event/tenure-release/@offset] " take-max-deliveries=" [\$string \$e/event/tenure/@max-deliveries] " take-dlq=" [\$string \$e/event/tenure/@dlq] " take-d-seq=" [\$string \$e/event/tenure/@d-seq] " take-d-attempts=" [\$string \$e/event/tenure/@d-attempts] " release-max-deliveries=" [\$string \$e/event/tenure-release/@max-deliveries] " release-dlq=" [\$string \$e/event/tenure-release/@dlq] " release-d-seq=" [\$string \$e/event/tenure-release/@d-seq] " release-d-attempts=" [\$string \$e/event/tenure-release/@d-attempts] " ."]]]]]\n',
		'--allow-all')
}

// fpl_group_of: the group a stream of tenant t is placed on over the
// two-slot map (distributed_store.md §5.4: the slot is the low bit of the
// first eight bytes of sha256(tenant 0x00 stream))
fn fpl_group_of(stream string) string {
	mut data := 't'.bytes()
	data << u8(0)
	data << stream.bytes()
	return if sha256.sum(data)[7] & 1 == 0 { 'g1' } else { 'g2' }
}

// (c FplCluster) leader_of: the index (0..2) of the store daemon whose log
// last says it leads group g
fn (c FplCluster) leader_of(g string) int {
	mut best := -1
	mut term := -1
	for i in 0 .. 3 {
		log := os.read_file(os.join_path(c.root, 's${i + 1}', 'serve.log')) or { '' }
		for l in log.split_into_lines() {
			if l.contains('leads group ${g} in term ') {
				t := l.all_after('leads group ${g} in term ').int()
				if t > term {
					term = t
					best = i
				}
			}
		}
	}
	return best
}
fn test_two_placement_nodes_deliver_one_order_of_publishes_through_both() {
	mut cl := fpl_up('order')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	// observers first: live on both nodes before anything is published
	mut obs := []int{}
	for n in 1 .. 3 {
		mut recv := ''
		for k in 0 .. 8 {
			recv += '      [= \$b${k} [?receive from=\$s max=50 deadline=2000]]\n' +
				'      [= \$o${k} [?for [in \$e \$b${k}] [yield [\$io:write-line [\$env:stdout] [\$concat "GOT " [\$string \$e@seq] " ev." [\$string \$e/event/do/@tag]]]]]]\n'
		}
		obs << fpl_bg(root, 'obs${n}', libs + '[?let [= \$f ${cl.open(n)}]\n' +
			'      [= \$s [\$fabric:observe \$f "orders" :ev.* {from: 1}]]\n' +
			'      [= \$m [\$io:append-file "${root}/obs${n}.started" "1"]]\n' + recv +
			'  "done"]\n', '--allow-all')
	}
	for n in 1 .. 3 {
		assert fpl_wait_log('${root}/obs${n}.started', '1', 20), os.read_file('${root}/obs${n}.log') or { '' }
	}
	// ten publishes through each node, at the same time
	mut pubs := []int{}
	for n in 1 .. 3 {
		mut body := ''
		for i in 1 .. 11 {
			body += '      [= \$r${i} [\$fabric:publish \$f "orders" [do tag="n${n}e${i}" :ev.t] {}]]\n' +
				'      [= \$w${i} [\$io:write-line [\$env:stdout] [\$concat "PUB " [\$string \$r${i}@seq]]]]\n'
		}
		pubs << fpl_bg(root, 'pub${n}', libs + '[?let [= \$f ${cl.open(n)}]\n' + body + '  "done"]\n', '--allow-all')
	}
	for p in pubs {
		fpl_wait_pid(p, 30)
	}
	for n in 1 .. 3 {
		pl := os.read_file('${root}/pub${n}.log') or { '' }
		assert pl.count('PUB ') == 10, 'node ${n} took ten publishes: ${pl}'
	}
	for p in obs {
		fpl_wait_pid(p, 30)
	}
	o1 := fpl_got(cl, os.read_file('${root}/obs1.log') or { '' })
	o2 := fpl_got(cl, os.read_file('${root}/obs2.log') or { '' })
	for n, o in [o1, o2] {
		assert o.len == 20, 'observer on node ${n + 1} received ${o.len} of 20: ${o} ${os.read_file('${root}/obs${n + 1}.log') or { '' }}'
		for q in 1 .. 21 {
			assert q in o, 'observer on node ${n + 1} missed seq ${q}: ${o}'
		}
	}
	mut from1 := 0
	for q in 1 .. 21 {
		assert o1[q] == o2[q], 'seq ${q}: node 1 delivered ${o1[q]}, node 2 ${o2[q]}'
		if o1[q].contains('n1e') {
			from1++
		}
	}
	assert from1 == 10, 'ten of the twenty came through node 1: ${o1}'
	// per publisher, its own events keep their order in the stream
	for n in 1 .. 3 {
		mut last := 0
		for q in 1 .. 21 {
			if o1[q].contains('n${n}e') {
				e := o1[q].all_after('n${n}e').int()
				assert e == last + 1, 'publisher ${n} order at seq ${q}: ${o1}'
				last = e
			}
		}
	}
}

// cx-platform-fabric#16: on a PLACED mount a group's delivery waits on the
// group's tenure, which fs_tenure_loop takes AFTER the subscribe — so the
// subscribe's first pump pass found the tenure not held and the reply went
// out with nothing: a program that publishes, subscribes its group and polls
// read n='0' (5 of 5, pc45-p2xa's placed read). The poll is a turn now
// (cx-platform-fabric#15, RULED: POLL-1) and its reply is held while the
// group's tenure is undecided: the pass that follows the tenure loop's first
// look answers it, behind the committed entry. A subscriber whose group's
// tenure ANOTHER node holds is decided at once too: answered with nothing,
// promptly.
fn test_a_placed_group_poll_right_after_subscribe_hands_the_committed_entry() {
	mut cl := fpl_up('pollsub')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	out := fpl_run(root, 'pollsub', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'  [= \$r [\$fabric:publish \$f "polled" [do tag="p1" :ev.t] {}]]\n' +
		'  [= \$s [\$fabric:subscribe \$f "polled" :ev.* {group: "gp"}]]\n' +
		'  [= \$e [?receive from=\$s max=10]]\n' +
		"  [?element 'out' [?attr 'head' [\$concat '' \$s@head]] [?attr 'n' [\$concat '' [\$count \$e]]]]]\n",
		'--allow-all')
	// (its head= can lag the publish on a placed mount: cx-platform-fabric#17, its own case)
	assert out.contains("n='1'"), 'a placed group polled right after its subscribe must be handed the committed entry (cx-platform-fabric#16): ${out}'
	// node 1 holds the group's tenure (a consumer parked on a receive); a
	// subscriber of the same group on node 2 is answered with nothing, fast
	holder := fpl_bg(root, 'holder', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'  [= \$s [\$fabric:subscribe \$f "held" :ev.* {group: "gh"}]]\n' +
		'  [= \$m [\$io:append-file "${root}/holder.started" "1"]]\n' +
		'  [= \$e [?receive from=\$s max=10 deadline=8000]]\n' + '  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/holder.started', '1', 20), os.read_file('${root}/holder.log') or { '' }
	mut took := false
	for _ in 0 .. 40 {
		if cl.tenure_log('held', 'gh').contains('T seq=') {
			took = true
			break
		}
		time.sleep(500 * time.millisecond)
	}
	assert took, 'node 1 never took the group tenure: ${cl.tenure_log('held', 'gh')}'
	sw := time.new_stopwatch()
	out2 := fpl_run(root, 'other', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'  [= \$s [\$fabric:subscribe \$f "held" :ev.* {group: "gh"}]]\n' +
		'  [= \$e [?receive from=\$s max=10]]\n' +
		"  [?element 'out2' [?attr 'n' [\$concat '' [\$count \$e]]]]]\n", '--allow-all')
	ms := sw.elapsed().milliseconds()
	fpl_wait_pid(holder, 15)
	assert out2.contains("n='0'"), 'a subscriber whose group another node holds is handed nothing: ${out2}'
	assert ms < 3000, 'a subscriber whose group another node holds must be answered promptly, not at the tenure lease: ${ms} ms: ${out2}'
}

// cx-platform-connector#50 on a PLACED mount (the count rides the tenure
// record): a consumer handed seqs 1, 2, 3 under {max-deliveries: 1} acks 1
// and exits holding 2; the group's next consumer on the node is handed seq 3
// only and seq 2 is dead-lettered once (§9.1: delivered once, never
// confirmed). Before, the ack left seq 2 uncharged and it came back as
// attempts=1.
fn test_a_placed_entry_handed_behind_the_acked_head_counts_its_delivery() {
	mut cl := fpl_up('charge')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	pol := '{group: "g" max-deliveries: 1 dlq: "chg.dlq"}'
	pa := fpl_run(root, 'cha', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'  [= \$p1 [\$fabric:publish \$f "chg" [do tag="c1" :job.x] {}]]\n' +
		'  [= \$p2 [\$fabric:publish \$f "chg" [do tag="c2" :job.x] {}]]\n' +
		'  [= \$p3 [\$fabric:publish \$f "chg" [do tag="c3" :job.x] {}]]\n' +
		'  [= \$s [\$fabric:subscribe \$f "chg" :job.* ${pol}]]\n' +
		'  [= \$b [?receive from=\$s max=10 deadline=8000]]\n' +
		'  [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq]]]]]]\n' +
		'  [= \$a [\$fabric:ack \$s 1]]\n' + '  "done"]\n', '--allow-all')
	assert fpl_seqs(pa, 'A').len > 0 && fpl_seqs(pa, 'A')[0] == 1, 'A is handed seq 1 first: ${pa}'
	pb := fpl_run(root, 'chb', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'  [= \$s [\$fabric:subscribe \$f "chg" :job.* ${pol}]]\n' +
		'  [= \$b [?receive from=\$s max=10 deadline=8000]]\n' +
		'  [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq] " attempts=" [\$string \$e@attempts]]]]]]\n' +
		'  [= \$d [\$fabric:observe \$f "chg.dlq" "dead-letter" {from: 1}]]\n' +
		'  [= \$de [?receive from=\$d max=10 deadline=3000]]\n' +
		'  [= \$o2 [?for [in \$e \$de] [yield [\$io:write-line [\$env:stdout] [\$concat "DL seq=" [\$string \$e/event/dead-letter/@seq] " attempts=" [\$string \$e/event/dead-letter/@attempts]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	dls := pb.split_into_lines().filter(it.starts_with('DL '))
	assert fpl_seqs(pb, 'B') == [3] && dls.len == 1 && dls[0].starts_with('DL seq=2 '), 'a placed group\'s next consumer is handed seq 3 only and seq 2 is dead-lettered once (cx-platform-connector#50, §9.1): ${pb} ${cl.tenure_log('chg', 'g')}'
}

// fpl_own_publish_then_poll: on a three-node placed cluster, for each of
// ten streams per cell, one program publishes one event, subscribes a group
// on the same connection and polls — through the fabric node whose store
// daemon LEADS the stream's group, and (a stream of its own) through one
// whose store daemon does not (node n mounts through daemon n). Each line:
// "<cell> <stream> leader=<daemon> node=<n> [out seq=… head=… n=…]".
fn fpl_own_publish_then_poll(tag string) []string {
	mut cl := fpl_up_as(tag, 3, false)
	defer {
		cl.down()
	}
	mut lines := []string{}
	for cell in ['leader', 'not-leader'] {
		for k in 0 .. 10 {
			s := '${tag}-${cell}-${k}'
			ld := cl.leader_of(fpl_group_of(s))
			assert ld >= 0, 'no voter leads ${fpl_group_of(s)}'
			n := if cell == 'leader' { ld + 1 } else { (ld + 1) % 3 + 1 }
			out := fpl_run(cl.root, s, cl.libs + '[?let [= \$f ${cl.open(n)}]\n' +
				'  [= \$r [\$fabric:publish \$f "${s}" [do tag="p1" :ev.t] {}]]\n' +
				'  [= \$s [\$fabric:subscribe \$f "${s}" :ev.* {group: "gp"}]]\n' +
				'  [= \$e [?receive from=\$s max=10]]\n' +
				"  [?element 'out' [?attr 'seq' [\$concat '' \$r@seq]] [?attr 'head' [\$concat '' \$s@head]] [?attr 'n' [\$concat '' [\$count \$e]]]]]\n",
				'--allow-all')
			lines << '${cell} ${s} leader=${ld + 1} node=${n} ${out.trim_space()}'
		}
	}
	return lines
}

// cx-platform-fabric#17: on a placed mount a [fabric-sub] reply's head= counts
// the connection's own acknowledged publish, whichever store daemon leads the
// stream's group. The head was the mount handle's journal-head — the head
// alias of the store daemon in the mount's URL, which a daemon that does not
// lead the group may not have applied yet (cx-platform-store#149): head='0'
// whenever the leader was elsewhere (38 of 38, pf17-m1's read on 6d724b2),
// never with the leader in the URL (62 of 62).
fn test_a_placed_subscribe_reply_head_counts_the_connections_own_acked_publish() {
	lines := fpl_own_publish_then_poll('ownhead')
	reds := lines.filter(!(it.contains("seq='1'") && it.contains("head='1'")))
	assert reds.len == 0, 'a placed subscribe right after the connection\'s own acknowledged publish must reply head=\'1\' (cx-platform-fabric#17), ${reds.len} of ${lines.len} did not:\n${reds.join('\n')}'
}

// cx-platform-fabric#16 / #18: a placed group polled right after its subscribe
// is handed the committed entry whichever store daemon leads the stream's
// group. The pump read the stream through the mount handle at the replica
// profile, the store daemon in the mount's URL as it stands: n='0' in 13 of 38
// with the leader elsewhere (pf17-m1's read on 6d724b2), never with the
// leader in the URL.
fn test_a_placed_group_poll_right_after_subscribe_hands_the_entry_whichever_daemon_leads() {
	lines := fpl_own_publish_then_poll('ownpoll')
	reds := lines.filter(!(it.contains("seq='1'") && it.contains("n='1'")))
	assert reds.len == 0, 'a placed group polled right after its subscribe must be handed the committed entry whichever daemon leads (cx-platform-fabric#16, #18), ${reds.len} of ${lines.len} did not:\n${reds.join('\n')}'
}

// fabric.md §10.1 group tenure: ten events published through node 1; a group
// consumer on node 1 takes the group's tenure, receives the first four and
// acks seq 4 (the offset rides the tenure record, appended at the tenure
// stream's head). A consumer of the same group on node 2 receives nothing
// while node 1 holds it. Node 1 is killed (-9): after the lease (3 s, ρ 1 %)
// node 2 takes the tenure and its consumer receives from seq 5 — the
// committed offset + 1 — with no event below it.
fn test_a_group_tenure_moves_to_the_other_node_when_its_holder_dies() {
	mut cl := fpl_up('tenure')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	mut body := ''
	for i in 1 .. 11 {
		body += '      [= \$r${i} [\$fabric:publish \$f "jobs" [do tag="j${i}" :job.t] {}]]\n'
	}
	p := fpl_run(root, 'pub', libs + '[?let [= \$f ${cl.open(1)}]\n' + body + '  [\$io:write-line [\$env:stdout] [\$concat "LAST " [\$string \$r10@seq]]]]\n', '--allow-all')
	assert p.contains('LAST 10'), p
	// the holder: four events, ack 4, then stays attached
	a := fpl_bg(root, 'ca', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b [?receive from=\$s max=4 deadline=8000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq]]]]]]\n' +
		'      [= \$k [\$fabric:ack \$s 4]]\n' +
		'      [= \$m [\$io:append-file "${root}/ca.acked" "1"]]\n' +
		'      [= \$z [?sleep 30s]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/ca.acked', '1', 20), os.read_file('${root}/ca.log') or { '' }
	al := os.read_file('${root}/ca.log') or { '' }
	assert al.contains('A 1') && al.contains('A 4') && !al.contains('A 5'), 'the holder received seq 1-4: ${al}'
	// the sibling on node 2: nothing while node 1 holds the tenure
	b := fpl_bg(root, 'cb', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=2500]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=50 deadline=12000]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/cb.log', 'PRE ', 20), os.read_file('${root}/cb.log') or { '' }
	bl0 := os.read_file('${root}/cb.log') or { '' }
	assert bl0.contains('PRE 0'), 'the sibling received while node 1 held the tenure: ${bl0}'
	// node 1 dies
	os.execute('kill -9 ${cl.pids[3]}')
	fpl_wait_pid(b, 30)
	os.execute('kill -9 ${a} 2>/dev/null')
	bl := os.read_file('${root}/cb.log') or { '' }
	mut seqs := []int{}
	for l in bl.split_into_lines() {
		if l.starts_with('B ') {
			seqs << l.all_after('B ').int()
		}
	}
	assert seqs.len > 0, 'node 2 never took the tenure: ${bl} ${os.read_file('${root}/f2/daemon.log') or { '' }}'
	assert seqs[0] == 5, 'node 2 resumed at the committed offset + 1: ${seqs}'
	assert seqs == [5, 6, 7, 8, 9, 10], 'seq 5-10 once each, in order: ${seqs}'
}

// fpl_seqs: the seqs of the "<tag> <seq>" lines of a log, in order
fn fpl_seqs(log string, tag string) []int {
	mut seqs := []int{}
	for l in log.split_into_lines() {
		if l.starts_with('${tag} ') {
			seqs << l.all_after('${tag} ').all_before(' ').int()
		}
	}
	return seqs
}

// fpl_publish_jobs: ten events on "jobs" through node 1
fn fpl_publish_jobs(cl FplCluster) {
	fpl_publish_jobs_via(cl, 1)
}

// fpl_publish_jobs_via: ten events on "jobs" through node n
fn fpl_publish_jobs_via(cl FplCluster, n int) {
	mut body := ''
	for i in 1 .. 11 {
		body += '      [= \$r${i} [\$fabric:publish \$f "jobs" [do tag="j${i}" :job.t] {}]]\n'
	}
	p := fpl_run(cl.root, 'pub', cl.libs + '[?let [= \$f ${cl.open(n)}]\n' + body + '  [\$io:write-line [\$env:stdout] [\$concat "LAST " [\$string \$r10@seq]]]]\n', '--allow-all')
	if !p.contains('LAST 10') {
		cl.fail(p)
	}
}

// fabric.md §10.1 group tenure: a node whose last subscriber of the group
// leaves appends [tenure-release] with its last offset, and a sibling takes
// the tenure at once instead of after the lease. The holder on node 1
// receives four, acks 4, and leaves; the sibling on node 2, attached all
// along, receives seq 5-10 well inside the time a lapsed lease would take
// (lease-ms 3,000 x (1 + rho) after the head last moved, the holder renewing
// every second). The tenure stream keeps only its newest entry (journal.md
// §3.2, created so by the first take): after every take, renewal, ack and
// release it holds one record, at a seq past the takes and renewals it
// dropped, and that record carries the committed offset 4.
//
// cx-platform-fabric#26: FIRST is the sibling's first DELIVERY, never the end
// of a receive that got nothing. The sibling's receive once had a 10 s
// deadline and printed FIRST whether or not it got anything; on a loaded box
// (box-2, load1 12-30) the holder's [?sleep 4s] took 9-10 s (cx's native
// sleep counts its 50 ms slices, not the wall), so that receive ran out
// empty, FIRST came before the holder's LEAVE (-42 to -1,549 ms) and seq 5-10
// arrived in the next receive. The receive now waits up to 30 s for its first
// event and the case asserts it got one, so the gap reads the order of LEAVE
// and the first delivery however long the holder's sleep runs.
fn test_a_released_tenure_is_taken_at_once() {
	mut cl := fpl_up('release')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	fpl_publish_jobs(cl)
	a := fpl_bg(root, 'ca', libs + "[?lib 'cx-stdlib/time' as=time]\n" + '[?let [= \$f ${cl.open(1)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b [?receive from=\$s max=4 deadline=8000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq]]]]]]\n' +
		'      [= \$k [\$fabric:ack \$s 4]]\n' +
		'      [= \$m [\$io:append-file "${root}/ca.acked" "1"]]\n' +
		'      [= \$z [?sleep 4s]]\n' +
		'      [= \$x [\$io:write-line [\$env:stdout] [\$concat "LEAVE " [\$string [\$time:instant-now]]]]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/ca.acked', '1', 20), os.read_file('${root}/ca.log') or { '' }
	b := fpl_bg(root, 'cb', libs + "[?lib 'cx-stdlib/time' as=time]\n" + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=2000]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=1 deadline=30000]]\n' +
		'      [= \$t1 [\$io:write-line [\$env:stdout] [\$concat "FIRST " [\$string [\$time:instant-now]]]]]\n' +
		'      [= \$g1 [\$io:write-line [\$env:stdout] [\$concat "GOT1 " [\$string [\$count \$b1]]]]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'      [= \$b2 [?receive from=\$s max=50 deadline=3000]]\n' +
		'      [= \$o2 [?for [in \$e \$b2] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	fpl_wait_pid(b, 60)
	fpl_wait_pid(a, 5)
	al := os.read_file('${root}/ca.log') or { '' }
	bl := os.read_file('${root}/cb.log') or { '' }
	assert al.contains('A 4') && !al.contains('A 5') && al.contains('LEAVE '), 'the holder: ${al}'
	assert bl.contains('PRE 0'), 'the sibling received while node 1 held the tenure: ${bl}'
	assert bl.contains('GOT1 1'), 'the sibling\'s first receive (30 s) ended with no delivery: ${al} ${bl}'
	assert fpl_seqs(bl, 'B') == [5, 6, 7, 8, 9, 10], 'the sibling resumed at the released offset + 1: ${bl}'
	left := al.all_after('LEAVE ').all_before('\n').trim_space().i64()
	first := bl.all_after('FIRST ').all_before('\n').trim_space().i64()
	gap_ms := (first - left) / 1_000_000
	assert left > 0 && first > left && gap_ms < 2000, 'the sibling took the released tenure ${gap_ms} ms after the holder left (a lapsed lease takes >= 2,030 ms here): ${al} ${bl}'
	tl := cl.tenure_log('jobs', 'g')
	recs := tl.split_into_lines().filter(it.starts_with('T seq='))
	assert recs.len == 1, 'the tenure stream holds one entry: ${tl}'
	assert recs[0].all_after('T seq=').all_before(' ').int() > 3, 'its seq is past the dropped take, renewals and ack: ${tl}'
	assert recs[0].contains('take-offset=4') || recs[0].contains('release-offset=4'), 'it carries the committed offset 4: ${tl}'
}

// fabric.md §10.1 group tenure: two nodes racing for one tenure — one append
// wins at the stream's head, the other is refused and reads the head again;
// one node delivers the group, the other nothing, while both stay attached
// (neither consumer acks: a consumer that left would release the tenure and
// the other node would redeliver from offset 0, at-least-once)
fn test_two_nodes_racing_for_one_tenure_one_holds_it() {
	mut cl := fpl_up('race')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	fpl_publish_jobs(cl)
	mut pids := []int{}
	for n in 1 .. 3 {
		pids << fpl_bg(root, 'c${n}', libs + '[?let [= \$f ${cl.open(n)}]\n' +
			'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
			'      [= \$b [?receive from=\$s max=50 deadline=2500]]\n' +
			'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "R " [\$string \$e@seq]]]]]]\n' +
			'      [= \$z [?sleep 4s]]\n' +
			'  "done"]\n', '--allow-all')
	}
	for p in pids {
		fpl_wait_pid(p, 30)
	}
	r1 := fpl_seqs(os.read_file('${root}/c1.log') or { '' }, 'R')
	r2 := fpl_seqs(os.read_file('${root}/c2.log') or { '' }, 'R')
	assert (r1.len == 0) != (r2.len == 0), 'one node delivered the group: node 1 ${r1}, node 2 ${r2}; tenure stream: ${cl.tenure_log('jobs', 'g')}'
	got := if r1.len > 0 { r1 } else { r2 }
	assert got == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 'the holder received seq 1-10 once each, in order: ${got}'
}

// fabric.md §10.1 offsets are fenced by the compare-and-set: node 1's
// fabric daemon holds the tenure and is stopped (SIGSTOP) before its
// consumer acks; node 2 takes the tenure after the lease and delivers from
// the committed offset + 1 (seq 1); node 1 resumes and its consumer's ack of
// seq 4 is refused E_FABRIC_GROUP — a deposed holder never moves the offset
fn test_a_deposed_holders_offset_commit_is_refused() {
	mut cl := fpl_up('deposed')
	defer {
		os.execute('kill -CONT ${cl.pids[3]} 2>/dev/null')
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	fpl_publish_jobs(cl)
	a := fpl_bg(root, 'ca', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b [?receive from=\$s max=4 deadline=8000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq]]]]]]\n' +
		'      [= \$m [\$io:append-file "${root}/ca.got" "1"]]\n' +
		'      [= \$z [?sleep 9s]]\n' +
		'      [= \$k [\$fabric:ack \$s 4]]\n' +
		'      [= \$w [?match \$k [case [err \$e] [\$io:write-line [\$env:stdout] [\$concat "ACKERR " \$e@code " " \$e@message]]] [else [\$io:write-line [\$env:stdout] "ACKOK"]]]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/ca.got', '1', 20), os.read_file('${root}/ca.log') or { '' }
	b := fpl_bg(root, 'cb', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=1500]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=50 deadline=8000]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'      [= \$z [?sleep 12s]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/cb.log', 'PRE ', 20), os.read_file('${root}/cb.log') or { '' }
	assert (os.read_file('${root}/cb.log') or { '' }).contains('PRE 0'), 'the sibling received while node 1 held the tenure'
	os.execute('kill -STOP ${cl.pids[3]}')
	// node 2 takes the lapsed tenure and delivers; node 1 resumes while node
	// 2's consumer stays attached (so node 2 keeps the tenure)
	fpl_wait_log('${root}/cb.log', 'B 10', 20)
	os.execute('kill -CONT ${cl.pids[3]}')
	fpl_wait_pid(a, 30)
	fpl_wait_pid(b, 30)
	al := os.read_file('${root}/ca.log') or { '' }
	bl := os.read_file('${root}/cb.log') or { '' }
	assert fpl_seqs(bl, 'B') == [1, 2, 3, 4, 5, 6, 7, 8, 9, 10], 'node 2 took the lapsed tenure and delivered from the committed offset + 1: ${bl}'
	assert al.contains('E_FABRIC_GROUP') && !al.contains('ACKOK'), 'the deposed holder\'s ack: ${al}; tenure stream: ${cl.tenure_log('jobs', 'g')}'
	assert !(cl.tenure_log('jobs', 'g')).contains('take-offset=4'), 'the deposed ack moved the offset'
}

// fabric.md §10.1 failures: the leaseholder of the group "jobs" is placed on
// is killed (-9) while thirty events are published through a node whose
// store front is another voter; the group elects a new leaseholder, the
// node's journal follows not-leaseholder and retries with the same rid, and
// an observer on that node reads seq 1-30 with every event once — none
// lost, none doubled
fn test_a_leaseholder_kill_mid_publish_loses_and_doubles_nothing() {
	mut cl := fpl_up('lhkill')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	g := fpl_group_of('jobs')
	lh := cl.leader_of(g)
	assert lh >= 0, 'no leaseholder of ${g}'
	pn := if lh == 0 { 2 } else { 1 }
	mut body := ''
	for i in 1 .. 31 {
		body += '      [= \$r${i} [\$fabric:publish \$f "jobs" [do tag="j${i}" :job.t] {}]]\n' +
			'      [= \$w${i} [?match \$r${i} [case [err \$e] [\$io:write-line [\$env:stdout] [\$concat "ERR ${i} " \$e@code]]] [else [\$io:write-line [\$env:stdout] [\$concat "PUB " [\$string \$r${i}@seq] " j${i}"]]]]]\n'
	}
	p := fpl_bg(root, 'pub', libs + '[?let [= \$f ${cl.open(pn)}]\n' + body + '  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/pub.log', 'PUB 10 ', 30), os.read_file('${root}/pub.log') or { '' }
	os.execute('kill -9 ${cl.pids[lh]}')
	fpl_wait_pid(p, 60)
	pl := os.read_file('${root}/pub.log') or { '' }
	assert pl.count('PUB ') == 30 && !pl.contains('ERR '), 'thirty publishes answered across the kill: ${pl}'
	mut recv := ''
	for k in 0 .. 6 {
		recv += '      [= \$b${k} [?receive from=\$s max=50 deadline=2000]]\n' +
			'      [= \$o${k} [?for [in \$e \$b${k}] [yield [\$io:write-line [\$env:stdout] [\$concat "GOT " [\$string \$e@seq] " " [\$string \$e/event/do/@tag]]]]]]\n'
	}
	o := fpl_bg(root, 'obs', libs + '[?let [= \$f ${cl.open(pn)}]\n' +
		'      [= \$s [\$fabric:observe \$f "jobs" :job.* {from: 1}]]\n' + recv + '  "done"]\n', '--allow-all')
	fpl_wait_pid(o, 30)
	ol := os.read_file('${root}/obs.log') or { '' }
	seqs := fpl_seqs(ol, 'GOT')
	assert seqs == []int{len: 30, init: index + 1}, 'the observer read seq 1-30 once each: ${seqs} ${ol}'
	for i in 1 .. 31 {
		assert ol.count(' j${i}\n') == 1, 'event j${i} is in the stream once: ${ol}'
	}
}

// (c FplCluster) restart: fabric node n started again on its config (the
// new process of a rolling upgrade), ready before this returns
fn (mut c FplCluster) restart(n int) {
	dir := os.join_path(c.root, 'f${n}')
	r := os.execute('${testenv.cx_bin()} fabric-serve --config ${dir}/fabric.service.cx --allow-all >>${dir}/daemon.log 2>&1 & echo \$!')
	c.pids[2 + n] = r.output.trim_space().int()
	mut up := false
	for _ in 0 .. 100 {
		h := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${c.fports[n - 1] + 1}/ready')
		if h.output.trim_space() == '200' {
			up = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	if !up {
		c.fail('fabric node ${n} did not come up again: ${os.read_file(os.join_path(dir, 'daemon.log')) or { '' }}')
	}
}

// fpl_stamp: the instant on the "<tag> … <instant>" line of a log (its last
// field), 0 when the line is not there
fn fpl_stamp(log string, tag string) i64 {
	for l in log.split_into_lines() {
		if l.starts_with('${tag} ') {
			return l.all_after_last(' ').trim_space().i64()
		}
	}
	return 0
}

// fabric.md §10.1 failures, "A rolling upgrade": each node in turn drains
// (SIGTERM: it appends [tenure-release] with its committed offset and stops)
// and comes back, and delivery pauses for no group longer than one
// release-and-take. Ten events on "jobs"; the group's consumer on node 1
// receives four and acks 4. Node 1 drains: the consumer on node 2, attached
// all along and sent nothing while node 1 held the tenure, receives seq 5
// within fpl_handover_ms of the signal, then 6-8, and acks 8. Five more are
// published through node 2 while node 1 is down. Node 1 comes back and a
// consumer attaches to it; node 2 drains: that consumer receives seq 9 within
// the same bound, then 10-15. Every seq 1-15 reached the group once, in order,
// across both hand-overs, and each drained daemon exited cleanly. (A lapsed
// lease, the path of a killed node, takes 2,030 ms or more here; a hand-over
// that polls the tenure stream twice every lease-ms / 6 takes up to a second,
// 661 and 884 ms when this test first ran. The bound is a sixth of the lease.)
// cx-platform-fabric#28: the asserted reading runs from the stamp the test
// takes just before it sends the signal to the sibling's first delivery. The
// sibling's last empty read (PRE 0) only proves nothing came earlier: the
// gap from PRE also holds the test's own 50 ms log poll before the signal
// (90 ms in the middle of 20 hand-overs at load1 25-30 on box-2). Both
// readings are printed, through fpl_log too (a passing test hides stdout).
const fpl_handover_ms = 500

fn test_a_rolling_upgrade_pauses_a_group_no_longer_than_one_release_and_take() {
	mut cl := fpl_up('rolling')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs + "[?lib 'cx-stdlib/time' as=time]\n"
	fpl_publish_jobs(cl)
	a := fpl_bg(root, 'ca', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b [?receive from=\$s max=4 deadline=8000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq]]]]]]\n' +
		'      [= \$k [\$fabric:ack \$s 4]]\n' +
		'      [= \$m [\$io:append-file "${root}/ca.acked" "1"]]\n' +
		'      [= \$z [?sleep 30s]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/ca.acked', '1', 20), os.read_file('${root}/ca.log') or { '' }
	// the sibling's consumer: nothing while node 1 holds the tenure, then the
	// instant of its first delivery, 5-8, ack 8, and it stays
	b := fpl_bg(root, 'cb', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=1500]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]] " " [\$string [\$time:instant-now]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=1 deadline=10000]]\n' +
		'      [= \$t1 [\$io:write-line [\$env:stdout] [\$concat "FIRST " [\$string [\$time:instant-now]]]]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'      [= \$b2 [?receive from=\$s max=3 deadline=3000]]\n' +
		'      [= \$o2 [?for [in \$e \$b2] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'      [= \$k [\$fabric:ack \$s 8]]\n' +
		'      [= \$m [\$io:append-file "${root}/cb.acked" "1"]]\n' +
		'      [= \$z [?sleep 30s]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/cb.log', 'PRE ', 20), os.read_file('${root}/cb.log') or { '' }
	// node 1 drains
	old1 := cl.pids[3]
	k1 := time.now().unix_nano()
	os.execute('kill -TERM ${old1}')
	assert fpl_wait_log('${root}/cb.acked', '1', 20), 'node 2 took the released tenure: ${os.read_file('${root}/cb.log') or { '' }} ${os.read_file('${root}/f2/daemon.log') or { '' }}'
	bl := os.read_file('${root}/cb.log') or { '' }
	assert bl.contains('PRE 0 '), 'the sibling received while node 1 held the tenure: ${bl}'
	assert fpl_seqs(bl, 'B') == [5, 6, 7, 8], 'node 2 resumed at the released offset + 1: ${bl}'
	gap1 := (fpl_stamp(bl, 'FIRST') - fpl_stamp(bl, 'PRE')) / 1_000_000
	sig1 := (fpl_stamp(bl, 'FIRST') - k1) / 1_000_000
	// five more through node 2 while node 1 is down
	mut body := ''
	for i in 11 .. 16 {
		body += '      [= \$r${i} [\$fabric:publish \$f "jobs" [do tag="j${i}" :job.t] {}]]\n'
	}
	p := fpl_run(root, 'pub2', libs + '[?let [= \$f ${cl.open(2)}]\n' + body + '  [\$io:write-line [\$env:stdout] [\$concat "LAST " [\$string \$r15@seq]]]]\n', '--allow-all')
	assert p.contains('LAST 15'), 'node 2 takes publishes while node 1 is down: ${p}'
	fpl_wait_pid(old1, 15)
	assert os.execute('kill -0 ${old1} 2>/dev/null').exit_code != 0, 'node 1 did not stop after its drain'
	assert (os.read_file('${root}/f1/daemon.log') or { '' }).contains('drained, exiting cleanly'), 'node 1 drained: ${os.read_file('${root}/f1/daemon.log') or { '' }}'
	os.execute('kill -9 ${a} 2>/dev/null')
	// node 1 comes back; its consumer waits while node 2 holds the tenure
	cl.restart(1)
	c := fpl_bg(root, 'cc', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=1500]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]] " " [\$string [\$time:instant-now]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=1 deadline=10000]]\n' +
		'      [= \$t1 [\$io:write-line [\$env:stdout] [\$concat "FIRST " [\$string [\$time:instant-now]]]]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "C " [\$string \$e@seq]]]]]]\n' +
		'      [= \$b2 [?receive from=\$s max=6 deadline=3000]]\n' +
		'      [= \$o2 [?for [in \$e \$b2] [yield [\$io:write-line [\$env:stdout] [\$concat "C " [\$string \$e@seq]]]]]]\n' +
		'      [= \$m [\$io:append-file "${root}/cc.got" "1"]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/cc.log', 'PRE ', 20), os.read_file('${root}/cc.log') or { '' }
	// node 2 drains
	old2 := cl.pids[4]
	k2 := time.now().unix_nano()
	os.execute('kill -TERM ${old2}')
	assert fpl_wait_log('${root}/cc.got', '1', 20), 'node 1 took the released tenure: ${os.read_file('${root}/cc.log') or { '' }} ${os.read_file('${root}/f1/daemon.log') or { '' }}'
	fpl_wait_pid(c, 10)
	os.execute('kill -9 ${b} 2>/dev/null')
	clog := os.read_file('${root}/cc.log') or { '' }
	assert clog.contains('PRE 0 '), 'node 1 received while node 2 held the tenure: ${clog}'
	assert fpl_seqs(clog, 'C') == [9, 10, 11, 12, 13, 14, 15], 'node 1 resumed at the released offset + 1: ${clog}'
	gap2 := (fpl_stamp(clog, 'FIRST') - fpl_stamp(clog, 'PRE')) / 1_000_000
	sig2 := (fpl_stamp(clog, 'FIRST') - k2) / 1_000_000
	fpl_wait_pid(old2, 15)
	assert (os.read_file('${root}/f2/daemon.log') or { '' }).contains('drained, exiting cleanly'), 'node 2 drained: ${os.read_file('${root}/f2/daemon.log') or { '' }}'
	fpl_log('rolling upgrade: hand-over from the signal node 1 -> 2 ${sig1} ms, node 2 -> 1 ${sig2} ms; from the last empty read ${gap1} ms, ${gap2} ms (bound ${fpl_handover_ms}, on the signal reading)')
	if os.getenv('CX_FPL_KEEP') != '' {
		os.write_file('${root}/split.txt', 'ROOT ${root}\nGAP1 ${gap1} GAP2 ${gap2}\nSIG1 ${sig1} SIG2 ${sig2}\nPRE1 ${fpl_stamp(bl, 'PRE')}\nK1A ${k1}\nFIRST1 ${fpl_stamp(bl, 'FIRST')}\nPRE2 ${fpl_stamp(clog, 'PRE')}\nK2A ${k2}\nFIRST2 ${fpl_stamp(clog, 'FIRST')}\n') or {}
	}
	assert gap1 > sig1 && gap2 > sig2, 'the sibling\'s last empty read came before the signal: ${bl} ${clog}'
	assert sig1 > 0 && sig1 < fpl_handover_ms, 'node 1 -> node 2 paused the group ${sig1} ms from the signal to the sibling\'s first delivery (${gap1} ms from its last empty read): ${bl}'
	assert sig2 > 0 && sig2 < fpl_handover_ms, 'node 2 -> node 1 paused the group ${sig2} ms from the signal (${gap2} ms from the last empty read): ${clog}'
}

// fabric.md §10.1 failures, "A region is lost": three regions (us, eu, ap),
// each with one voter of every group and one fabric node mounting through
// its own region's voter; every group is placed under survive=region, so the
// voters outside any one region are a majority. The region that goes is the
// one that hurts most: the one whose voter leads the group "jobs" is placed
// on. Its fabric node holds the group tenure too (its consumer received four
// of ten and acked 4). A client in a second region publishes ten more; after
// its third answer the whole region is killed -9, its store daemon and its
// fabric node together. The publishes all answer (the group elects a
// leaseholder among the two regions left; the node's journal follows it and
// retries with the same rid). The consumer in the third region, sent
// nothing while the lost region held the tenure, takes it after the lease
// and receives seq 5-20 once each in order: the committed offset + 1, the
// cursor a region away. An observer attached in a surviving region before
// the loss reads seq 1-20 with every event once — none lost, none doubled.
fn test_a_lost_region_takes_no_event_and_no_cursor_with_it() {
	mut cl := fpl_up_as('region', 3, true)
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	g := fpl_group_of('jobs')
	lh := cl.leader_of(g)
	assert lh >= 0, 'no leaseholder of ${g}'
	lost := lh + 1 // the region (its store daemon and its fabric node) that goes
	pn := if lost == 1 { 2 } else { 1 } // the publisher's and the observer's region
	bn := 6 - lost - pn // the surviving consumer's region
	fpl_publish_jobs_via(cl, lost)
	// the observer, attached before the loss
	mut recv := ''
	for k in 0 .. 9 {
		recv += '      [= \$b${k} [?receive from=\$s max=50 deadline=2000]]\n' +
			'      [= \$o${k} [?for [in \$e \$b${k}] [yield [\$io:write-line [\$env:stdout] [\$concat "GOT " [\$string \$e@seq] " " [\$string \$e/event/do/@tag]]]]]]\n'
	}
	o := fpl_bg(root, 'obs', libs + '[?let [= \$f ${cl.open(pn)}]\n' +
		'      [= \$s [\$fabric:observe \$f "jobs" :job.* {from: 1}]]\n' +
		'      [= \$m [\$io:append-file "${root}/obs.started" "1"]]\n' + recv + '  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/obs.started', '1', 20), os.read_file('${root}/obs.log') or { '' }
	// the holder, in the region that will go: four events, ack 4, stays
	a := fpl_bg(root, 'ca', libs + '[?let [= \$f ${cl.open(lost)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b [?receive from=\$s max=4 deadline=8000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq]]]]]]\n' +
		'      [= \$k [\$fabric:ack \$s 4]]\n' +
		'      [= \$m [\$io:append-file "${root}/ca.acked" "1"]]\n' +
		'      [= \$z [?sleep 30s]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/ca.acked', '1', 20), os.read_file('${root}/ca.log') or { '' }
	// the group's consumer a region away: nothing while the tenure is held
	b := fpl_bg(root, 'cb', libs + '[?let [= \$f ${cl.open(bn)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=1500]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=1 deadline=15000]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'      [= \$b2 [?receive from=\$s max=50 deadline=3000]]\n' +
		'      [= \$o2 [?for [in \$e \$b2] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'      [= \$b3 [?receive from=\$s max=50 deadline=3000]]\n' +
		'      [= \$o3 [?for [in \$e \$b3] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/cb.log', 'PRE ', 20), os.read_file('${root}/cb.log') or { '' }
	assert (os.read_file('${root}/cb.log') or { '' }).contains('PRE 0'), 'the consumer a region away received while the tenure was held'
	// ten more through the publisher's region; the region goes after the third answer
	mut body := ''
	for i in 11 .. 21 {
		body += '      [= \$r${i} [\$fabric:publish \$f "jobs" [do tag="j${i}" :job.t] {}]]\n' +
			'      [= \$w${i} [?match \$r${i} [case [err \$e] [\$io:write-line [\$env:stdout] [\$concat "ERR ${i} " \$e@code]]] [else [\$io:write-line [\$env:stdout] [\$concat "PUB " [\$string \$r${i}@seq] " j${i}"]]]]]\n'
	}
	p := fpl_bg(root, 'pub2', libs + '[?let [= \$f ${cl.open(pn)}]\n' + body + '  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/pub2.log', 'PUB 13 ', 30), os.read_file('${root}/pub2.log') or { '' }
	os.execute('kill -9 ${cl.pids[lost - 1]} ${cl.pids[2 + lost]}')
	fpl_wait_pid(p, 60)
	pl := os.read_file('${root}/pub2.log') or { '' }
	assert pl.count('PUB ') == 10 && !pl.contains('ERR '), 'ten publishes answered across the loss of region ${fpl_regions[lost - 1]}: ${pl}'
	fpl_wait_pid(b, 40)
	fpl_wait_pid(o, 40)
	os.execute('kill -9 ${a} 2>/dev/null')
	now := cl.leader_of(g)
	assert now >= 0 && now != lh, 'the group is led from a region that is left (was daemon ${lh + 1}, now ${now + 1})'
	bl := os.read_file('${root}/cb.log') or { '' }
	assert fpl_seqs(bl, 'B') == []int{len: 16, init: index + 5}, 'the consumer a region away resumed at the committed offset + 1 and received seq 5-20 once each: ${bl} ${os.read_file('${root}/f${bn}/daemon.log') or { '' }}'
	ol := os.read_file('${root}/obs.log') or { '' }
	assert fpl_seqs(ol, 'GOT') == []int{len: 20, init: index + 1}, 'the observer read seq 1-20 once each: ${ol}'
	for i in 1 .. 21 {
		assert ol.count(' j${i}\n') == 1, 'event j${i} is in the stream once: ${ol}'
	}
}

// fabric.md §10.1 group tenure, §9.1: a group's redelivery policy and its
// delivery count ride the tenure record, so they move with the tenure. Ten
// events on "jobs"; consumer A on node 1 subscribes group g with
// {max-deliveries: 2 dlq: "jobs.dlq"} and receives seq 1 carrying attempts=1
// without acking it. Node 1 is killed (-9). Consumer B on node 2 — the same
// group, declaring nothing — takes the tenure after the lease and receives
// seq 1 carrying attempts=2 (the policy and the count came off the tenure
// record), does not ack, and leaves, so node 2 releases. Consumer C on node 2
// then receives from seq 2: a third delivery of seq 1 would pass
// max-deliveries, so it was dead-lettered — one [dead-letter stream="jobs"
// seq=1 group="g" attempts=2] entry on "jobs.dlq" — and the offset committed
// through it. The tenure stream's one record carries max-deliveries=2 and the
// offset 1.
fn test_a_redelivery_policy_and_its_count_move_with_the_tenure() {
	mut cl := fpl_up('policy')
	defer {
		cl.down()
	}
	root := cl.root
	libs := cl.libs
	fpl_publish_jobs(cl)
	// the holder declares the policy, receives the head, never acks
	a := fpl_bg(root, 'ca', libs + '[?let [= \$f ${cl.open(1)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g" max-deliveries: 2 dlq: "jobs.dlq"}]]\n' +
		'      [= \$b [?receive from=\$s max=1 deadline=8000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "A " [\$string \$e@seq] " attempts=" [\$string \$e@attempts]]]]]]\n' +
		'      [= \$m [\$io:append-file "${root}/ca.got" "1"]]\n' +
		'      [= \$z [?sleep 40s]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/ca.got', '1', 20), os.read_file('${root}/ca.log') or { '' }
	al := os.read_file('${root}/ca.log') or { '' }
	assert al.contains('A 1 attempts=1'), 'the holder received seq 1 on its first delivery: ${al} ${os.read_file('${root}/f1/daemon.log') or { '' }}'
	t1 := cl.tenure_log('jobs', 'g')
	assert t1.contains('take-max-deliveries=2') && t1.contains('take-dlq=jobs.dlq'), 'the holder\'s record carries the policy: ${t1}'
	assert t1.contains('take-d-seq=1 ') && t1.contains('take-d-attempts=1 '), 'the holder\'s record carries the count: ${t1}'
	// the sibling on node 2 declares nothing; nothing while node 1 holds
	b := fpl_bg(root, 'cb', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b0 [?receive from=\$s max=50 deadline=2500]]\n' +
		'      [= \$o0 [\$io:write-line [\$env:stdout] [\$concat "PRE " [\$string [\$count \$b0]]]]]\n' +
		'      [= \$b1 [?receive from=\$s max=1 deadline=15000]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "B " [\$string \$e@seq] " attempts=" [\$string \$e@attempts]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	assert fpl_wait_log('${root}/cb.log', 'PRE ', 20), os.read_file('${root}/cb.log') or { '' }
	assert (os.read_file('${root}/cb.log') or { '' }).contains('PRE 0'), 'the sibling received while node 1 held the tenure'
	// node 1 dies; node 2 takes the tenure after the lease, B leaves unacked
	os.execute('kill -9 ${cl.pids[3]}')
	fpl_wait_pid(b, 40)
	os.execute('kill -9 ${a} 2>/dev/null')
	bl := os.read_file('${root}/cb.log') or { '' }
	assert fpl_seqs(bl, 'B') == [1], 'node 2 took the tenure and redelivered seq 1: ${bl} ${os.read_file('${root}/f2/daemon.log') or { '' }}'
	assert bl.contains('B 1 attempts=2'), 'the count moved with the tenure — the second delivery of seq 1, under the policy a sibling declared on node 1: ${bl}; tenure stream: ${cl.tenure_log('jobs', 'g')}'
	// the next consumer of the group: seq 1 is not delivered a third time
	c := fpl_bg(root, 'cc', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:subscribe \$f "jobs" :job.* {group: "g"}]]\n' +
		'      [= \$b1 [?receive from=\$s max=1 deadline=15000]]\n' +
		'      [= \$o1 [?for [in \$e \$b1] [yield [\$io:write-line [\$env:stdout] [\$concat "C " [\$string \$e@seq] " attempts=" [\$string \$e@attempts]]]]]]\n' +
		'      [= \$b2 [?receive from=\$s max=50 deadline=4000]]\n' +
		'      [= \$o2 [?for [in \$e \$b2] [yield [\$io:write-line [\$env:stdout] [\$concat "C " [\$string \$e@seq] " attempts=" [\$string \$e@attempts]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	fpl_wait_pid(c, 40)
	cc := os.read_file('${root}/cc.log') or { '' }
	assert fpl_seqs(cc, 'C') == [2, 3, 4, 5, 6, 7, 8, 9, 10], 'seq 1 was dead-lettered and the group resumed at seq 2: ${cc} ${os.read_file('${root}/f2/daemon.log') or { '' }}'
	assert cc.contains('C 2 attempts=1'), 'the new head is counted from one: ${cc}'
	// the dead-letter stream: one entry, naming the source entry and its count
	dl := fpl_run(root, 'dlq', libs + '[?let [= \$f ${cl.open(2)}]\n' +
		'      [= \$s [\$fabric:observe \$f "jobs.dlq" "dead-letter" {from: 1}]]\n' +
		'      [= \$b [?receive from=\$s max=50 deadline=3000]]\n' +
		'      [= \$o [?for [in \$e \$b] [yield [\$io:write-line [\$env:stdout] [\$concat "DL " [\$string \$e@seq] " stream=" [\$string \$e/event/dead-letter/@stream] " seq=" [\$string \$e/event/dead-letter/@seq] " group=" [\$string \$e/event/dead-letter/@group] " attempts=" [\$string \$e/event/dead-letter/@attempts] " tag=" [\$string \$e/event/dead-letter/do/@tag]]]]]]\n' +
		'  "done"]\n', '--allow-all')
	dls := dl.split_into_lines().filter(it.starts_with('DL '))
	assert dls.len == 1, 'one dead-letter entry on "jobs.dlq": ${dl}'
	assert dls[0].contains('stream=jobs seq=1 group=g attempts=2 tag=j1'), 'the dead-letter names seq 1 of "jobs", group g, two deliveries, and carries the event: ${dl}'
	// the tenure record: the policy carried, the offset through the dead-lettered seq
	tl := cl.tenure_log('jobs', 'g')
	recs := tl.split_into_lines().filter(it.starts_with('T seq='))
	assert recs.len == 1, 'the tenure stream holds one entry: ${tl}'
	assert recs[0].contains('take-max-deliveries=2 ') || recs[0].contains('release-max-deliveries=2 '), 'it carries the policy: ${tl}'
	assert recs[0].contains('take-dlq=jobs.dlq') || recs[0].contains('release-dlq=jobs.dlq'), 'it carries the dead-letter stream: ${tl}'
	assert recs[0].contains('take-offset=1 ') || recs[0].contains('release-offset=1 '), 'the offset is committed through the dead-lettered seq 1: ${tl}'
}

// fpl_fds: the open descriptors of process `pid` (lsof, the header dropped)
fn fpl_fds(pid int) int {
	r := os.execute('lsof -nP -p ${pid} 2>/dev/null | tail -n +2 | wc -l')
	return r.output.trim_space().int()
}

// fpl_rss_kb: the resident set of process `pid` in KB
fn fpl_rss_kb(pid int) int {
	return os.execute('ps -o rss= -p ${pid}').output.trim_space().int()
}

// cx-platform-fabric#22: a placed fabric daemon releases what a connector's
// group drain made it open. Each drain — open, publish, subscribe in a
// group, receive, ack, close — is the group's and the stream's only
// subscriber, so its close ends the group's tenure and the stream's follower,
// and each of them journal-closes the handle it opened through the store. The
// daemon kept ~3 store links per drain (9 -> 66 fds after 20 drains on one
// stream, pconn-bus-c's read on 994a8cb + store c073ece): the store's close of
// a replicated journal left its sessions open (cx-platform-store#152). Bar:
// 200 drains, the mount URL on the group's leader and on a voter that is not.
// Descriptors (RULING (DISPATCHER, DECIDE-1) 01:52 12-08): after 200 drains
// every descriptor above the count before is a TCP link from the daemon to
// one of the group's voter ports, at most 2 a voter (the mount's group session
// and the owed-resolution session beside it, dialed when a read first reaches
// that voter and held for the daemon's life: distributed_store.md §5.3), each
// one read by lsof here; and drains 201..400 add none. RSS
// (cx-platform-fabric#24): the first 200 drains are a warm-up; over drains
// 201..400 the daemon grows less than 10 MB.
fn fpl_drains(cl FplCluster, cell string, round int, try int, n int, s string) string {
	name := if try == 0 { 'drains-${cell}-${round}' } else { 'drains-${cell}-${round}r${try}' }
	p := os.join_path(cl.root, '${name}.cx')
	os.write_file(p, cl.libs + "[?lib 'cx-stdlib/time' as=time]\n" +
		'[?let [= \$w [?for [in \$i [\$range 1 200]]\n' +
		'         [yield [?let [= \$t0 [\$time:monotonic-now]]\n' +
		'                      [= \$f ${cl.open(n)}]\n' +
		'                      [= \$r [\$fabric:publish \$f "${s}" [do tag="d" :ev.t] {}]]\n' +
		'                      [= \$s [\$fabric:subscribe \$f "${s}" :ev.* {group: "g"}]]\n' +
		'                      [= \$e [?receive from=\$s max=1 deadline=3000]]\n' +
		'                      [= \$a [\$fabric:ack \$s \$r@seq]]\n' +
		'                      [= \$k [?match \$a [case [err \$x] "ACKERR"] [else "ACKOK"]]]\n' +
		'                      [= \$ke [?match \$a [case [err \$x] [\$concat " ack-error=" [\$string \$x@code] " " [\$string \$x@message]]] [else ""]]]\n' +
		'                      [= \$t1 [\$time:monotonic-now]]\n' +
		'                      [= \$c [\$fabric:close \$f]]\n' +
		'                      [= \$z [?sleep 50ms]]\n' +
		'                  [\$concat [\$string \$i] " " [\$string [\$count \$e]] " " \$k " " [\$string [\$floor [/ [- \$t1 \$t0] 1000000]]] \$ke]]]]]\n' +
		'  [?for [in \$l \$w] [yield [\$io:write-line [\$env:stdout] [\$concat "D " \$l]]]]]\n') or {
		panic(err)
	}
	ep := os.join_path(cl.root, '${name}.err')
	if cell == 'leader' && round == 2 && try == 0 {
		fpl_stop_from_outside(os.getenv('CX_FPL_STOP'), cl.root, name)
	}
	mut out := os.execute('${testenv.cx_bin()} --allow-all ${p} 2>${ep}').output
	if os.getenv('CX_FPL_FORCE_MISS') != '' {
		// a product miss, forced (no stop): drain 137 received nothing
		out = out.replace('D 137 1 ACKOK', 'D 137 0 ACKOK')
	}
	return fpl_drains_miss(out, os.read_file(ep) or { '' }, 200)
}

// fpl_stop_from_outside: with spec '<after_s>:<for_s>' (CX_FPL_STOP), a
// detached shell sends SIGSTOP to this test process and the drains client of
// `name` (not the cluster's daemons) <after_s> s from now and SIGCONT <for_s> s
// later — what a box-p runner TIMED PAUSE does to a cell
// (cx-platform-fabric#27); '' does nothing
fn fpl_stop_from_outside(spec string, root string, name string) {
	if spec == '' {
		return
	}
	after := spec.all_before(':').int()
	dur := spec.all_after(':').int()
	// the bracket keeps the pattern from matching this shell's own command line
	pat := '${root}/${name#[..-1]}[${name#[-1..]}][.]cx'
	sh := 'sleep ${after}; c=\$(pgrep -f "${pat}"); kill -STOP ${os.getpid()} \$c; echo "FD27 stop pids ${os.getpid()} \$c"; sleep ${dur}; kill -CONT ${os.getpid()} \$c'
	os.execute("nohup sh -c '${sh}' >${root}/${name}.stop 2>&1 &")
}

// the test's own clock (cx-platform-fabric#27): a thread ticks every
// fpl_tick_ms; a gap of fpl_frozen_ms or more between two ticks means the
// whole test process was stopped from outside (a runner pause stops the test
// and its client, not the daemons) — a product hang does not stop the ticker
const fpl_tick_ms = 100
const fpl_frozen_ms = 1000

@[heap]
struct FplTicker {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	last u64
	max  u64
}

fn fpl_tick(mut t FplTicker) {
	for {
		time.sleep(fpl_tick_ms * time.millisecond)
		now := time.sys_mono_now()
		t.mu.lock()
		if t.last > 0 && now - t.last > t.max {
			t.max = now - t.last
		}
		t.last = now
		t.mu.unlock()
	}
}

// (t FplTicker) reset: the largest gap counts from now
fn (mut t FplTicker) reset() {
	t.mu.lock()
	t.last = time.sys_mono_now()
	t.max = 0
	t.mu.unlock()
}

// (t FplTicker) gap_ms: the largest gap between ticks since reset, in ms (the
// gap still open included)
fn (mut t FplTicker) gap_ms() i64 {
	t.mu.lock()
	now := time.sys_mono_now()
	mut g := t.max
	if now - t.last > g {
		g = now - t.last
	}
	t.mu.unlock()
	return i64(g / 1_000_000)
}

// fpl_drains_verdict: 'ok' when no drain missed; 're-read' when one missed in
// a round whose ticker gap shows the test was stopped from outside
// (gap_ms >= fpl_frozen_ms) and a re-read is left (try < 2); else 'fail'
fn fpl_drains_verdict(miss string, gap_ms i64, try int) string {
	if miss == '' {
		return 'ok'
	}
	if gap_ms >= fpl_frozen_ms && try < 2 {
		return 're-read'
	}
	return 'fail'
}

// fpl_drains_read: one try of a round of 200 drains, timed by the ticker:
// true when every drain did; false when the round is to be read again (an
// FD27 line says so); else the case fails with the missed drains, the cluster
// down first
fn fpl_drains_read(cl FplCluster, mut tk FplTicker, cell string, round int, try int, n int, s string) bool {
	tk.reset()
	miss := fpl_drains(cl, cell, round, try, n, s)
	// a stop that ended just before the client did is read by the next tick
	time.sleep(2 * fpl_tick_ms * time.millisecond)
	gap := tk.gap_ms()
	v := fpl_drains_verdict(miss, gap, try)
	if gap >= fpl_frozen_ms {
		fpl_log('FD27 frozen gap_ms=${gap} ${cell} round ${round} ${if v == 'ok' { 'no miss' } else { v }}')
	}
	if v == 'fail' {
		cl.fail('${cell} round ${round}: every one of 200 drains receives and acks its own event (ticker gap ${gap} ms, try ${try + 1} of 3): ${miss}')
	}
	return v == 'ok'
}

// fpl_log: a line on stderr and, with CX_FPL_LOG set, appended to that file
// (a passing case's output is not shown)
fn fpl_log(l string) {
	eprintln(l)
	lp := os.getenv('CX_FPL_LOG')
	if lp != '' {
		mut f := os.open_append(lp) or { return }
		f.writeln(l) or {}
		f.close()
	}
}

// fpl_drains_miss: '' when each of the `n` drains printed its own
// 'D <i> 1 ACKOK <ms>' line (i = 1..n; <ms> from open to ack); else the
// message: how many missed, every line that is not one of those (by index),
// the indexes with no line, the D line count, the output's other lines and
// the tail of the client's stderr `err`
fn fpl_drains_miss(out string, err string, n int) string {
	mut seen := map[int]bool{}
	mut bad := []string{}
	mut other := []string{}
	mut dlines := 0
	for l in out.split_into_lines() {
		if !l.starts_with('D ') {
			if l.trim_space() != '' {
				other << l
			}
			continue
		}
		dlines++
		f := l.fields()
		i := if f.len > 1 { f[1].int() } else { 0 }
		ok := f.len == 5 && i >= 1 && i <= n && f[2] == '1' && f[3] == 'ACKOK'
		if ok && i !in seen {
			seen[i] = true
			continue
		}
		// cx-platform-fabric#31: a count of 0 is a receive that ran out (3000 ms)
		// with no event; the ack of a seq never delivered then errs, and the
		// line quotes that error (ack-error=<code> <message>)
		why := if f.len > 2 && f[2] == '0' { ' (received no event within the 3000 ms receive)' } else { '' }
		bad << if i in seen { 'drain ${i} again: ${l}${why}' } else { 'drain ${i}: ${l}${why}' }
		if i >= 1 && i <= n {
			seen[i] = true
		}
	}
	mut absent := []int{}
	for i in 1 .. n + 1 {
		if i !in seen {
			absent << i
		}
	}
	if bad.len == 0 && absent.len == 0 {
		return ''
	}
	mut m := '${bad.len + absent.len} of ${n} drains missed (${dlines} D lines):'
	for b in bad#[..20] {
		m += '\n  ${b}'
	}
	if bad.len > 20 {
		m += '\n  ... ${bad.len - 20} more'
	}
	if absent.len > 0 {
		m += '\n  no line for drain ' + absent#[..20].map(it.str()).join(', ')
		if absent.len > 20 {
			m += ' ... (${absent.len} drains)'
		}
	}
	if other.len > 0 {
		m += '\n  other output (${other.len} lines): ' + other#[..10].join(' | ')
	}
	el := err.split_into_lines()
	m += '\n  client stderr (last ${el#[-20..].len} of ${el.len} lines): ' + el#[-20..].join(' | ')
	return m
}

// cx-platform-fabric#27: a drain that missed is named by its index and its
// own line, among the others' lines, past the first 2000 bytes of output
fn test_a_missed_drain_is_named_by_its_index_and_line() {
	mut lines := []string{}
	for i in 1 .. 201 {
		lines << if i == 137 { 'D 137 0 ACKOK 3051' } else { 'D ${i} 1 ACKOK ${40 + i % 7}' }
	}
	out := lines.join('\n') + '\n'
	assert fpl_drains_miss(out.replace('D 137 0 ACKOK 3051', 'D 137 1 ACKOK 44'), 'warm', 200) == ''
	m := fpl_drains_miss(out, 'client: deadline passed\n', 200)
	assert m.contains('1 of 200 drains missed'), m
	assert m.contains('drain 137: D 137 0 ACKOK 3051 (received no event within the 3000 ms receive)'), m
	// cx-platform-fabric#31: an ack's error rides its line and is quoted
	m3 := fpl_drains_miss(out.replace('D 137 0 ACKOK 3051', 'D 137 0 ACKERR 3504 ack-error=E_FABRIC_ACK no such delivery'), '', 200)
	assert m3.contains('drain 137: D 137 0 ACKERR 3504 ack-error=E_FABRIC_ACK no such delivery (received no event'), m3
	assert m.contains('200 D lines'), m
	assert m.contains('client: deadline passed'), m
	assert !m.contains('D 136 1 ACKOK'), 'the drains that did are not quoted: ${m}'
	// the 200th drain's line never came (the client stopped): named by its index
	cut := lines[..199].join('\n') + '\n'
	m2 := fpl_drains_miss(cut, '', 200)
	assert m2.contains('2 of 200 drains missed'), m2
	assert m2.contains('drain 137: D 137 0 ACKOK 3051'), m2
	assert m2.contains('no line for drain 200'), m2
	assert m2.contains('199 D lines'), m2
}

// cx-platform-fabric#27: a miss is read again only when the test's own clock
// shows the test was stopped from outside in that round, at most twice; a
// miss with no gap fails
fn test_a_missed_drain_is_read_again_only_after_a_stop_from_outside() {
	assert fpl_drains_verdict('', 0, 0) == 'ok'
	assert fpl_drains_verdict('', 80000, 0) == 'ok'
	assert fpl_drains_verdict('1 of 200 drains missed', 0, 0) == 'fail'
	assert fpl_drains_verdict('1 of 200 drains missed', fpl_frozen_ms - 1, 0) == 'fail'
	assert fpl_drains_verdict('1 of 200 drains missed', 80000, 0) == 're-read'
	assert fpl_drains_verdict('1 of 200 drains missed', 80000, 1) == 're-read'
	assert fpl_drains_verdict('1 of 200 drains missed', 80000, 2) == 'fail'
	// the ticker reads a stop of this process: 1.5 s with no tick
	mut tk := &FplTicker{}
	spawn fpl_tick(mut tk)
	time.sleep(3 * fpl_tick_ms * time.millisecond)
	tk.reset()
	time.sleep(3 * fpl_tick_ms * time.millisecond)
	assert tk.gap_ms() < fpl_frozen_ms, 'no stop: ${tk.gap_ms()} ms'
	os.execute('kill -STOP ${os.getpid()}; sleep 1.5; kill -CONT ${os.getpid()}')
	time.sleep(2 * fpl_tick_ms * time.millisecond)
	assert tk.gap_ms() >= fpl_frozen_ms, 'a 1.5 s stop: ${tk.gap_ms()} ms'
}

// fpl_fd_lines: process `pid`'s descriptors as 'FD TYPE NAME STATE' (lsof)
fn fpl_fd_lines(pid int) []string {
	r := os.execute('lsof -nP -p ${pid} 2>/dev/null | tail -n +2 | awk \'{print \$4, \$5, \$9, \$10}\'')
	return r.output.split_into_lines().filter(it.trim_space() != '')
}

// fpl_fd_extra: '' when every descriptor of `after` not in `before` is a TCP
// link (ESTABLISHED: the store client closes an idle session itself, so none
// waits in CLOSE_WAIT or CLOSED on a voter's hang-up, cx-platform-fabric#29) from
// the daemon to one of the group's voters (`xports`), at most 2 to each — the
// mount's own sessions to the voters its reads reached: the group session and
// the owed-resolution session kept beside it, held for the daemon's life
// (distributed_store.md §5.3); else the descriptors that are not
fn fpl_fd_extra(before []string, after []string, xports []int) string {
	mut per := map[int]int{}
	mut bad := []string{}
	for l in after {
		if l in before {
			continue
		}
		port := l.all_after('->127.0.0.1:').all_before(' ').int()
		linked := l.ends_with('(ESTABLISHED)')
		if !l.contains('->127.0.0.1:') || port !in xports || !linked {
			bad << l
			continue
		}
		per[port]++
		if per[port] > 2 {
			bad << '${l} (a third link to voter port ${port})'
		}
	}
	return bad.join('\n')
}

// fpl_fds_settle: the daemon's descriptors once they are at most `bound`
// (polled 10 s), else the last count read
fn fpl_fds_settle(pid int, bound int) int {
	mut f := fpl_fds(pid)
	for _ in 0 .. 100 {
		if f <= bound {
			break
		}
		time.sleep(100 * time.millisecond)
		f = fpl_fds(pid)
	}
	return f
}

// fpl_fd_hung: the TCP descriptors of `lines` to one of the voters' ports
// (`xports`) whose voter has hung up (CLOSE_WAIT) or that the kernel reports
// closed under the process (CLOSED). A client's connection to the daemon
// that has just closed is not one (seen once in CLOSE_WAIT at 0 s).
fn fpl_fd_hung(lines []string, xports []int) []string {
	return lines.filter((it.ends_with('(CLOSE_WAIT)') || it.ends_with('(CLOSED)'))
		&& it.contains('->127.0.0.1:')
		&& it.all_after('->127.0.0.1:').all_before(' ').int() in xports)
}

// cx-platform-fabric#29: a placed daemon keeps no session its voter hung up.
// One group drain dials the mount's sessions to the voters; then nothing uses
// them. The store client pinged an idle session for 60 s and left it
// connected; the voter closed it 30 s after the last ping (80 s after the
// dial) and the daemon held that descriptor in CLOSE_WAIT, then CLOSED from
// 140 s, until the session's next use — the descriptor the 200-drains case
// read as '(CLOSED)' whenever a cell took over 140 s. The client now closes
// an idle session itself when its heartbeat ends. Read here with no pace in
// it: one drain on the mount that is not the group's leader, then the
// daemon's descriptors every 5 s for 100 s: none is ever in CLOSE_WAIT or
// CLOSED.
fn test_a_placed_daemon_keeps_no_session_its_voter_hung_up() {
	mut cl := fpl_up_as('fd29', 3, false)
	defer {
		cl.down()
	}
	s := 'fd29-idle'
	ld := cl.leader_of(fpl_group_of(s))
	assert ld >= 0, 'no voter leads ${fpl_group_of(s)}'
	n := (ld + 1) % 3 + 1
	dpid := cl.pids[2 + n]
	p := os.join_path(cl.root, 'one-drain.cx')
	os.write_file(p, cl.libs +
		'[?let [= \$f ${cl.open(n)}]\n' +
		'      [= \$r [\$fabric:publish \$f "${s}" [do tag="d" :ev.t] {}]]\n' +
		'      [= \$s [\$fabric:subscribe \$f "${s}" :ev.* {group: "g"}]]\n' +
		'      [= \$e [?receive from=\$s max=1 deadline=3000]]\n' +
		'      [= \$k [?match [\$fabric:ack \$s \$r@seq] [case [err \$x] "ACKERR"] [else "ACKOK"]]]\n' +
		'      [= \$c [\$fabric:close \$f]]\n' +
		'  [\$io:write-line [\$env:stdout] [\$concat "D " [\$string [\$count \$e]] " " \$k]]]\n') or {
		panic(err)
	}
	out := os.execute('${testenv.cx_bin()} --allow-all ${p} 2>&1').output
	if !out.contains('D 1 ACKOK') {
		cl.fail('the one drain receives and acks its own event: ${out}')
	}
	t0 := time.sys_mono_now()
	mut hung := []string{}
	mut most := 0
	for _ in 0 .. 21 {
		lines := fpl_fd_lines(dpid)
		secs := (time.sys_mono_now() - t0) / 1_000_000_000
		h := fpl_fd_hung(lines, cl.xports)
		if h.len > most {
			most = h.len
		}
		for l in h {
			hung << '${secs} s: ${l}'
		}
		time.sleep(5 * time.second)
	}
	fpl_log('FD29 idle not-leader (mount URL = store daemon ${n}, leader ${ld + 1}) hung_samples=${hung.len} most_at_once=${most}')
	if hung.len > 0 {
		cl.fail('not-leader (mount URL = store daemon ${n}, leader ${ld + 1}): idle for 100 s after one group drain, the placed daemon held ${most} voter session(s) at once that the voter had hung up, in ${hung.len} samples (cx-platform-fabric#29):\n${hung.join('\n')}')
	}
}

fn test_a_placed_daemon_releases_what_200_group_drains_opened() {
	mut cl := fpl_up_as('fd22', 3, false)
	defer {
		cl.down()
	}
	s := 'fd22-drains'
	ld := cl.leader_of(fpl_group_of(s))
	assert ld >= 0, 'no voter leads ${fpl_group_of(s)}'
	// a round in which the test was stopped from outside and a drain missed is
	// read again, its baselines taken again (cx-platform-fabric#27)
	mut tk := &FplTicker{}
	spawn fpl_tick(mut tk)
	for cell in ['leader', 'not-leader'] {
		n := if cell == 'leader' { ld + 1 } else { (ld + 1) % 3 + 1 }
		dpid := cl.pids[2 + n]
		mut fds0 := 0
		mut rss0 := 0
		mut lines0 := []string{}
		mut cell_t0 := u64(0)
		for try in 0 .. 3 {
			fds0 = fpl_fds(dpid)
			rss0 = fpl_rss_kb(dpid)
			lines0 = fpl_fd_lines(dpid)
			cell_t0 = time.sys_mono_now()
			assert fds0 > 0, 'no descriptors read for fabric node ${n} (pid ${dpid})'
			if fpl_drains_read(cl, mut tk, cell, 1, try, n, s) {
				break
			}
		}
		mut fds1 := fpl_fds_settle(dpid, fds0 + 2)
		mut rss1 := fpl_rss_kb(dpid)
		lines1 := fpl_fd_lines(dpid)
		extra1 := fpl_fd_extra(lines0, lines1, cl.xports)
		// cx-platform-fabric#29: the seconds from the cell's first drain to this
		// read, on every run (an idle session's descriptor changed state at 80 s
		// and at 140 s)
		secs1 := (time.sys_mono_now() - cell_t0) / 1_000_000_000
		fpl_log('FD29 ${cell} check_s=${secs1} fds=${fds0},${fds1}')
		assert extra1 == '', '${cell} (mount URL = store daemon ${n}, leader ${ld + 1}): after 200 group drains the placed daemon holds ${fds1} descriptors, ${fds0} before, and these are not voter sessions of the mount (cx-platform-fabric#22):\n${extra1}\nread ${secs1} s after the cell\'s first drain; every descriptor before:\n${lines0.join('\n')}\nafter:\n${lines1.join('\n')}'
		// the first 200 drains are the warm-up (cx-platform-fabric#24: 5.0-8.7 MB
		// of growth against a plateau of 15-22 MB from about 800 drains); the
		// daemon is flat after it: RSS within 10 MB over drains 201..400
		for try in 0 .. 3 {
			if try > 0 {
				fds1 = fpl_fds_settle(dpid, fds1)
				rss1 = fpl_rss_kb(dpid)
			}
			if fpl_drains_read(cl, mut tk, cell, 2, try, n, s) {
				break
			}
		}
		fds2 := fpl_fds_settle(dpid, fds1)
		rss2 := fpl_rss_kb(dpid)
		eprintln('FD24 ${cell} rss_kb=${rss0},${rss1},${rss2} fds=${fds0},${fds1},${fds2}')
		assert fds2 <= fds1, '${cell}: drains 201..400 left the placed daemon ${fds2} descriptors, ${fds1} after the first 200 (cx-platform-fabric#22)'
		assert rss2 - rss1 < 10 * 1024, '${cell}: over group drains 201..400 the placed daemon grew ${rss2 - rss1} KB (${rss1} -> ${rss2} KB, ${rss0} KB before the warm-up; cx-platform-fabric#24)'
	}
}
