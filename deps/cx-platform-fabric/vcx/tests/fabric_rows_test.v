module main

import code
import crypto.sha256
import encoding.hex
import math
import net
import os
import testenv
import time

// fabric.md §10.1 Rows (cx-platform-fabric#5): the measurement harness for
// partitioned sequencers on the store's replication groups. It runs only when
// CX_FABRIC_ROWS=1 (a test lane never pays for it) and writes one row per run
// to CX_FABRIC_ROWS_OUT (stdout when unset). CX_FABRIC_ROWS_CX names the cx
// binary the daemons and clients run (the front door's otherwise).
//
// Each cluster: three `cx store-serve` daemons voting in the placement group
// and in groups g1..gG over a slot map (G = 1, 2 or 4), and N `cx
// fabric-serve` nodes (N = 1, 2 or 3) mounting tenant t with placement=true.
//
// part=load (one row per N x G): C publishing clients, spread over the nodes
// in turn, each publishing K events one after another to its own stream; the
// streams are named so they spread over the groups evenly. One observer per
// stream, attached before the first publish, on the next node (the same node
// when N = 1). The row: publishes per second over the window in which every
// client was publishing, publish p50 / p99 (send to answer), delivery lag
// p50 / p99 (send to the observer's receive, on another node), and every
// stream read back as seq 1..K once each with every event once (lost=0
// doubled=0).
//
// part=leaseholder-kill (N = 3, G = 2): one client publishes K events; after
// the 40th answer the store daemon leading the stream's group is killed. The
// row: the longest pause between two answers, the longest pause between two
// deliveries to an observer on another node, and lost / doubled.
//
// part=node-kill (N = 3, G = 2): consumers of group "g" on nodes 1 and 2,
// each acking every delivery; a client on node 3 publishes K events; after
// the 40th answer the node holding the group's tenure is killed. The row: the
// delivery gap (the holder's last delivery to the survivor's first), the
// events delivered again (sent before the kill, not yet acked), and lost /
// doubled offsets of the stream itself.

const fr_store_seeds = ['9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
	'4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
	'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7']
const fr_mount_seed = '1111111111111111111111111111111111111111111111111111111111111111'
const fr_host_seed = '3333333333333333333333333333333333333333333333333333333333333333'
const fr_client_seed = '5555555555555555555555555555555555555555555555555555555555555555'

fn fr_on() bool {
	return os.getenv('CX_FABRIC_ROWS') == '1'
}

fn fr_cx() string {
	b := os.getenv('CX_FABRIC_ROWS_CX')
	return if b != '' { b } else { testenv.cx_bin() }
}

fn fr_int_env(name string, d int) int {
	v := os.getenv(name)
	return if v == '' { d } else { v.int() }
}

fn fr_row(s string) {
	out := os.getenv('CX_FABRIC_ROWS_OUT')
	if out == '' {
		println(s)
		return
	}
	mut f := os.open_append(out) or { panic(err) }
	f.writeln(s) or {}
	f.close()
}

fn fr_did(seed string) string {
	return code.did_key_from_seed(hex.decode(seed) or { panic(err) }) or { panic(err) }
}

fn fr_ports(mut taken []int) int {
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

fn fr_wait_file(path string, needle string, secs int) bool {
	for _ in 0 .. secs * 20 {
		if (os.read_file(path) or { '' }).contains(needle) {
			return true
		}
		time.sleep(50 * time.millisecond)
	}
	return false
}

fn fr_bg(root string, name string, prog string) int {
	p := os.join_path(root, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	r := os.execute('${fr_cx()} --allow-all ${p} >${root}/${name}.log 2>&1 & echo \$!')
	return r.output.trim_space().int()
}

fn fr_run(root string, name string, prog string) string {
	p := os.join_path(root, '${name}.cx')
	os.write_file(p, prog) or { panic(err) }
	return os.execute('${fr_cx()} --allow-all ${p}').output
}

fn fr_wait_pid(pid int, secs int) bool {
	for _ in 0 .. secs * 10 {
		if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
			return true
		}
		time.sleep(100 * time.millisecond)
	}
	return false
}

// fr_one_process: CX_FABRIC_ROWS_ONE_PROCESS=1 — each fabric node hosts its
// node's store daemon in its own process ([store config=…], fabric.md §10.1);
// a load row says one-process=true and its fabric-peak-rss-mb is 0
fn fr_one_process() bool {
	return os.getenv('CX_FABRIC_ROWS_ONE_PROCESS') == '1'
}

// fr_fabric_cfg: fabric node n's config on port fp (its health port fp + 1),
// mounting tenant t through store daemon (n - 1) % 3; `extra` adds sections
fn fr_fabric_cfg(c FrCluster, n int, fp int, extra string) string {
	return '[fabric-service
  [bind addr="127.0.0.1:${fp}"]
  [health addr="127.0.0.1:${fp + 1}"]
  [identity did="${c.hdid}" seed-env="CX_FR_HOST_SEED"]
  [policy mode="mutual"]
  [limits pending-window=64 liveness-ms=30000]
  [fabrics [fabric name="main" store="cx-store+xsp://127.0.0.1:${c.xports[(n - 1) % 3]}/m" tenant="t" placement=true voters="${c.vurls}" xsp-did="${c.mdid}" xsp-seed-env="CX_FR_MOUNT_SEED"]]
  [principals [principal did="${c.cdid}" [grant action="publish" scope="*"] [grant action="observe" scope="*"] [grant action="consume" scope="*"]]]${extra}]'
}

fn fr_rss_kb(pid int) int {
	return os.execute('ps -o rss= -p ${pid}').output.trim_space().int()
}

// fr_bits: the slot map's bits for G groups (two slots for one or two groups)
fn fr_bits(groups int) int {
	return if groups == 4 { 2 } else { 1 }
}

// fr_group_of: the group index (1..G) a stream of tenant t is placed on
// (distributed_store.md §5.4: the slot is the low b bits of the first eight
// bytes of sha256(tenant 0x00 stream), big-endian)
fn fr_group_of(stream string, groups int) int {
	mut data := 't'.bytes()
	data << u8(0)
	data << stream.bytes()
	slot := int(sha256.sum(data)[7] & u8((1 << fr_bits(groups)) - 1))
	return if groups == 1 { 1 } else { slot + 1 }
}

// fr_streams: C stream names, stream i on group (i mod G) + 1
fn fr_streams(c int, groups int, tag string) []string {
	mut out := []string{}
	for i in 0 .. c {
		want := (i % groups) + 1
		for j in 0 .. 10000 {
			name := '${tag}${i}x${j}'
			if fr_group_of(name, groups) == want {
				out << name
				break
			}
		}
	}
	return out
}

fn fr_pct(xs []f64, p f64) f64 {
	if xs.len == 0 {
		return -1
	}
	mut s := xs.clone()
	s.sort()
	mut i := int(math.ceil(p * f64(s.len))) - 1
	if i < 0 {
		i = 0
	}
	if i >= s.len {
		i = s.len - 1
	}
	return s[i]
}

struct FrCluster {
mut:
	root   string
	spids  []int // the three store daemons
	fpids  []int // the fabric nodes
	fports []int
	xports []int
	vurls  string
	mdid   string
	cdid   string
	hdid   string
	groups int
	libs   string
}

fn (c FrCluster) open(n int) string {
	return '[\$fabric:open "xsp://127.0.0.1:${c.fports[n - 1]}" {tenant: "t", did: "${c.cdid}", seed: [\$bytes:from-hex "${fr_client_seed}"], responder: "${c.hdid}"}]'
}

fn (mut c FrCluster) down() {
	for p in c.fpids {
		os.execute('kill -9 ${p} 2>/dev/null')
	}
	for p in c.spids {
		os.execute('kill -9 ${p} 2>/dev/null')
	}
	if os.getenv('CX_FABRIC_ROWS_KEEP') == '' {
		os.rmdir_all(c.root) or {}
	}
}

// (c FrCluster) leader_of: the index (0..2) of the store daemon whose log
// last says it leads group g
fn (c FrCluster) leader_of(g string) int {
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

fn fr_up(tag string, nodes int, groups int) !FrCluster {
	root := os.join_path(os.temp_dir(), 'cx_frows_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root)!
	mut taken := []int{}
	sdids := fr_store_seeds.map(fr_did(it))
	for i, s in fr_store_seeds {
		os.setenv('CX_FR_STORE_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_FR_MOUNT_SEED', fr_mount_seed, true)
	os.setenv('CX_FR_HOST_SEED', fr_host_seed, true)
	mut c := FrCluster{
		root:   root
		mdid:   fr_did(fr_mount_seed)
		hdid:   fr_did(fr_host_seed)
		cdid:   fr_did(fr_client_seed)
		groups: groups
		libs:   "[?lib 'cx-platform/fabric' as=fabric]\n[?lib 'cx-stdlib/bytes' as=bytes]\n[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/env' as=env]\n[?lib 'cx-stdlib/time' as=time]\n"
	}
	mut hports := []int{}
	for _ in 0 .. 3 {
		b := fr_ports(mut taken)
		hports << b
		c.xports << b + 1
	}
	mut voters := ''
	for i in 0 .. 3 {
		voters += ' [voter id=${i + 1} url="xsp://127.0.0.1:${c.xports[i]}" did="${sdids[i]}"]'
	}
	c.vurls = c.xports.map('xsp://127.0.0.1:${it}').join(' ')
	gnames := []string{len: groups, init: 'g${index + 1}'}
	// CX_FABRIC_ROWS_LOG_DURABILITY=barrier: the group log flushed at the
	// references' durability (decision 95 (a): the rows graded at the setting
	// that matches NATS/Kafka's synced write; the `full` rows posted beside)
	ld := os.getenv('CX_FABRIC_ROWS_LOG_DURABILITY')
	lda := if ld == '' { '' } else { ' log-durability=${ld}' }
	for i in 0 .. 3 {
		dir := os.join_path(root, 's${i + 1}')
		os.mkdir_all(dir)!
		mut gl := '    [group name="placement" node=${i + 1} mount="m" tenant="system" dir="${dir}/group"${lda}${voters}]\n'
		for g in gnames {
			gl += '    [group name="${g}" node=${i + 1} mount="m" tenant="t" dir="${dir}/group"${lda}${voters}]\n'
		}
		cfg := '[cxstore-service\n  [bind addr="127.0.0.1:${hports[i]}"]\n  [stores [store name="m" url="file://${dir}/store"]]\n  [xsp enabled=true addr="127.0.0.1:${c.xports[i]}"\n    [identity did="${sdids[i]}" seed-env="CX_FR_STORE_SEED_${i + 1}"]\n' +
			gl + '  ]]\n'
		os.write_file(os.join_path(dir, 'serve.cx'), cfg)!
		if fr_one_process() && i < nodes {
			// one process a node: fabric node i+1 hosts this store daemon
			// ([store config=…]); its log is the store's serve.log
			fp := fr_ports(mut taken)
			c.fports << fp
			fdir := os.join_path(root, 'f${i + 1}')
			os.mkdir_all(fdir)!
			os.write_file(os.join_path(fdir, 'fabric.service.cx'), fr_fabric_cfg(c, i + 1, fp, '\n  [store config="${dir}/serve.cx"]'))!
			r := os.execute('${fr_cx()} fabric-serve --config ${fdir}/fabric.service.cx --allow-all >>${dir}/serve.log 2>&1 & echo \$!')
			c.spids << r.output.trim_space().int()
			c.fpids << c.spids.last()
			continue
		}
		r := os.execute('${fr_cx()} store-serve --config ${dir}/serve.cx --allow-all >>${dir}/serve.log 2>&1 & echo \$!')
		c.spids << r.output.trim_space().int()
	}
	mut all_groups := ['placement']
	all_groups << gnames
	for g in all_groups {
		mut led := false
		for _ in 0 .. 300 {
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
			return error('no voter leads group ${g}')
		}
	}
	slots := 1 << fr_bits(groups)
	mut ranges := ''
	for s in 0 .. slots {
		g := if groups == 1 { 1 } else { s + 1 }
		ranges += ' [range from="${s}" to="${s}" group="g${g}"]'
	}
	for g in gnames {
		ranges += ' [group name="${g}" voters="${c.vurls}"]'
	}
	sopts := 'group-voters: "${c.vurls}" xsp-did: "${c.mdid}" xsp-seed-env: "CX_FR_MOUNT_SEED"'
	setup := fr_run(root, 'setup', "[?lib 'cx-platform/journal']\n" +
		'[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${c.xports[0]}/m" "system" {group: "placement" ${sopts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="${fr_bits(groups)}"${ranges}] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	if !setup.contains('[entry') {
		c.down()
		return error('slot map: ${setup}')
	}
	time.sleep(500 * time.millisecond)
	for n in 1 .. nodes + 1 {
		dir := os.join_path(root, 'f${n}')
		mut fp := 0
		mut log := os.join_path(dir, 'daemon.log')
		if fr_one_process() {
			// started with its store above; it mounts once the slot map is in
			fp = c.fports[n - 1]
			log = os.join_path(root, 's${n}', 'serve.log')
		} else {
			fp = fr_ports(mut taken)
			c.fports << fp
			os.mkdir_all(dir)!
			os.write_file(os.join_path(dir, 'fabric.service.cx'), fr_fabric_cfg(c, n, fp, ''))!
			r := os.execute('${fr_cx()} fabric-serve --config ${dir}/fabric.service.cx --allow-all >${dir}/daemon.log 2>&1 & echo \$!')
			c.fpids << r.output.trim_space().int()
		}
		mut up := false
		for _ in 0 .. 150 {
			h := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${fp + 1}/ready')
			if h.output.trim_space() == '200' {
				up = true
				break
			}
			time.sleep(100 * time.millisecond)
		}
		if !up {
			c.down()
			return error('fabric node ${n} did not come up: ${os.read_file(log) or { '' }}')
		}
	}
	return c
}

// fr_pub_prog: K publishes to one stream, each printed as
// "PUB <tag> <seq> <t0 ns> <t1 ns>" or "ERR <tag> <code> <t0> <t1>"; after the
// answer named by mark_at (0: none) it appends "1" to mark
fn fr_pub_prog(c FrCluster, node int, stream string, tag string, k int, mark_at int, mark string) string {
	mut body := ''
	for i in 1 .. k + 1 {
		body += '      [= \$a${i} [\$time:instant-now]]\n' +
			'      [= \$r${i} [\$fabric:publish \$f "${stream}" [do tag="${tag}e${i}" :ev.t] {}]]\n' +
			'      [= \$b${i} [\$time:instant-now]]\n' +
			'      [= \$w${i} [?match \$r${i} [case [err \$e] [\$io:write-line [\$env:stdout] [\$concat "ERR ${tag}e${i} " [\$string \$e@code] " " [\$string \$a${i}] " " [\$string \$b${i}]]]] [else [\$io:write-line [\$env:stdout] [\$concat "PUB ${tag}e${i} " [\$string \$r${i}@seq] " " [\$string \$a${i}] " " [\$string \$b${i}]]]]]]\n'
		if i == mark_at {
			body += '      [= \$m${i} [\$io:append-file "${mark}" "1"]]\n'
		}
	}
	return c.libs + '[?let [= \$f ${c.open(node)}]\n' + body + '  "done"]\n'
}

// fr_obs_prog: an observer of one stream from seq 1, n receives of one event
// each, every event printed as "GOT <seq> <tag> <ns>"; "1" goes to started
// once it is attached
fn fr_obs_prog(c FrCluster, node int, stream string, n int, deadline_ms int, started string) string {
	mut recv := ''
	for k in 0 .. n {
		recv += '      [= \$b${k} [?receive from=\$s max=1 deadline=${deadline_ms}]]\n' +
			'      [= \$t${k} [\$time:instant-now]]\n' +
			'      [= \$o${k} [?for [in \$e \$b${k}] [yield [\$io:write-line [\$env:stdout] [\$concat "GOT " [\$string \$e@seq] " " [\$string \$e/event/do/@tag] " " [\$string \$t${k}]]]]]]\n'
	}
	return c.libs + '[?let [= \$f ${c.open(node)}]\n' + '      [= \$s [\$fabric:observe \$f "${stream}" :ev.* {from: 1}]]\n' +
		'      [= \$m [\$io:append-file "${started}" "1"]]\n' + recv + '  "done"]\n'
}

// fr_sub_prog: a consumer of group "g" on one stream: n receives of one
// event each, every event printed as "GOT <seq> <tag> <ns>" and acked
fn fr_sub_prog(c FrCluster, node int, stream string, n int, deadline_ms int, started string) string {
	mut recv := ''
	for k in 0 .. n {
		recv += '      [= \$b${k} [?receive from=\$s max=1 deadline=${deadline_ms}]]\n' +
			'      [= \$t${k} [\$time:instant-now]]\n' +
			'      [= \$o${k} [?for [in \$e \$b${k}] [yield [\$io:write-line [\$env:stdout] [\$concat "GOT " [\$string \$e@seq] " " [\$string \$e/event/do/@tag] " " [\$string \$t${k}]]]]]]\n' +
			'      [= \$k${k} [?for [in \$e \$b${k}] [yield [\$fabric:ack \$s \$e@seq]]]]\n'
	}
	return c.libs + '[?let [= \$f ${c.open(node)}]\n' + '      [= \$s [\$fabric:subscribe \$f "${stream}" :ev.* {group: "g"}]]\n' +
		'      [= \$m [\$io:append-file "${started}" "1"]]\n' + recv + '  "done"]\n'
}

struct FrPub {
	tag string
	seq int
	t0  i64
	t1  i64
	err string
}

fn fr_pubs(log string) []FrPub {
	mut out := []FrPub{}
	for l in log.split_into_lines() {
		f := l.split(' ')
		if l.starts_with('PUB ') && f.len >= 5 {
			out << FrPub{
				tag: f[1]
				seq: f[2].int()
				t0:  f[3].i64()
				t1:  f[4].i64()
			}
		} else if l.starts_with('ERR ') && f.len >= 5 {
			out << FrPub{
				tag: f[1]
				err: f[2]
				t0:  f[3].i64()
				t1:  f[4].i64()
			}
		}
	}
	return out
}

struct FrGot {
	seq int
	tag string
	t   i64
}

fn fr_gots(log string) []FrGot {
	mut out := []FrGot{}
	for l in log.split_into_lines() {
		f := l.split(' ')
		if l.starts_with('GOT ') && f.len >= 4 {
			out << FrGot{
				seq: f[1].int()
				tag: f[2]
				t:   f[3].i64()
			}
		}
	}
	return out
}

// fr_check_stream: lost / doubled over one stream read from seq 1: the seqs
// must be 1..k once each and every published tag there once
fn fr_check_stream(gots []FrGot, tags []string) (int, int) {
	mut seen := map[int]int{}
	mut tagn := map[string]int{}
	for g in gots {
		seen[g.seq]++
		tagn[g.tag]++
	}
	mut lost := 0
	mut doubled := 0
	for t in tags {
		n := tagn[t]
		if n == 0 {
			lost++
		} else if n > 1 {
			doubled += n - 1
		}
	}
	for _, n in seen {
		if n > 1 {
			doubled += n - 1
		}
	}
	return lost, doubled
}

fn fr_peak_rss_mb(c FrCluster) (int, int) {
	mut s := 0
	for p in c.spids {
		s = math.max(s, fr_rss_kb(p))
	}
	// a fabric node that hosts its store daemon is counted once, as the store's
	mut f := 0
	for p in c.fpids {
		if p !in c.spids {
			f = math.max(f, fr_rss_kb(p))
		}
	}
	return s / 1024, f / 1024
}

fn fr_load_row(nodes int, groups int, pass int) {
	cc := fr_int_env('CX_FABRIC_ROWS_CLIENTS', 6)
	k := fr_int_env('CX_FABRIC_ROWS_K', 100)
	mut c := fr_up('load${nodes}x${groups}', nodes, groups) or {
		fr_row('[run part=load pass=${pass} nodes=${nodes} groups=${groups} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	streams := fr_streams(cc, groups, 'l')
	mut obs := []int{}
	for i, s in streams {
		pnode := (i % nodes) + 1
		onode := (pnode % nodes) + 1
		obs << fr_bg(c.root, 'obs${i}', fr_obs_prog(c, onode, s, k, 8000, '${c.root}/obs${i}.started'))
	}
	for i in 0 .. streams.len {
		if !fr_wait_file('${c.root}/obs${i}.started', '1', 30) {
			fr_row('[run part=load pass=${pass} nodes=${nodes} groups=${groups} result=fail why="observer ${i} did not attach"]')
			return
		}
	}
	mut pubs := []int{}
	for i, s in streams {
		pubs << fr_bg(c.root, 'pub${i}', fr_pub_prog(c, (i % nodes) + 1, s, 'c${i}', k, 0, ''))
	}
	mut rss_s := 0
	mut rss_f := 0
	for p in pubs {
		for {
			a, b := fr_peak_rss_mb(c)
			rss_s = math.max(rss_s, a)
			rss_f = math.max(rss_f, b)
			if os.execute('kill -0 ${p} 2>/dev/null').exit_code != 0 {
				break
			}
			time.sleep(100 * time.millisecond)
		}
	}
	for p in obs {
		fr_wait_pid(p, 60)
	}
	s := fr_load_stats(c.root, streams.len, k)
	res := if s.ok { 'pass' } else { 'fail' }
	fr_row('[run part=load pass=${pass} nodes=${nodes} groups=${groups} clients=${cc} ${s.head()} lag-other-node=${nodes > 1} ${s.tail()} store-peak-rss-mb=${rss_s} fabric-peak-rss-mb=${rss_f}${if fr_one_process() { ' one-process=true' } else { '' }} result=${res}]')
}

struct FrLoad {
	publishes int
	errors    int
	tput      f64
	p50       f64
	p99       f64
	pmax      f64
	l50       f64
	l99       f64
	delivered int
	lost      int
	doubled   int
	ok        bool
}

fn (s FrLoad) head() string {
	return 'publishes=${s.publishes} errors=${s.errors} publishes-per-s=${s.tput:.1f} publish-p50-ms=${s.p50:.1f} publish-p99-ms=${s.p99:.1f} publish-max-ms=${s.pmax:.1f} lag-p50-ms=${s.l50:.1f} lag-p99-ms=${s.l99:.1f}'
}

fn (s FrLoad) tail() string {
	return 'delivered=${s.delivered} lost=${s.lost} doubled=${s.doubled}'
}

// fr_load_stats: a load run's numbers from root/pub<i>.log and root/obs<i>.log
// (n streams, k events each): throughput over the window in which every
// client was publishing, publish and delivery-lag percentiles, lost / doubled
fn fr_load_stats(root string, n int, k int) FrLoad {
	mut lat := []f64{}
	mut lag := []f64{}
	mut errs := 0
	mut lost := 0
	mut doubled := 0
	mut starts := []i64{}
	mut ends := []i64{}
	mut ans := []i64{}
	for i in 0 .. n {
		ps := fr_pubs(os.read_file('${root}/pub${i}.log') or { '' })
		gs := fr_gots(os.read_file('${root}/obs${i}.log') or { '' })
		mut t0of := map[string]i64{}
		mut tags := []string{}
		for p in ps {
			if p.err != '' {
				errs++
				continue
			}
			lat << f64(p.t1 - p.t0) / 1e6
			t0of[p.tag] = p.t0
			tags << p.tag
			ans << p.t1
		}
		lost += k - tags.len
		if ps.len > 0 {
			starts << ps[0].t0
			ends << ps[ps.len - 1].t1
		}
		for g in gs {
			if g.tag in t0of {
				lag << f64(g.t - t0of[g.tag]) / 1e6
			}
		}
		l, d := fr_check_stream(gs, tags)
		lost += l
		doubled += d
	}
	mut tput := 0.0
	if starts.len == n && starts.len > 0 {
		mut w0 := starts[0]
		mut w1 := ends[0]
		for x in starts {
			if x > w0 {
				w0 = x
			}
		}
		for x in ends {
			if x < w1 {
				w1 = x
			}
		}
		if w1 > w0 {
			m := ans.filter(it > w0 && it <= w1).len
			tput = f64(m) / (f64(w1 - w0) / 1e9)
		}
	}
	return FrLoad{
		publishes: lat.len
		errors:    errs
		tput:      tput
		p50:       fr_pct(lat, 0.5)
		p99:       fr_pct(lat, 0.99)
		pmax:      fr_pct(lat, 1.0)
		l50:       fr_pct(lag, 0.5)
		l99:       fr_pct(lag, 0.99)
		delivered: lag.len
		lost:      lost
		doubled:   doubled
		ok:        errs == 0 && lost == 0 && doubled == 0 && lat.len == n * k
	}
}

fn fr_lhkill_row(pass int) {
	k := fr_int_env('CX_FABRIC_ROWS_FAULT_K', 150)
	mut c := fr_up('lhkill', 3, 2) or {
		fr_row('[run part=leaseholder-kill pass=${pass} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	stream := fr_streams(1, 2, 'k')[0]
	g := 'g${fr_group_of(stream, 2)}'
	lh := c.leader_of(g)
	// the publisher on a node whose store daemon is not the leaseholder; the observer on the next node
	pn := if lh == 0 { 2 } else { 1 }
	// one process a node: the leaseholder's node goes with its store daemon, so
	// the observer is on the third node, neither the publisher's nor the killed one
	on := if fr_one_process() { 6 - pn - (lh + 1) } else { (pn % 3) + 1 }
	o := fr_bg(c.root, 'obs', fr_obs_prog(c, on, stream, k, 10000, '${c.root}/obs.started'))
	if !fr_wait_file('${c.root}/obs.started', '1', 30) {
		fr_row('[run part=leaseholder-kill pass=${pass} result=fail why="observer did not attach"]')
		return
	}
	p := fr_bg(c.root, 'pub', fr_pub_prog(c, pn, stream, 'k', k, 40, '${c.root}/pub.mark'))
	if !fr_wait_file('${c.root}/pub.mark', '1', 60) {
		fr_row('[run part=leaseholder-kill pass=${pass} result=fail why="no 40th answer"]')
		return
	}
	kill_ns := time.now().unix_nano()
	os.execute('kill -9 ${c.spids[lh]}')
	fr_wait_pid(p, 120)
	fr_wait_pid(o, 120)
	ps := fr_pubs(os.read_file('${c.root}/pub.log') or { '' })
	gs := fr_gots(os.read_file('${c.root}/obs.log') or { '' })
	stats, ok := fr_lhkill_stats(ps, gs, k, kill_ns)
	res := if ok { 'pass' } else { 'fail' }
	fr_row('[run part=leaseholder-kill pass=${pass} nodes=3 groups=2 group=${g} killed-store=${lh + 1} ${stats} result=${res}]')
}

// fr_lhkill_stats: a leaseholder-kill run's numbers: the longest pause
// between two answers and between two deliveries, the first delivery after
// the kill, lost / doubled
fn fr_lhkill_stats(ps []FrPub, gs []FrGot, k int, kill_ns i64) (string, bool) {
	mut tags := []string{}
	mut errs := 0
	mut pgap := i64(0)
	for i, x in ps {
		if x.err != '' {
			errs++
		} else {
			tags << x.tag
		}
		if i > 0 && x.t1 - ps[i - 1].t1 > pgap {
			pgap = x.t1 - ps[i - 1].t1
		}
	}
	mut dgap := i64(0)
	mut first_after := i64(0)
	for i, x in gs {
		if i > 0 && x.t - gs[i - 1].t > dgap {
			dgap = x.t - gs[i - 1].t
		}
		if first_after == 0 && x.t > kill_ns {
			first_after = x.t
		}
	}
	lost0, doubled := fr_check_stream(gs, tags)
	lost := lost0 + (k - tags.len)
	ok := errs == 0 && lost == 0 && doubled == 0
	next_ms := if first_after > 0 { (first_after - kill_ns) / 1_000_000 } else { i64(-1) }
	return 'publishes=${tags.len} errors=${errs} publish-gap-ms=${pgap / 1_000_000} delivery-gap-ms=${dgap / 1_000_000} kill-to-next-delivery-ms=${next_ms} delivered=${gs.len} lost=${lost} doubled=${doubled}', ok
}

fn fr_nodekill_row(pass int) {
	k := fr_int_env('CX_FABRIC_ROWS_FAULT_K', 150)
	mut c := fr_up('nodekill', 3, 2) or {
		fr_row('[run part=node-kill pass=${pass} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	stream := fr_streams(1, 2, 'n')[0]
	mut subs := []int{}
	for n in 1 .. 3 {
		subs << fr_bg(c.root, 'sub${n}', fr_sub_prog(c, n, stream, k + 20, 6000, '${c.root}/sub${n}.started'))
	}
	for n in 1 .. 3 {
		if !fr_wait_file('${c.root}/sub${n}.started', '1', 30) {
			fr_row('[run part=node-kill pass=${pass} result=fail why="consumer ${n} did not attach"]')
			return
		}
	}
	o := fr_bg(c.root, 'obs', fr_obs_prog(c, 3, stream, k, 10000, '${c.root}/obs.started'))
	fr_wait_file('${c.root}/obs.started', '1', 30)
	p := fr_bg(c.root, 'pub', fr_pub_prog(c, 3, stream, 'n', k, 40, '${c.root}/pub.mark'))
	if !fr_wait_file('${c.root}/pub.mark', '1', 60) {
		fr_row('[run part=node-kill pass=${pass} result=fail why="no 40th answer"]')
		return
	}
	// the holder: the consumer that has delivered
	time.sleep(200 * time.millisecond)
	g1 := fr_gots(os.read_file('${c.root}/sub1.log') or { '' })
	g2 := fr_gots(os.read_file('${c.root}/sub2.log') or { '' })
	holder := if g1.len >= g2.len { 1 } else { 2 }
	kill_ns := time.now().unix_nano()
	os.execute('kill -9 ${c.fpids[holder - 1]}')
	os.execute('kill -9 ${subs[holder - 1]} 2>/dev/null')
	fr_wait_pid(p, 120)
	fr_wait_pid(o, 120)
	fr_wait_pid(subs[2 - holder], 120)
	hs := fr_gots(os.read_file('${c.root}/sub${holder}.log') or { '' })
	ss := fr_gots(os.read_file('${c.root}/sub${3 - holder}.log') or { '' })
	ps := fr_pubs(os.read_file('${c.root}/pub.log') or { '' })
	gs := fr_gots(os.read_file('${c.root}/obs.log') or { '' })
	stats, res := fr_nodekill_stats(hs, ss, ps, gs, k, kill_ns)
	fr_row('[run part=node-kill pass=${pass} nodes=3 groups=2 killed-node=${holder} ${stats} result=${res}]')
}

// fr_nodekill_stats: a node-kill run's numbers: the deliveries of the killed
// holder (hs) and of the survivor (ss), the events delivered again, the gap
// from the holder's last delivery to the survivor's first, lost / doubled of
// the stream itself (gs, an observer's read)
fn fr_nodekill_stats(hs []FrGot, ss []FrGot, ps []FrPub, gs []FrGot, k int, kill_ns i64) (string, string) {
	mut tags := []string{}
	mut errs := 0
	for x in ps {
		if x.err != '' {
			errs++
		} else {
			tags << x.tag
		}
	}
	lost0, doubled := fr_check_stream(gs, tags)
	lost := lost0 + (k - tags.len)
	mut got := map[string]bool{}
	mut again := 0
	for x in hs {
		got[x.tag] = true
	}
	for x in ss {
		if x.tag in got {
			again++
		}
		got[x.tag] = true
	}
	mut undelivered := 0
	for t in tags {
		if t !in got {
			undelivered++
		}
	}
	last_h := if hs.len > 0 { hs[hs.len - 1].t } else { i64(0) }
	first_s := if ss.len > 0 { ss[0].t } else { i64(0) }
	clean := errs == 0 && lost == 0 && doubled == 0 && undelivered == 0
	// the kill fell after the holder had delivered every event: no handover was measured
	res := if clean && ss.len > 0 { 'pass' } else if clean { 'void' } else { 'fail' }
	gap_ms := if last_h > 0 && first_s > 0 { (first_s - last_h) / 1_000_000 } else { i64(-1) }
	k2f_ms := if first_s > 0 { (first_s - kill_ns) / 1_000_000 } else { i64(-1) }
	return 'publishes=${tags.len} errors=${errs} holder-delivered=${hs.len} survivor-delivered=${ss.len} delivered-again=${again} undelivered=${undelivered} delivery-gap-ms=${gap_ms} kill-to-survivor-first-ms=${k2f_ms} lost=${lost} doubled=${doubled}', res
}

// The Kafka arm (decision 65 (a): cx-platform-fabric#5 is held to Kafka on
// the same workload), run when CX_FABRIC_ROWS_ARM=kafka: three Kafka brokers
// (KRaft, each broker and controller) as containers of one image on a network
// of their own, fresh for every run as the cx clusters are; a group is a
// partition with three copies (min.insync.replicas=2), a stream a record key
// on its group's partition, every publish acknowledged by every in-sync copy
// (acks=all, idempotent) before the next. The clients are
// fabric_rows_kafka/FabricRowsKafka.java on Kafka's own client library, run in
// the broker image on the brokers' network, writing the cx clients' lines into
// the run directory (mounted at its own path), so the rows above read both
// arms. Kafka clients reach a partition's leader directly: there is no front
// node, so a Kafka load row is one per group count, nodes=3 naming the
// brokers. CX_FABRIC_ROWS_DOCKER (docker), CX_FABRIC_ROWS_KAFKA_IMAGE
// (apache/kafka:4.3.1), CX_FABRIC_ROWS_KAFKA_ARM (the compiled client's
// directory), CX_FABRIC_ROWS_KAFKA_DIR (the run directories, a path the
// container runtime mounts), CX_FABRIC_ROWS_KAFKA_FSYNC=1 (every message
// flushed to disk before it is acknowledged; Kafka's default leaves it to
// the copies). Broker settings are Kafka's defaults otherwise, the failure
// timeouts among them (broker.session.timeout.ms 9000, a consumer's
// session.timeout.ms 45000): each row names them.

struct FkCluster {
mut:
	root    string
	nw      string
	brokers []string
	clients []string
	fsync   bool
	host    bool  // the NATS arm on host processes (CX_FABRIC_ROWS_NATS_SERVER), no container runtime
	ports   []int // host: server i's client port (its cluster port is the next one)
}

// (c FkCluster) hpid: host mode, the process started under this name (0: none)
fn (c FkCluster) hpid(name string) int {
	return (os.read_file(os.join_path(c.root, 'pids', name)) or { '' }).trim_space().int()
}

// (c FkCluster) hstart: host mode, a process in the background under a name, its output in <name>.out
fn (c FkCluster) hstart(name string, cmd string) bool {
	r := os.execute('${cmd} >${c.root}/${name}.out 2>&1 & echo \$!')
	pid := r.output.trim_space().int()
	if pid <= 0 {
		return false
	}
	os.write_file(os.join_path(c.root, 'pids', name), '${pid}') or { return false }
	return true
}

// (c FkCluster) stop: the named server or client killed outright (a container's kill; SIGKILL on the host)
fn (c FkCluster) stop(name string) {
	if c.host {
		pid := c.hpid(name)
		if pid > 0 {
			os.execute('kill -9 ${pid} 2>/dev/null')
		}
	} else {
		fk('kill ${name}')
	}
}

fn (c FkCluster) running(name string) bool {
	if c.host {
		pid := c.hpid(name)
		return pid > 0 && os.execute('kill -0 ${pid} 2>/dev/null').exit_code == 0
	}
	return fk_running(name)
}

fn fk_docker() string {
	d := os.getenv('CX_FABRIC_ROWS_DOCKER')
	return if d != '' { d } else { 'docker' }
}

fn fk_image() string {
	i := os.getenv('CX_FABRIC_ROWS_KAFKA_IMAGE')
	return if i != '' { i } else { 'apache/kafka:4.3.1' }
}

fn fk(args string) os.Result {
	return os.execute('${fk_docker()} ${args} 2>&1')
}

// fk_home: the host's Kafka directory, the one holding bin/ and libs/ (CX_FABRIC_ROWS_KAFKA_HOME). Set, the arm
// runs on host processes — three brokers on loopback ports and the same Java client, on the JDK under
// CX_FABRIC_ROWS_KAFKA_JAVA_HOME (else `java` on PATH) — for a measuring box with no container runtime, and so that
// both sides of a row run on the same box's own kernel and disk. The brokers' memory is then their resident size.
fn fk_home() string {
	return os.getenv('CX_FABRIC_ROWS_KAFKA_HOME')
}

fn fk_java_env() string {
	h := os.getenv('CX_FABRIC_ROWS_KAFKA_JAVA_HOME')
	return if h != '' { 'JAVA_HOME=${h} ' } else { '' }
}

fn (c FkCluster) bootstrap() string {
	if c.host {
		return c.ports.map('127.0.0.1:${it}').join(',')
	}
	return c.brokers.map('${it}:9092').join(',')
}

fn (c FkCluster) topics(args string) os.Result {
	if c.host {
		return os.execute('${fk_java_env()}LOG_DIR=${c.root}/klog-tools ${fk_home()}/bin/kafka-topics.sh --bootstrap-server ${c.bootstrap()} ${args} 2>&1')
	}
	return fk('exec ${c.brokers[0]} /opt/kafka/bin/kafka-topics.sh --bootstrap-server ${c.bootstrap()} ${args}')
}

fn (mut c FkCluster) down() {
	if c.host {
		for n in c.clients {
			c.stop(n)
		}
		for n in c.brokers {
			c.stop(n)
		}
	} else {
		for n in c.clients {
			fk('rm -f ${n}')
		}
		for n in c.brokers {
			fk('rm -f ${n}')
		}
		fk('network rm ${c.nw}')
	}
	if os.getenv('CX_FABRIC_ROWS_KEEP') == '' {
		os.rmdir_all(c.root) or {}
	}
}

// fk_up: three fresh brokers and topic t of `groups` partitions, three copies
// each, every partition led and its three copies in sync
fn fk_up(tag string, groups int) !FkCluster {
	base := os.getenv('CX_FABRIC_ROWS_KAFKA_DIR')
	if base == '' {
		return error('CX_FABRIC_ROWS_KAFKA_DIR is not set')
	}
	nw := 'cxk-${tag}-${os.getpid()}'
	root := os.join_path(base, nw)
	os.rmdir_all(root) or {}
	os.mkdir_all(root)!
	mut c := FkCluster{
		root:  root
		nw:    nw
		fsync: os.getenv('CX_FABRIC_ROWS_KAFKA_FSYNC') == '1'
	}
	for i in 1 .. 4 {
		c.brokers << '${nw}-b${i}'
	}
	home := fk_home()
	if home != '' {
		// host: three broker processes of the Kafka under CX_FABRIC_ROWS_KAFKA_HOME on loopback ports, the same
		// settings as the containers' (KRaft, broker and controller in one, a log directory each under the run
		// directory, formatted with the same cluster id)
		c.host = true
		os.mkdir_all(os.join_path(root, 'pids'))!
		os.mkdir_all(os.join_path(root, 'conf'))!
		mut taken := []int{}
		for _ in 0 .. c.brokers.len {
			c.ports << fr_ports(mut taken)
		}
		hvoters := c.ports.map('${c.ports.index(it) + 1}@127.0.0.1:${it + 1}').join(',')
		for i, name in c.brokers {
			mut props := ['process.roles=broker,controller', 'node.id=${i + 1}',
				'listeners=PLAINTEXT://127.0.0.1:${c.ports[i]},CONTROLLER://127.0.0.1:${c.ports[i] + 1}',
				'advertised.listeners=PLAINTEXT://127.0.0.1:${c.ports[i]}',
				'controller.listener.names=CONTROLLER',
				'listener.security.protocol.map=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT',
				'inter.broker.listener.name=PLAINTEXT', 'controller.quorum.voters=${hvoters}',
				'offsets.topic.replication.factor=3', 'transaction.state.log.replication.factor=3',
				'transaction.state.log.min.isr=2', 'min.insync.replicas=2',
				'group.initial.rebalance.delay.ms=0', 'log.dirs=${root}/kb${i + 1}']
			if c.fsync {
				props << 'log.flush.interval.messages=1'
			}
			conf := os.join_path(root, 'conf', 'b${i + 1}.properties')
			os.write_file(conf, props.join('\n') + '\n')!
			pre := '${fk_java_env()}LOG_DIR=${root}/klog${i + 1} '
			f := os.execute('${pre}${home}/bin/kafka-storage.sh format -t MkU3OEVBNTcwNTJENDM2Qk -c ${conf} 2>&1')
			if f.exit_code != 0 || !c.hstart(name, '${pre}${home}/bin/kafka-server-start.sh ${conf}') {
				c.down()
				return error('broker ${i + 1}: ${f.output.limit(200)}')
			}
		}
	} else {
		fk('network rm ${nw}')
		r0 := fk('network create ${nw}')
		if r0.exit_code != 0 {
			return error('network: ${r0.output}')
		}
	}
	voters := c.brokers.map('${c.brokers.index(it) + 1}@${it}:9093').join(',')
	containers := if c.host { []string{} } else { c.brokers }
	for i, name in containers {
		mut env := ['KAFKA_NODE_ID=${i + 1}', 'KAFKA_PROCESS_ROLES=broker,controller',
			'KAFKA_LISTENERS=PLAINTEXT://:9092,CONTROLLER://:9093',
			'KAFKA_ADVERTISED_LISTENERS=PLAINTEXT://${name}:9092',
			'KAFKA_CONTROLLER_LISTENER_NAMES=CONTROLLER',
			'KAFKA_LISTENER_SECURITY_PROTOCOL_MAP=CONTROLLER:PLAINTEXT,PLAINTEXT:PLAINTEXT',
			'KAFKA_INTER_BROKER_LISTENER_NAME=PLAINTEXT', 'KAFKA_CONTROLLER_QUORUM_VOTERS=${voters}',
			'CLUSTER_ID=MkU3OEVBNTcwNTJENDM2Qk', 'KAFKA_OFFSETS_TOPIC_REPLICATION_FACTOR=3',
			'KAFKA_TRANSACTION_STATE_LOG_REPLICATION_FACTOR=3', 'KAFKA_TRANSACTION_STATE_LOG_MIN_ISR=2',
			'KAFKA_MIN_INSYNC_REPLICAS=2', 'KAFKA_GROUP_INITIAL_REBALANCE_DELAY_MS=0']
		if c.fsync {
			env << 'KAFKA_LOG_FLUSH_INTERVAL_MESSAGES=1'
		}
		r := fk('run -d --name ${name} --hostname ${name} --network ${nw} ' +
			env.map('-e ${it}').join(' ') + ' ${fk_image()}')
		if r.exit_code != 0 {
			c.down()
			return error('broker ${i + 1}: ${r.output.limit(200)}')
		}
	}
	mut made := false
	for _ in 0 .. 60 {
		if c.topics('--create --topic t --partitions ${groups} --replication-factor 3').exit_code == 0 {
			made = true
			break
		}
		time.sleep(2 * time.second)
	}
	if !made {
		c.down()
		return error('topic t was not created')
	}
	for _ in 0 .. 60 {
		if fk_leaders(c).len == groups && !c.topics('--describe --topic t --under-replicated-partitions').output.contains('Partition:') {
			return c
		}
		time.sleep(time.second)
	}
	c.down()
	return error('topic t did not come in sync')
}

// fk_leaders: partition -> the index (0..2) of the broker leading it
fn fk_leaders(c FkCluster) map[int]int {
	mut out := map[int]int{}
	for l in c.topics('--describe --topic t').output.split_into_lines() {
		if l.contains('Partition: ') && l.contains('Leader: ') {
			p := l.all_after('Partition: ').all_before('\t').trim_space().int()
			b := l.all_after('Leader: ').all_before('\t').trim_space().int()
			if b >= 1 {
				out[p] = b - 1
			}
		}
	}
	return out
}

// (mut c FkCluster) client: one client container running FabricRowsKafka
fn (mut c FkCluster) client(name string, args string) bool {
	n := '${c.nw}-${name}'
	c.clients << n
	arm := os.getenv('CX_FABRIC_ROWS_KAFKA_ARM')
	if c.host {
		jh := os.getenv('CX_FABRIC_ROWS_KAFKA_JAVA_HOME')
		java := if jh != '' { os.join_path(jh, 'bin', 'java') } else { 'java' }
		return c.hstart(n, '${java} -cp "${arm}:${fk_home()}/libs/*" FabricRowsKafka ${args}')
	}
	return fk('run -d --name ${n} --network ${c.nw} -v ${arm}:/arm:ro -v ${c.root}:${c.root} --entrypoint java ${fk_image()} -cp "/arm:/opt/kafka/libs/*" FabricRowsKafka ${args}').exit_code == 0
}

fn fk_running(name string) bool {
	return fk('inspect -f {{.State.Running}} ${name}').output.trim_space() == 'true'
}

// fk_mem_mb: the largest of the brokers' memory now (docker stats)
fn fk_mem_mb(c FkCluster) int {
	if c.host {
		// host: the largest of the servers' resident sizes now, read as the cx daemons' is (fr_rss_kb)
		mut h := 0
		for n in c.brokers {
			h = math.max(h, fr_rss_kb(c.hpid(n)) / 1024)
		}
		return h
	}
	mut m := 0.0
	for l in fk('stats --no-stream --format "{{.MemUsage}}" ${c.brokers.join(' ')}').output.split_into_lines() {
		v := l.all_before(' /').trim_space()
		x := if v.ends_with('GiB') {
			v.all_before('GiB').f64() * 1024
		} else if v.ends_with('MiB') {
			v.all_before('MiB').f64()
		} else {
			0.0
		}
		m = math.max(m, x)
	}
	return int(m)
}

// fk_wait: until the container ends (secs at most), the brokers' peak memory
// sampled meanwhile
fn fk_wait(c FkCluster, name string, secs int) int {
	mut peak := 0
	t0 := time.now()
	for c.running('${c.nw}-${name}') && time.since(t0) < time.Duration(secs) * time.second {
		peak = math.max(peak, fk_mem_mb(c))
		time.sleep(200 * time.millisecond)
	}
	return peak
}

fn (c FkCluster) cfg() string {
	image := if c.host { 'host' } else { fk_image() }
	return 'arm=kafka image=${image} fsync=${c.fsync}'
}

fn fk_load_row(groups int, pass int) {
	cc := fr_int_env('CX_FABRIC_ROWS_CLIENTS', 6)
	k := fr_int_env('CX_FABRIC_ROWS_K', 100)
	mut c := fk_up('l${groups}', groups) or {
		fr_row('[run part=load arm=kafka pass=${pass} nodes=3 groups=${groups} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	mut specs := []string{}
	for i in 0 .. cc {
		specs << 'l${i}:${i % groups}'
	}
	if !c.client('load', 'load ${c.bootstrap()} t ${c.root} ${k} 0 ${specs.join(' ')}') {
		fr_row('[run part=load ${c.cfg()} pass=${pass} nodes=3 groups=${groups} result=fail why="client did not start"]')
		return
	}
	peak := fk_wait(c, 'load', 300)
	s := fr_load_stats(c.root, cc, k)
	res := if s.ok { 'pass' } else { 'fail' }
	fr_row('[run part=load ${c.cfg()} pass=${pass} nodes=3 groups=${groups} clients=${cc} ${s.head()} lag-other-node=false ${s.tail()} broker-peak-mem-mb=${peak} result=${res}]')
}

fn fk_lhkill_row(pass int) {
	k := fr_int_env('CX_FABRIC_ROWS_FAULT_K', 150)
	mut c := fk_up('lh', 2) or {
		fr_row('[run part=leaseholder-kill arm=kafka pass=${pass} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	lead := fk_leaders(c)[0] or { -1 }
	if lead < 0 || !c.client('load', 'load ${c.bootstrap()} t ${c.root} ${k} 40 k0:0') {
		fr_row('[run part=leaseholder-kill ${c.cfg()} pass=${pass} result=fail why="no leader or client"]')
		return
	}
	if !fr_wait_file('${c.root}/pub.mark', '1', 120) {
		fr_row('[run part=leaseholder-kill ${c.cfg()} pass=${pass} result=fail why="no 40th answer"]')
		return
	}
	kill_ns := time.now().unix_nano()
	c.stop(c.brokers[lead])
	fk_wait(c, 'load', 300)
	ps := fr_pubs(os.read_file('${c.root}/pub0.log') or { '' })
	gs := fr_gots(os.read_file('${c.root}/obs0.log') or { '' })
	stats, ok := fr_lhkill_stats(ps, gs, k, kill_ns)
	res := if ok { 'pass' } else { 'fail' }
	fr_row('[run part=leaseholder-kill ${c.cfg()} broker-session-timeout-ms=9000 pass=${pass} nodes=3 groups=2 group=p0 killed-broker=${lead + 1} ${stats} result=${res}]')
}

fn fk_nodekill_row(pass int) {
	k := fr_int_env('CX_FABRIC_ROWS_FAULT_K', 150)
	mut c := fk_up('nk', 2) or {
		fr_row('[run part=node-kill arm=kafka pass=${pass} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	for n in 1 .. 3 {
		c.client('sub${n}', 'sub ${c.bootstrap()} t n0 ${k + 20} 6000 ${c.root} sub${n}')
		if !fr_wait_file('${c.root}/sub${n}.started', '1', 120) {
			fr_row('[run part=node-kill ${c.cfg()} pass=${pass} result=fail why="consumer ${n} did not attach"]')
			return
		}
	}
	// both consumers hold their assignment once the second's join has settled
	time.sleep(3 * time.second)
	if !c.client('load', 'load ${c.bootstrap()} t ${c.root} ${k} 40 n0:0') {
		fr_row('[run part=node-kill ${c.cfg()} pass=${pass} result=fail why="client did not start"]')
		return
	}
	if !fr_wait_file('${c.root}/pub.mark', '1', 120) {
		fr_row('[run part=node-kill ${c.cfg()} pass=${pass} result=fail why="no 40th answer"]')
		return
	}
	time.sleep(200 * time.millisecond)
	g1 := fr_gots(os.read_file('${c.root}/sub1.log') or { '' })
	g2 := fr_gots(os.read_file('${c.root}/sub2.log') or { '' })
	holder := if g1.len >= g2.len { 1 } else { 2 }
	kill_ns := time.now().unix_nano()
	c.stop('${c.nw}-sub${holder}')
	fk_wait(c, 'load', 300)
	fk_wait(c, 'sub${3 - holder}', 300)
	hs := fr_gots(os.read_file('${c.root}/sub${holder}.log') or { '' })
	ss := fr_gots(os.read_file('${c.root}/sub${3 - holder}.log') or { '' })
	ps := fr_pubs(os.read_file('${c.root}/pub0.log') or { '' })
	gs := fr_gots(os.read_file('${c.root}/obs0.log') or { '' })
	stats, res := fr_nodekill_stats(hs, ss, ps, gs, k, kill_ns)
	fr_row('[run part=node-kill ${c.cfg()} consumer-session-timeout-ms=45000 pass=${pass} nodes=3 groups=2 killed-consumer=${holder} ${stats} result=${res}]')
}

// The NATS arm (the owner's ruling of 11-01, FABRIC-BAR-1: cx-platform-fabric#5 is held to Kafka AND to NATS
// JetStream on the same shapes; NATS core is a reference line), run when CX_FABRIC_ROWS_ARM=nats (JetStream) or
// nats-core: three NATS servers (one cluster, JetStream on each) as containers of the official image on a network of
// their own, fresh for every run as the cx clusters are; a group is a stream of three replicas (file storage), a cx
// stream a subject of it, every publish acknowledged by the stream (stored by a majority of its replicas) before the
// next, a lost answer retried under the same Nats-Msg-Id (the stream keeps one copy). The clients are
// fabric_rows_nats/FabricRowsNats.java, the NATS client protocol with no library, run in a JDK image on the servers'
// network and writing the cx clients' lines into the run directory, so the rows above read every arm. NATS clients
// publish through any server: there is no front node, so a NATS load row is one per group count, nodes=3 naming the
// servers. JetStream's default does not flush each message (sync_interval 2 min; it counts on the replicas);
// CX_FABRIC_ROWS_NATS_FSYNC=1 sets sync_interval: always. The leaseholder kill is the stream leader's server killed;
// the node kill the pinned puller of a durable consumer (a priority group with the pinned-client policy: one consumer
// holds the deliveries, as a Kafka partition's does), at NATS's default pin timeout, which the row names.
// CX_FABRIC_ROWS_NATS_IMAGE (nats:2.12), CX_FABRIC_ROWS_NATS_JDK (eclipse-temurin:21-jdk), CX_FABRIC_ROWS_NATS_ARM
// (the compiled client's directory), CX_FABRIC_ROWS_NATS_DIR (the run directories, a path the container runtime
// mounts).

fn nt_image() string {
	i := os.getenv('CX_FABRIC_ROWS_NATS_IMAGE')
	return if i != '' { i } else { 'nats:2.12' }
}

fn nt_jdk() string {
	i := os.getenv('CX_FABRIC_ROWS_NATS_JDK')
	return if i != '' { i } else { 'eclipse-temurin:21-jdk' }
}

// nt_host: the host's nats-server binary (CX_FABRIC_ROWS_NATS_SERVER). Set, the arm runs on host processes — three
// nats-server processes on loopback ports (JetStream on each, one cluster, a store directory each under the run
// directory) and the same Java client run by the host's JDK (CX_FABRIC_ROWS_NATS_JAVA_HOME, else `java` on PATH) —
// for a measuring box with no container runtime, and so that both sides of a row run on the same box's own kernel
// and disk. The servers' memory is then their resident size, read as the cx daemons' is.
fn nt_host() string {
	return os.getenv('CX_FABRIC_ROWS_NATS_SERVER')
}

fn nt_java_bin() string {
	h := os.getenv('CX_FABRIC_ROWS_NATS_JAVA_HOME')
	return if h != '' { os.join_path(h, 'bin', 'java') } else { 'java' }
}

fn nt_servers(c FkCluster) string {
	if c.host {
		return c.ports.map('127.0.0.1:${it}').join(',')
	}
	return c.brokers.map('${it}:4222').join(',')
}

// nt_java: one run of the client to its end (setup, leader)
fn nt_java(c FkCluster, args string) os.Result {
	arm := os.getenv('CX_FABRIC_ROWS_NATS_ARM')
	if c.host {
		return os.execute('${nt_java_bin()} -cp ${arm} FabricRowsNats ${args} 2>&1')
	}
	return fk('run --rm --network ${c.nw} -v ${arm}:/arm:ro -v ${c.root}:${c.root} ${nt_jdk()} java -cp /arm FabricRowsNats ${args}')
}

// (mut c FkCluster) nt_client: one client container running FabricRowsNats in the background
fn (mut c FkCluster) nt_client(name string, args string) bool {
	n := '${c.nw}-${name}'
	c.clients << n
	arm := os.getenv('CX_FABRIC_ROWS_NATS_ARM')
	if c.host {
		return c.hstart(n, '${nt_java_bin()} -cp ${arm} FabricRowsNats ${args}')
	}
	return fk('run -d --name ${n} --network ${c.nw} -v ${arm}:/arm:ro -v ${c.root}:${c.root} ${nt_jdk()} java -cp /arm FabricRowsNats ${args}').exit_code == 0
}

// nt_up: three fresh servers and `groups` streams of three replicas, each led and its replicas current; with
// durable, the consumer the node kill reads
fn nt_up(tag string, groups int, durable bool) !FkCluster {
	base := os.getenv('CX_FABRIC_ROWS_NATS_DIR')
	if base == '' {
		return error('CX_FABRIC_ROWS_NATS_DIR is not set')
	}
	nw := 'cxn-${tag}-${os.getpid()}'
	root := os.join_path(base, nw)
	os.rmdir_all(root) or {}
	os.mkdir_all(os.join_path(root, 'conf'))!
	mut c := FkCluster{
		root:  root
		nw:    nw
		fsync: os.getenv('CX_FABRIC_ROWS_NATS_FSYNC') == '1'
	}
	for i in 1 .. 4 {
		c.brokers << '${nw}-n${i}'
	}
	sync := if c.fsync { ', sync_interval: always' } else { '' }
	if nt_host() != '' {
		c.host = true
		os.mkdir_all(os.join_path(root, 'pids'))!
		mut taken := []int{}
		for _ in 0 .. c.brokers.len {
			c.ports << fr_ports(mut taken)
		}
		hroutes := c.ports.map('nats://127.0.0.1:${it + 1}').join(', ')
		for i, name in c.brokers {
			conf := os.join_path(root, 'conf', 'n${i + 1}.conf')
			os.write_file(conf, 'server_name: n${i + 1}\nlisten: 127.0.0.1:${c.ports[i]}\njetstream { store_dir: "${root}/js${i + 1}"${sync} }\ncluster { name: c, listen: 127.0.0.1:${c.ports[i] + 1}, routes: [${hroutes}] }\n')!
			if !c.hstart(name, '${nt_host()} -c ${conf}') {
				c.down()
				return error('server ${i + 1} did not start')
			}
		}
	} else {
		fk('network rm ${nw}')
		r0 := fk('network create ${nw}')
		if r0.exit_code != 0 {
			return error('network: ${r0.output}')
		}
		routes := c.brokers.map('nats://${it}:6222').join(', ')
		for i in 0 .. c.brokers.len {
			os.write_file(os.join_path(root, 'conf', 'n${i + 1}.conf'), 'server_name: n${i + 1}\nlisten: 0.0.0.0:4222\njetstream { store_dir: "/data/js"${sync} }\ncluster { name: c, listen: 0.0.0.0:6222, routes: [${routes}] }\n')!
		}
		for i, name in c.brokers {
			// the configuration directory is mounted at /conf: the server does not open it at the run directory's own path
			r := fk('run -d --name ${name} --hostname ${name} --network ${nw} -v ${root}/conf:/conf:ro ${nt_image()} -c /conf/n${i + 1}.conf')
			if r.exit_code != 0 {
				c.down()
				return error('server ${i + 1}: ${r.output.limit(200)}')
			}
		}
	}
	d := if durable { '1' } else { '0' }
	r := nt_java(c, 'setup ${nt_servers(c)} ${groups} ${d}')
	if r.exit_code != 0 || !r.output.contains('ok') {
		c.down()
		return error('setup: ${r.output.limit(300)}')
	}
	return c
}

// nt_leader: the index (0..2) of the server leading the stream
fn nt_leader(c FkCluster, stream string) int {
	out := nt_java(c, 'leader ${nt_servers(c)} ${stream}').output.trim_space().split_into_lines()
	if out.len == 0 {
		return -1
	}
	l := out[out.len - 1].trim_space()
	return if l.len == 2 && l[0] == `n` { l[1..].int() - 1 } else { -1 }
}

fn (c FkCluster) nt_cfg(core bool) string {
	image := if c.host { 'host' } else { nt_image() }
	return if core {
		'arm=nats-core image=${image}'
	} else {
		'arm=nats image=${image} fsync=${c.fsync}'
	}
}

fn nt_load_row(groups int, pass int, core bool) {
	cc := fr_int_env('CX_FABRIC_ROWS_CLIENTS', 6)
	k := fr_int_env('CX_FABRIC_ROWS_K', 100)
	arm := if core { 'nats-core' } else { 'nats' }
	mut c := nt_up('l${groups}', groups, false) or {
		fr_row('[run part=load arm=${arm} pass=${pass} nodes=3 groups=${groups} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	mut specs := []string{}
	for i in 0 .. cc {
		specs << 'l${i}:${i % groups}'
	}
	mode := if core { 'core' } else { 'js' }
	if !c.nt_client('load', 'load ${nt_servers(c)} ${mode} ${c.root} ${k} 0 ${specs.join(' ')}') {
		fr_row('[run part=load ${c.nt_cfg(core)} pass=${pass} nodes=3 groups=${groups} result=fail why="client did not start"]')
		return
	}
	peak := fk_wait(c, 'load', 300)
	s := fr_load_stats(c.root, cc, k)
	res := if s.ok { 'pass' } else { 'fail' }
	fr_row('[run part=load ${c.nt_cfg(core)} pass=${pass} nodes=3 groups=${groups} clients=${cc} ${s.head()} lag-other-node=false ${s.tail()} server-peak-mem-mb=${peak} result=${res}]')
}

fn nt_lhkill_row(pass int) {
	// NATS answers a publish in about a millisecond: 150 publishes end before a kill lands, so its fault runs
	// publish CX_FABRIC_ROWS_NATS_FAULT_K events (3000) for the kill to fall inside them; the row names the count
	k := fr_int_env('CX_FABRIC_ROWS_NATS_FAULT_K', 3000)
	mut c := nt_up('lh', 2, false) or {
		fr_row('[run part=leaseholder-kill arm=nats pass=${pass} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	lead := nt_leader(c, 'G0')
	if lead < 0 || !c.nt_client('load', 'load ${nt_servers(c)} js ${c.root} ${k} 40 k0:0') {
		fr_row('[run part=leaseholder-kill ${c.nt_cfg(false)} pass=${pass} result=fail why="no leader or client"]')
		return
	}
	if !fr_wait_file('${c.root}/pub.mark', '1', 120) {
		fr_row('[run part=leaseholder-kill ${c.nt_cfg(false)} pass=${pass} result=fail why="no 40th answer"]')
		return
	}
	kill_ns := time.now().unix_nano()
	c.stop(c.brokers[lead])
	fk_wait(c, 'load', 300)
	ps := fr_pubs(os.read_file('${c.root}/pub0.log') or { '' })
	gs := fr_gots(os.read_file('${c.root}/obs0.log') or { '' })
	stats, ok := fr_lhkill_stats(ps, gs, k, kill_ns)
	res := if ok { 'pass' } else { 'fail' }
	fr_row('[run part=leaseholder-kill ${c.nt_cfg(false)} pass=${pass} nodes=3 groups=2 group=G0 killed-server=${lead + 1} ${stats} result=${res}]')
}

fn nt_nodekill_row(pass int) {
	// NATS answers a publish in about a millisecond: 150 publishes end before a kill lands, so its fault runs
	// publish CX_FABRIC_ROWS_NATS_FAULT_K events (3000) for the kill to fall inside them; the row names the count
	k := fr_int_env('CX_FABRIC_ROWS_NATS_FAULT_K', 3000)
	mut c := nt_up('nk', 2, true) or {
		fr_row('[run part=node-kill arm=nats pass=${pass} result=fail why="${err.msg().replace('"', "'").limit(300)}"]')
		return
	}
	defer {
		c.down()
	}
	for n in 1 .. 3 {
		c.nt_client('sub${n}', 'sub ${nt_servers(c)} n0 ${k + 20} 6000 ${c.root} sub${n}')
		if !fr_wait_file('${c.root}/sub${n}.started', '1', 120) {
			fr_row('[run part=node-kill ${c.nt_cfg(false)} pass=${pass} result=fail why="consumer ${n} did not attach"]')
			return
		}
	}
	time.sleep(3 * time.second)
	if !c.nt_client('load', 'load ${nt_servers(c)} js ${c.root} ${k} 40 n0:0') {
		fr_row('[run part=node-kill ${c.nt_cfg(false)} pass=${pass} result=fail why="client did not start"]')
		return
	}
	if !fr_wait_file('${c.root}/pub.mark', '1', 120) {
		fr_row('[run part=node-kill ${c.nt_cfg(false)} pass=${pass} result=fail why="no 40th answer"]')
		return
	}
	time.sleep(200 * time.millisecond)
	g1 := fr_gots(os.read_file('${c.root}/sub1.log') or { '' })
	g2 := fr_gots(os.read_file('${c.root}/sub2.log') or { '' })
	holder := if g1.len >= g2.len { 1 } else { 2 }
	kill_ns := time.now().unix_nano()
	c.stop('${c.nw}-sub${holder}')
	fk_wait(c, 'load', 300)
	fk_wait(c, 'sub${3 - holder}', 400)
	hs := fr_gots(os.read_file('${c.root}/sub${holder}.log') or { '' })
	ss := fr_gots(os.read_file('${c.root}/sub${3 - holder}.log') or { '' })
	ps := fr_pubs(os.read_file('${c.root}/pub0.log') or { '' })
	gs := fr_gots(os.read_file('${c.root}/obs0.log') or { '' })
	stats, res := fr_nodekill_stats(hs, ss, ps, gs, k, kill_ns)
	fr_row('[run part=node-kill ${c.nt_cfg(false)} pin-timeout-ms=120000 pass=${pass} nodes=3 groups=2 killed-consumer=${holder} ${stats} result=${res}]')
}

fn test_fabric_rows() {
	if bar := os.getenv_opt('CX_FABRIC_ROWS_BAR') {
		// grade a rows file of every arm against the bar (fr_bar)
		rows := os.read_file(bar) or { panic('CX_FABRIC_ROWS_BAR: cannot read ${bar}') }
		for l in fr_bar(rows, fr_int_env('CX_FABRIC_ROWS_BAR_RUNS', 5)) {
			fr_row(l)
		}
		return
	}
	if !fr_on() {
		return
	}
	kafka := os.getenv('CX_FABRIC_ROWS_ARM') == 'kafka'
	nats_core := os.getenv('CX_FABRIC_ROWS_ARM') == 'nats-core'
	nats := os.getenv('CX_FABRIC_ROWS_ARM') == 'nats' || nats_core
	passes := fr_int_env('CX_FABRIC_ROWS_PASSES', 3)
	parts := os.getenv('CX_FABRIC_ROWS_PARTS')
	want := if parts == '' { ['load', 'leaseholder-kill', 'node-kill'] } else { parts.split(',') }
	shape_env := os.getenv('CX_FABRIC_ROWS_SHAPES')
	shape_s := if shape_env != '' {
		shape_env
	} else if kafka || nats {
		'3x1 3x2 3x4'
	} else {
		'1x1 1x2 1x4 2x1 2x2 2x4 3x1 3x2 3x4'
	}
	shapes := shape_s.split(' ')
	for pass in 1 .. passes + 1 {
		if 'load' in want {
			for sh in shapes {
				if kafka {
					fk_load_row(sh.all_after('x').int(), pass)
				} else if nats {
					nt_load_row(sh.all_after('x').int(), pass, nats_core)
				} else {
					fr_load_row(sh.all_before('x').int(), sh.all_after('x').int(), pass)
				}
			}
		}
		if 'leaseholder-kill' in want && !nats_core {
			if kafka {
				fk_lhkill_row(pass)
			} else if nats {
				nt_lhkill_row(pass)
			} else {
				fr_lhkill_row(pass)
			}
		}
		if 'node-kill' in want && !nats_core {
			if kafka {
				fk_nodekill_row(pass)
			} else if nats {
				nt_nodekill_row(pass)
			} else {
				fr_nodekill_row(pass)
			}
		}
	}
}

// The bar (cx-platform-fabric#5, the owner's of 11-01): cx equal or better
// than both Kafka (three brokers) and NATS JetStream (a durable, replicated
// stream), each flushed, on the same shapes — publishes per second, publish
// p50 and p99, the failover pauses, nothing lost or doubled, and memory; both
// at their defaults (unflushed) and NATS core are reference lines, not bars
// (RULING (OPERATOR) F5-DEFAULTS = (c), 16:24 ET 11-29); five runs each. CX_FABRIC_ROWS_BAR=<rows file> grades a file of
// rows of every arm and writes one [bar …] line per item and a last one.

fn frb_row(arm string, part string, pass int, groups int, kv string) string {
	a := if arm == '' { '' } else { ' ${arm}' }
	return '[run part=${part}${a} pass=${pass} nodes=3 groups=${groups} ${kv} result=pass]'
}

// five passes of every arm at 3 nodes x 1 group, cx ahead of every bar arm
// on every item unless `cx_load` / `cx_lh` / `cx_nk` say otherwise
fn frb_rows(passes int, cx_load string, cx_lh string, cx_nk string) string {
	mut rows := []string{}
	refs := {
		'arm=kafka image=k fsync=true':  'publishes-per-s=500.0 publish-p50-ms=9.0 publish-p99-ms=25.0 lost=0 doubled=0 broker-peak-mem-mb=330'
		'arm=kafka image=k fsync=false': 'publishes-per-s=800.0 publish-p50-ms=5.5 publish-p99-ms=20.0 lost=0 doubled=0 broker-peak-mem-mb=320'
		'arm=nats image=n fsync=true':   'publishes-per-s=1850.0 publish-p50-ms=3.0 publish-p99-ms=5.0 lost=0 doubled=0 server-peak-mem-mb=8'
		'arm=nats image=n fsync=false':  'publishes-per-s=8000.0 publish-p50-ms=0.5 publish-p99-ms=4.0 lost=0 doubled=0 server-peak-mem-mb=8'
		'arm=nats-core image=n':         'publishes-per-s=15000.0 publish-p50-ms=0.2 publish-p99-ms=2.5 lost=0 doubled=0 server-peak-mem-mb=7'
	}
	for p in 1 .. passes + 1 {
		rows << frb_row('', 'load', p, 1, cx_load)
		rows << '[run part=leaseholder-kill pass=${p} nodes=3 groups=2 group=g1 killed-store=1 ${cx_lh} result=pass]'
		rows << '[run part=node-kill pass=${p} nodes=3 groups=2 killed-node=1 ${cx_nk} result=pass]'
		for arm, kv in refs {
			rows << frb_row(arm, 'load', p, 1, kv)
			if !arm.starts_with('arm=nats-core') {
				rows << '[run part=leaseholder-kill ${arm} pass=${p} nodes=3 groups=2 publishes=150 publish-gap-ms=4200 lost=0 doubled=0 result=pass]'
				rows << '[run part=node-kill ${arm} pass=${p} nodes=3 groups=2 kill-to-survivor-first-ms=46600 lost=0 doubled=0 result=pass]'
			}
		}
	}
	return rows.join('\n')
}

const frb_cx_load = 'publishes-per-s=9000.0 publish-p50-ms=0.4 publish-p99-ms=3.0 lost=0 doubled=0 store-peak-rss-mb=4 fabric-peak-rss-mb=3'
const frb_cx_lh = 'publishes=150 publish-gap-ms=600 lost=0 doubled=0'
const frb_cx_nk = 'kill-to-survivor-first-ms=3100 lost=0 doubled=0'

fn frb_item(lines []string, item string) string {
	for l in lines {
		if l.starts_with('[bar item=${item} ') {
			return l
		}
	}
	return ''
}

fn test_the_bar_is_met_only_when_cx_is_at_or_better_than_every_bar_arm_on_every_item() {
	met := fr_bar(frb_rows(5, frb_cx_load, frb_cx_lh, frb_cx_nk), 5)
	for item in fr_bar_items {
		assert frb_item(met, item).contains('result=met'), '${item}: ${met}'
	}
	assert met.last() == '[bar result=met]', met.last()
	// each item, one at a time, behind one bar arm: that item and the bar are not met
	cases := {
		'publishes-per-s':           [frb_cx_load.replace('publishes-per-s=9000.0', 'publishes-per-s=1200.0'), frb_cx_lh, frb_cx_nk]
		'publish-p50-ms':            [frb_cx_load.replace('publish-p50-ms=0.4', 'publish-p50-ms=4.5'), frb_cx_lh, frb_cx_nk]
		'publish-p99-ms':            [frb_cx_load.replace('publish-p99-ms=3.0', 'publish-p99-ms=15.0'), frb_cx_lh, frb_cx_nk]
		'leaseholder-kill-pause-ms': [frb_cx_load, frb_cx_lh.replace('publish-gap-ms=600', 'publish-gap-ms=5000'), frb_cx_nk]
		'node-kill-handover-ms':     [frb_cx_load, frb_cx_lh, frb_cx_nk.replace('=3100', '=50000')]
		'lost-doubled':              [frb_cx_load.replace('doubled=0', 'doubled=1'), frb_cx_lh, frb_cx_nk]
		'peak-memory-mb':            [frb_cx_load.replace('store-peak-rss-mb=4', 'store-peak-rss-mb=44'), frb_cx_lh, frb_cx_nk]
	}
	for item, cx in cases {
		got := fr_bar(frb_rows(5, cx[0], cx[1], cx[2]), 5)
		assert frb_item(got, item).contains('result=not-met'), '${item}: ${got}'
		for other in fr_bar_items {
			if other != item {
				assert frb_item(got, other).contains('result=met'), '${item} moved ${other}: ${got}'
			}
		}
		assert got.last() == '[bar result=not-met]', '${item}: ${got.last()}'
	}
}

fn test_nats_core_is_a_reference_line_not_a_bar() {
	// cx behind NATS core (15,000/s) but ahead of every bar arm: met
	got := fr_bar(frb_rows(5, frb_cx_load.replace('publishes-per-s=9000.0', 'publishes-per-s=9500.0'), frb_cx_lh, frb_cx_nk), 5)
	assert frb_item(got, 'publishes-per-s').contains('result=met'), got.str()
	assert frb_item(got, 'publishes-per-s').contains('nats-core='), 'the reference line is shown'
}

// RULING (OPERATOR) F5-DEFAULTS = (c), 16:24 ET 11-29: the Kafka and JetStream
// DEFAULTS (unflushed) arms are reference lines, shown on every [bar …] line and
// not graded; the bar is the flushed arms. cx's group log is always flushed
// (store's decision 95 (a)), so an unflushed arm is not its peer. In frb_rows
// nats at its defaults reads 8000/s, p50 0.5 ms, p99 4.0 ms: cx behind it on
// those three and ahead of every flushed arm meets the bar.
fn test_the_defaults_arms_are_reference_lines_not_bars() {
	behind := frb_cx_load.replace('publishes-per-s=9000.0', 'publishes-per-s=2000.0').replace('publish-p50-ms=0.4',
		'publish-p50-ms=2.7').replace('publish-p99-ms=3.0', 'publish-p99-ms=4.9')
	got := fr_bar(frb_rows(5, behind, frb_cx_lh, frb_cx_nk), 5)
	for item in ['publishes-per-s', 'publish-p50-ms', 'publish-p99-ms'] {
		assert frb_item(got, item).contains('result=met'), '${item}: ${got}'
		// both defaults arms are still shown beside the flushed ones
		assert frb_item(got, item).contains(' kafka=g1:'), '${item}: ${got}'
		assert frb_item(got, item).contains(' nats=g1:'), '${item}: ${got}'
	}
	assert got.last() == '[bar result=met]', got.last()
	// with no defaults rows at all the bar is still graded (a reference line is never short)
	no_defaults := frb_rows(5, frb_cx_load, frb_cx_lh, frb_cx_nk).split('\n').filter(!it.contains(' fsync=false ')).join('\n')
	assert fr_bar(no_defaults, 5).last() == '[bar result=met]', fr_bar(no_defaults, 5).str()
	// behind a flushed arm is still not met: nats flushed reads 1850/s
	slow := fr_bar(frb_rows(5, behind.replace('publishes-per-s=2000.0', 'publishes-per-s=1700.0'), frb_cx_lh,
		frb_cx_nk), 5)
	assert frb_item(slow, 'publishes-per-s').contains('result=not-met'), slow.str()
}

// RULING (OPERATOR) F5-GRADE = (b), 11:02 ET 11-29: the close is graded cx no
// worse than the peer by more than 2 % on time items (a rate counts as time
// per publish) and 5 % on peak memory. The nearest bar arm in frb_rows on each
// item: nats flushed at 1850/s, p50 3.0 ms, p99 5.0 ms, 8 MB (the defaults arms
// are reference lines, F5-DEFAULTS (c)); every arm at 4200 ms
// leaseholder-kill pause and 46600 ms node-kill handover.
fn test_the_bar_allows_2_pct_on_time_items_and_5_pct_on_peak_memory() {
	cases := {
		'publishes-per-s':           [frb_cx_load.replace('publishes-per-s=9000.0', 'publishes-per-s=1820.0'),
			frb_cx_load.replace('publishes-per-s=9000.0', 'publishes-per-s=1800.0'), frb_cx_lh, frb_cx_lh, frb_cx_nk, frb_cx_nk]
		'publish-p50-ms':            [frb_cx_load.replace('publish-p50-ms=0.4', 'publish-p50-ms=3.05'),
			frb_cx_load.replace('publish-p50-ms=0.4', 'publish-p50-ms=3.1'), frb_cx_lh, frb_cx_lh, frb_cx_nk, frb_cx_nk]
		'publish-p99-ms':            [frb_cx_load.replace('publish-p99-ms=3.0', 'publish-p99-ms=5.08'),
			frb_cx_load.replace('publish-p99-ms=3.0', 'publish-p99-ms=5.2'), frb_cx_lh, frb_cx_lh, frb_cx_nk, frb_cx_nk]
		'leaseholder-kill-pause-ms': [frb_cx_load, frb_cx_load, frb_cx_lh.replace('publish-gap-ms=600', 'publish-gap-ms=4280'),
			frb_cx_lh.replace('publish-gap-ms=600', 'publish-gap-ms=4300'), frb_cx_nk, frb_cx_nk]
		'node-kill-handover-ms':     [frb_cx_load, frb_cx_load, frb_cx_lh, frb_cx_lh, frb_cx_nk.replace('=3100', '=47500'),
			frb_cx_nk.replace('=3100', '=47600')]
		'peak-memory-mb':            [frb_cx_load.replace('fabric-peak-rss-mb=3', 'fabric-peak-rss-mb=4.3'),
			frb_cx_load.replace('fabric-peak-rss-mb=3', 'fabric-peak-rss-mb=4.5'), frb_cx_lh, frb_cx_lh, frb_cx_nk, frb_cx_nk]
	}
	for item, cx in cases {
		within := fr_bar(frb_rows(5, cx[0], cx[2], cx[4]), 5)
		assert frb_item(within, item).contains('result=met'), '${item} within the tolerance: ${within}'
		assert within.last() == '[bar result=met]', '${item}: ${within.last()}'
		past := fr_bar(frb_rows(5, cx[1], cx[3], cx[5]), 5)
		assert frb_item(past, item).contains('result=not-met'), '${item} past the tolerance: ${past}'
		assert past.last() == '[bar result=not-met]', '${item}: ${past.last()}'
	}
	// the [bar …] line says the tolerance it graded with
	got := fr_bar(frb_rows(5, frb_cx_load, frb_cx_lh, frb_cx_nk), 5)
	assert frb_item(got, 'publish-p50-ms').contains(' within=2% '), got.str()
	assert frb_item(got, 'peak-memory-mb').contains(' within=5% '), got.str()
}

// A node-kill run whose kill fell after the holder had delivered every event
// (box-p 12:13 ET 11-29, the native kit: 150 events done inside the 200 ms
// before the kill) measured no handover: it is void — no failure of cx, no
// handover number — while a run that left events undelivered still fails.
const frb_void_nk = 'publishes=150 errors=0 holder-delivered=150 survivor-delivered=0 delivered-again=0 undelivered=0 delivery-gap-ms=-1 kill-to-survivor-first-ms=-1 lost=0 doubled=0'

fn test_a_node_kill_after_the_last_delivery_is_void_not_a_failure() {
	mut hs := []FrGot{}
	mut ps := []FrPub{}
	for i in 0 .. 5 {
		hs << FrGot{
			seq: i + 1
			tag: 't${i}'
			t:   i64(1000 + i)
		}
		ps << FrPub{
			tag: 't${i}'
		}
	}
	stats, res := fr_nodekill_stats(hs, []FrGot{}, ps, hs, 5, 2000)
	assert res == 'void', stats
	_, res2 := fr_nodekill_stats(hs[..3], []FrGot{}, ps, hs, 5, 2000)
	assert res2 == 'fail', 'two events never reached a consumer'
	// rows written as result=fail before this rule are read the same way
	base := frb_rows(5, frb_cx_load, frb_cx_lh, frb_cx_nk)
	mut voids := []string{}
	for p in 1 .. 6 {
		voids << '[run part=node-kill pass=${p} nodes=3 groups=2 killed-node=1 ${frb_void_nk} result=fail]'
		voids << '[run part=node-kill pass=${p} nodes=3 groups=2 killed-node=2 ${frb_void_nk} result=void]'
	}
	got := fr_bar(base + '\n' + voids.join('\n'), 5)
	assert frb_item(got, 'lost-doubled').contains('result=met'), got.str()
	assert frb_item(got, 'node-kill-handover-ms').contains('cx=kill:3100.0'), got.str()
	assert got.last() == '[bar result=met]', got.last()
	// only void node-kill runs: the handover is short, never met
	only := base.split('\n').filter(!(it.contains('part=node-kill') && !it.contains(' arm='))).join('\n') + '\n' +
		voids.join('\n')
	assert frb_item(fr_bar(only, 5), 'node-kill-handover-ms').contains('result=short')
	// a failed run that left events undelivered still counts against cx
	bad := '[run part=node-kill pass=1 nodes=3 groups=2 killed-node=1 ${frb_void_nk.replace('undelivered=0', 'undelivered=2')} result=fail]'
	assert frb_item(fr_bar(base + '\n' + bad, 5), 'lost-doubled').contains('result=not-met')
}

fn test_fewer_runs_than_the_bar_names_are_not_graded() {
	got := fr_bar(frb_rows(3, frb_cx_load, frb_cx_lh, frb_cx_nk), 5)
	assert got.last() == '[bar result=short]', got.last()
	// an arm with no rows at all is short, never met by default
	no_nats := frb_rows(5, frb_cx_load, frb_cx_lh, frb_cx_nk).split('\n').filter(!it.contains('arm=nats image=n fsync=true')).join('\n')
	assert fr_bar(no_nats, 5).last() == '[bar result=short]'
}

// fr_bar_items — the bar's items, in the order the [bar …] lines are written
const fr_bar_items = ['publishes-per-s', 'publish-p50-ms', 'publish-p99-ms', 'leaseholder-kill-pause-ms',
	'node-kill-handover-ms', 'lost-doubled', 'peak-memory-mb']

// fr_bar_tol — how far behind the nearest bar arm cx may read on an item and
// still meet it: RULING (OPERATOR) F5-GRADE = (b), 11:02 ET 11-29 — 2 % on the
// time items (publishes per second read as time per publish), 5 % on peak memory
fn fr_bar_tol(item string) f64 {
	return if item == 'peak-memory-mb' { 0.05 } else { 0.02 }
}

// the arms the bar holds cx to — the flushed ones — and the reference lines shown
// beside them, never graded: Kafka and JetStream at their defaults (unflushed;
// RULING (OPERATOR) F5-DEFAULTS = (c), 16:24 ET 11-29) and NATS core
const fr_bar_arms = ['kafka-flushed', 'nats-flushed']
const fr_bar_refs = ['kafka', 'nats', 'nats-core']
const fr_bar_cx_arms = ['cx', 'kafka-flushed', 'kafka', 'nats-flushed', 'nats']
const fr_bar_all_arms = ['cx', 'kafka-flushed', 'kafka', 'nats-flushed', 'nats', 'nats-core']

// fr_row_attrs — a row's attributes (a quoted value keeps its spaces)
fn fr_row_attrs(line string) map[string]string {
	mut m := map[string]string{}
	s := line.trim_space().trim_left('[').trim_right(']')
	mut i := 0
	for i < s.len {
		for i < s.len && s[i] == ` ` {
			i++
		}
		st := i
		for i < s.len && s[i] != ` ` && s[i] != `=` {
			i++
		}
		key := s[st..i]
		if i >= s.len || s[i] != `=` {
			continue
		}
		i++
		mut val := ''
		if i < s.len && s[i] == `"` {
			i++
			vs := i
			for i < s.len && s[i] != `"` {
				i++
			}
			val = s[vs..i]
			i++
		} else {
			vs := i
			for i < s.len && s[i] != ` ` {
				i++
			}
			val = s[vs..i]
		}
		m[key] = val
	}
	return m
}

// fr_row_void — a node-kill run that measured no handover (fr_nodekill_stats:
// the holder delivered every event before the kill), also when written as
// result=fail before that rule: the grade leaves it out
fn fr_row_void(a map[string]string) bool {
	if (a['part'] or { '' }) != 'node-kill' {
		return false
	}
	r := a['result'] or { '' }
	if r == 'void' {
		return true
	}
	return r == 'fail' && (a['survivor-delivered'] or { '' }) == '0' && (a['undelivered'] or { '' }) == '0'
		&& (a['errors'] or { '' }) == '0' && (a['lost'] or { '' }) == '0' && (a['doubled'] or { '' }) == '0'
}

// fr_row_arm — the arm a row belongs to: cx, one of fr_bar_arms, or one of fr_bar_refs
fn fr_row_arm(a map[string]string) string {
	arm := a['arm'] or { '' }
	return match arm {
		'' { 'cx' }
		'kafka', 'nats' { if (a['fsync'] or { '' }) == 'true' { '${arm}-flushed' } else { arm } }
		else { arm }
	}
}

struct FrBarCell {
mut:
	xs []f64
}

// fr_bar grades rows of every arm against the bar (see the cases above):
// for each item and shape, the median over the runs of cx against the median
// of each bar arm; met when cx is no worse than every bar arm in every shape
// by more than the item's tolerance (fr_bar_tol), short when cx or a bar arm has fewer than `runs` runs of a shape
fn fr_bar(rows string, runs int) []string {
	// item -> shape -> arm -> values
	mut v := map[string]map[string]map[string]FrBarCell{}
	mut lostdbl := map[string]f64{}
	mut seen := map[string]bool{}
	for line in rows.split_into_lines() {
		if !line.trim_space().starts_with('[run ') {
			continue
		}
		a := fr_row_attrs(line)
		if fr_row_void(a) {
			continue
		}
		arm := fr_row_arm(a)
		part := a['part'] or { '' }
		if (a['result'] or { '' }) == 'fail' && arm == 'cx' {
			lostdbl[arm] = lostdbl[arm] + 1
		}
		if 'lost' in a || 'doubled' in a {
			lostdbl[arm] = lostdbl[arm] + (a['lost'] or { '0' }).f64() + (a['doubled'] or { '0' }).f64()
			seen[arm] = true
		}
		match part {
			'load' {
				if (a['nodes'] or { '' }) != '3' {
					continue
				}
				shape := 'g${a['groups'] or { '?' }}'
				fr_bar_put(mut v, arm, 'publishes-per-s', shape, a['publishes-per-s'] or { '' })
				fr_bar_put(mut v, arm, 'publish-p50-ms', shape, a['publish-p50-ms'] or { '' })
				fr_bar_put(mut v, arm, 'publish-p99-ms', shape, a['publish-p99-ms'] or { '' })
				mem := if arm == 'cx' {
					if 'store-peak-rss-mb' in a {
						'${(a['store-peak-rss-mb'] or { '0' }).f64() + (a['fabric-peak-rss-mb'] or { '0' }).f64()}'
					} else {
						''
					}
				} else {
					a['broker-peak-mem-mb'] or { a['server-peak-mem-mb'] or { '' } }
				}
				fr_bar_put(mut v, arm, 'peak-memory-mb', shape, mem)
			}
			'leaseholder-kill' {
				fr_bar_put(mut v, arm, 'leaseholder-kill-pause-ms', 'kill', a['publish-gap-ms'] or { '' })
			}
			'node-kill' {
				fr_bar_put(mut v, arm, 'node-kill-handover-ms', 'kill', a['kill-to-survivor-first-ms'] or { '' })
			}
			else {}
		}
	}
	mut out := []string{}
	mut any_short := false
	mut any_not := false
	for item in fr_bar_items {
		mut res := 'met'
		mut cols := []string{}
		if item == 'lost-doubled' {
			// nothing lost or doubled in any cx run (a failed cx run counts); a
			// reference line is shown when it ran, never short
			for arm in fr_bar_cx_arms {
				if !seen[arm] && arm !in fr_bar_refs {
					res = 'short'
				}
				cols << '${arm}=${lostdbl[arm]:.0f}'
			}
			if res == 'met' && lostdbl['cx'] > 0 {
				res = 'not-met'
			}
		} else {
			higher := item == 'publishes-per-s'
			tol := fr_bar_tol(item)
			mut shapes := []string{}
			for s, by_arm in v[item] {
				if fr_bar_arms.any(it in by_arm) {
					shapes << s
				}
			}
			shapes.sort()
			if shapes.len == 0 {
				res = 'short'
			}
			for arm in fr_bar_all_arms {
				mut per := []string{}
				for s in shapes {
					xs := (v[item][s][arm] or { FrBarCell{} }).xs
					if xs.len == 0 {
						per << '${s}:-'
					} else {
						per << '${s}:${fr_pct(xs, 0.5):.1f}'
					}
				}
				cols << '${arm}=${per.join(',')}'
			}
			for s in shapes {
				cx := (v[item][s]['cx'] or { FrBarCell{} }).xs
				if cx.len < runs {
					res = 'short'
					continue
				}
				m := fr_pct(cx, 0.5)
				for arm in fr_bar_arms {
					xs := (v[item][s][arm] or { FrBarCell{} }).xs
					if xs.len < runs {
						res = 'short'
						continue
					}
					r := fr_pct(xs, 0.5)
					// cx no worse than the arm by more than the item's tolerance (a
					// rate as time per publish: m * (1 + tol) < r is more than tol slower)
					if res == 'met' && ((higher && m * (1.0 + tol) < r) || (!higher && m > r * (1.0 + tol))) {
						res = 'not-met'
					}
				}
			}
		}
		if res == 'short' {
			any_short = true
		} else if res == 'not-met' {
			any_not = true
		}
		within := if item == 'lost-doubled' { '' } else { ' within=${fr_bar_tol(item) * 100:.0f}%' }
		out << '[bar item=${item} ${cols.join(' ')} runs=${runs}${within} result=${res}]'
	}
	last := if any_short {
		'short'
	} else if any_not {
		'not-met'
	} else {
		'met'
	}
	out << '[bar result=${last}]'
	return out
}

fn fr_bar_put(mut v map[string]map[string]map[string]FrBarCell, arm string, item string, shape string, x string) {
	if x == '' || x.f64() < 0 {
		return
	}
	if item !in v {
		v[item] = map[string]map[string]FrBarCell{}
	}
	if shape !in v[item] {
		v[item][shape] = map[string]FrBarCell{}
	}
	mut c := v[item][shape][arm] or { FrBarCell{} }
	c.xs << x.f64()
	v[item][shape][arm] = c
}
