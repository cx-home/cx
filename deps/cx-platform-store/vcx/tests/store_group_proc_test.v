module main

import code
import crypto.hmac
import crypto.sha256
import encoding.hex
import io
import net.http
import net
import os
import store
import sync
import testenv
import time

// cx-platform-store#18 §4, the multi-process part of the fault harness
// (window 4): three `cx store-serve` daemons on this box with real fsync and
// real loopback connections, each daemon's links to its peers through a
// fault proxy that can cut a node off. A writer appends through the group the
// whole run while the faults land on a seeded schedule:
//   proc-leaseholder-kill  kill -9 of the leaseholder, restarted 1.5 s later
//   proc-partition         the leaseholder cut off from both peers for 2 s
//   proc-leaseholder-transfer  `group-transfer` of the lease to another voter
//                          (distributed_store.md §5.2): zero failed appends
//   proc-zone-loss         survive=zone: five voters in zones a, a, b, b, c of
//                          region us and a learner in region eu; every daemon
//                          of one zone killed -9 together, restarted 1.5 s later
//   proc-rolling-upgrade   three daemons started on the N-1 build
//                          (CX_GROUP_N1_BIN), upgraded one by one to this
//                          build (§5.2 Mixed versions: lease moved off first,
//                          stopped, restarted on the new build, caught up):
//                          zero failed appends, and the group records this
//                          build's version once all three run it
//   proc-pitr-restore      three daemons copying group g to a backup while
//                          the leaseholder is killed -9 ten times; then three
//                          restores (§5.2 Backup and point-in-time restore)
//                          to the head-sets at a quarter, half and all of
//                          the acknowledged appends, each the live chain's
//                          prefix entry for entry, every hash recomputed
//   proc-region-loss       survive=region: five voters in regions us, us, eu,
//                          eu, ap; every daemon of one region killed -9
//                          together, restarted 2 s later
//   proc-rebalance-under-load  four daemons: placement on all, groups g1 and
//                          g2 on daemons 1-3, daemon 4 holding no replica; a
//                          {placement: true} writer across twenty aggregates
//                          of both groups while $store:rebalance runs (§5.4
//                          The rebalancer): it moves a replica to daemon 4
//                          with zero failed appends; each group's holders'
//                          chains carry every acknowledged append at its
//                          seq; the row carries the rebalance's time and the
//                          appends' latency over it, and the same for the
//                          aggregates of a group no move touches against
//                          their own steady state (#784 M1: the other slots'
//                          p99 rises at most 10 %)
//   proc-ownership-move    six daemons: placement on all, g1 on daemons 1-3,
//                          g2 on daemons 4-6 (no daemon in both: the
//                          pre-copy copies between stores);
//                          CX_GROUP_FAULTS_MOVE_PRE entries (1,000 unless
//                          set) appended to one aggregate of g1's slot, then
//                          a {placement: true} writer on it while
//                          $store:group-move moves it to g2 (§5.4 Ownership
//                          move): zero failed appends; g2's daemons hold one
//                          chain with every acknowledged append at its seq,
//                          g1's that chain to the frozen head; the row
//                          carries the move's time and the longest wait
//                          between two acknowledgements once it began (the
//                          freeze as the writer sees it: tail, flip and the
//                          re-route; #784 M2), and the appends' latency over it
//   proc-index-build-under-load  three daemons of group g; a journal writer
//                          and a document writer at every daemon ([doc i=
//                          n=]) while each daemon's mount gains
//                          range-index="//doc/@n" by config-reload (store.md
//                          §6.5 Online) and a reader queries //doc[> $_@n …]
//                          at every daemon: zero failed appends, puts and
//                          queries; once the writers stop each daemon's
//                          indexed rows equal its scan's and cover every
//                          acknowledged put; every acknowledged append at
//                          its seq in every chain
//   proc-self-join         a cluster that builds itself (cx-private#2036
//                          row O3, slice S7 piece 1): daemon 1 starts alone
//                          with `--init`, daemons 2 and 3 with `--join
//                          xsp://<daemon 1>` and a join token, while a
//                          writer appends through group g; a fourth with a
//                          forged token is refused; then daemon 3 leaves
//                          (a voter change by daemon 1's identity and its
//                          [node op=leave]): zero failed appends, the two
//                          staying voters' chains identical, verified and
//                          holding every acknowledged append at its seq,
//                          and the placement journal recording init 1,
//                          join 2, join 3, leave 3 and nothing of daemon 4
//   proc-tls-rotate        a self-joined cluster over TLS and a certificate
//                          rotation (cx-private#2036 row O3, slice S7 piece
//                          7): a CA and one certificate per node (openssl),
//                          each daemon serving [tls] with voter urls
//                          xsps://localhost, every dial trusting the CA
//                          through CX_STORE_TLS_CA; daemon 1 --init, 2 and 3
//                          --join xsps:// while a writer appends through g
//                          over cx-store://; a fourth with no trust is
//                          refused at the handshake; daemon 1's certificate is
//                          replaced and SIGHUP reloads it: zero failed appends,
//                          a fresh client's append through daemon 1 after the
//                          rotation commits, the three chains identical and
//                          verified with every acknowledged append at its seq,
//                          and the placement journal recording init 1 (the
//                          first certificate's fingerprint), join 2, join 3,
//                          rotate 1 (the second's)
//   proc-txn-commit-latency  three daemons, groups g (tenant t) and h
//                          (tenant u) on all three; one client runs 100
//                          plain appends to g, then 200 transfers one after
//                          another, each a transaction over both groups that
//                          appends a debit to g and a credit to h, no read
//                          (distributed_store.md §5.3, the commit-latency
//                          bar's measured side): every transfer commits, each
//                          committed transfer's debit is in g's stream and
//                          its credit in h's once each, read back
//                          linearizably; the row carries the transfers'
//                          commit latency beside the plain appends'
// Checked on every run: every acknowledged append is in every voter's chain
// at its seq, the voters' chains are identical and verify, at most one voter
// leads each term; and the failover — kill (or cut) to the first
// acknowledgement of an append invoked after it — against the bar (#784 M3: p99 < 1 s). The rows
// carry the run's appends/s and the daemons' peak RSS (sampled).
//
// Off unless CX_GROUP_FAULTS_PROC is set (tooling/group_faults.cx --part
// proc sets it); the rows go to CX_GROUP_FAULTS_PROC_OUT.

const gp_seeds = ['9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
	'4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
	'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7',
	'ae4caed08ae302dd61f6ee6e2a49bbe6e389a4ec52edd6251e0618b6198fee4b',
	'09566f67a79b6fd9eddbca235018faa180f79bca59f928811afa103c159c2731',
	'29f3d6fef8e2c150c416bf7a22ea03e854469c049592849076a5466d0f93ef19']
// this build's group protocol version (store_group_host.v grp_proto_version)
const gp_proto_version = 6

// the O2 bound (cx-private#2036, #784 §7 row O2): the appends' p99 across a
// rolling upgrade, under 1 s — the bound M3/D1 hold a leaseholder change to,
// an upgrade step being a lease transfer and a catch-up
const gp_upgrade_p99_bound_ms = i64(1000)

// gp_upgrade_verdict — why a rolling upgrade's row fails ('' when it passes):
// a failed write, no append across it, or the appends' p99 (ms, over every
// append invoked from the first upgrade step on) at or over `bound`
fn gp_upgrade_verdict(refused int, event []i64, bound i64) string {
	if refused > 0 {
		return '${refused} append(s) failed across the rolling upgrade'
	}
	if event.len == 0 {
		return 'no append was invoked across the rolling upgrade'
	}
	p99 := gp_pct(event, 0.99)
	if p99 >= bound {
		return 'the appends across the rolling upgrade ran at p99 ${p99} ms (bound: under ${bound} ms)'
	}
	return ''
}

// the M2 freeze bound (cx-private#2033, #784 §7 row M2, ruling 131): an
// ownership move's freeze stall, the longest wait between two acknowledged
// appends once the move began, at most 1,000 ms at every size
const gp_move_stall_bound_ms = i64(1000)

// gp_move_stall_verdict — why an ownership move's row fails on its stall
// ('' when the stall is within `bound`)
fn gp_move_stall_verdict(stall_ms i64, bound i64) string {
	if stall_ms > bound {
		return 'the move\'s freeze stalled the writer ${stall_ms} ms (bound: at most ${bound} ms)'
	}
	return ''
}

// gp_move_steps — the move answer's step times (store_group_move.v: freeze,
// tail, flip, thaw, record), as the row prints them
fn gp_move_steps(mv string) string {
	mut out := []string{}
	for f in mv.trim_space().trim_right(']').fields() {
		k := f.all_before('=')
		if k in ['freeze-ms', 'tail-ms', 'tail-entries', 'tail-rids', 'flip-ms', 'flip-tries', 'thaw-ms',
			'record-ms'] {
			out << '${k}=${f.all_after('=').trim('\'"')}'
		}
	}
	return out.join(' ')
}

const gp_client_seed = '1111111111111111111111111111111111111111111111111111111111111111'

struct GpDaemon {
	id    int
	hport int
	xport int
	dir   string
	// where it runs (§5.2 Zones and regions), and a learner of the group
	region  string
	zone    string
	learner bool
mut:
	bin      string // the build it runs (the test's cx unless set)
	pid      int
	peak_kib int
}

// ── the fault proxy: one listener per ordered pair (from, to) ──────────────

@[heap]
struct GpProxy {
mut:
	mu    &sync.Mutex = sync.new_mutex()
	cut   map[int]bool // a node cut off from every peer
	stop  bool
	conns int
}

fn (mut p GpProxy) cut_off(id int, on bool) {
	p.mu.@lock()
	p.cut[id] = on
	p.mu.unlock()
}

// live: the pair's link may carry bytes (a pump checks every 50 ms and drops
// its connection when not; a new one is refused)
fn (mut p GpProxy) live(from int, to int) bool {
	p.mu.@lock()
	defer {
		p.mu.unlock()
	}
	return !p.stop && !p.cut[from] && !p.cut[to]
}

// GpPair — one proxied connection's two sockets. A pump that stops shuts
// both down (the other pump's read ends), and the last pump closes them: both
// pumps closing both sockets closed each fd twice, and the second close took
// whatever the fd number had been reused for meanwhile (a daemon's serve.cx
// being written, a restart's pipe)
@[heap]
struct GpPair {
mut:
	mu   &sync.Mutex = sync.new_mutex()
	left int         = 2
}

fn (mut pr GpPair) done(mut a net.TcpConn, mut b net.TcpConn) {
	pr.mu.@lock()
	defer {
		pr.mu.unlock()
	}
	pr.left--
	if pr.left > 0 {
		net.shutdown(a.sock.handle)
		net.shutdown(b.sock.handle)
		return
	}
	a.close() or {}
	b.close() or {}
}

fn gp_pump(mut p GpProxy, mut pr GpPair, mut src net.TcpConn, mut dst net.TcpConn, from int, to int) {
	mut buf := []u8{len: 64 * 1024}
	src.set_read_timeout(50 * time.millisecond)
	for p.live(from, to) {
		n := src.read(mut buf) or {
			if err.code() == net.err_timed_out_code || err.msg().contains('timed out')
				|| err.msg().contains('resource temporarily') {
				continue
			}
			break
		}
		if n <= 0 {
			break
		}
		dst.write(buf[..n]) or { break }
	}
	pr.done(mut src, mut dst)
}

fn gp_listen(mut p GpProxy, port int, from int, to int, target int) {
	mut l := net.listen_tcp(.ip, '127.0.0.1:${port}') or {
		panic('proxy ${from}->${to}: ${err.msg()}')
	}
	l.set_accept_timeout(100 * time.millisecond)
	for {
		p.mu.@lock()
		stop := p.stop
		p.mu.unlock()
		if stop {
			break
		}
		mut c := l.accept() or { continue }
		if !p.live(from, to) {
			c.close() or {}
			continue
		}
		mut up := net.dial_tcp('127.0.0.1:${target}') or {
			c.close() or {}
			continue
		}
		p.mu.@lock()
		p.conns++
		p.mu.unlock()
		mut pr := &GpPair{}
		spawn gp_pump(mut p, mut pr, mut c, mut up, from, to)
		spawn gp_pump(mut p, mut pr, mut up, mut c, from, to)
	}
	l.close() or {}
}

// ── daemons ────────────────────────────────────────────────────────────────

fn gp_free_base(n int) int {
	salt := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano() / 1000)) % 200
	for k in 0 .. 200 {
		base := 31000 + int((salt + u64(k)) % 200) * n
		mut free := true
		for port in base .. base + n {
			mut l := net.listen_tcp(.ip, '127.0.0.1:${port}') or {
				free = false
				break
			}
			l.close() or {}
		}
		if free {
			return base
		}
	}
	return 31000 + int(salt) * n
}

// a daemon's config: its peers' urls are its proxy ports, its own is direct
fn gp_cfg(d GpDaemon, all []GpDaemon, dids []string, pport fn (int, int) int, survive string, backup string) string {
	mut voters := if survive == '' { '' } else { ' survive="${survive}"' }
	if backup != '' {
		voters += ' backup="${backup}"'
	}
	for o in all {
		port := if o.id == d.id { o.xport } else { pport(d.id, o.id) }
		voters += ' [voter id=${o.id} url="xsp://127.0.0.1:${port}" did="${dids[o.id - 1]}"'
		if survive != '' {
			voters += ' zone="${o.zone}" region="${o.region}"'
		}
		if o.learner {
			voters += ' learner=true'
		}
		voters += ']'
	}
	return '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${voters}]]]'
}

// gp_start starts (or restarts) daemon `d` from its serve.cx, written once
// before the first start (a restart rewrote it once and the daemon read an
// empty file)
// gp_cx — the cx the daemons, writers and readers run: CX_GRP_CX names a
// build (the release cx the front door ships, for the zero-downtime rows set
// beside another database's release build); else the front door's test build
fn gp_cx() string {
	b := os.getenv('CX_GRP_CX')
	return if b != '' { b } else { testenv.cx_bin() }
}

fn gp_start(mut d GpDaemon) string {
	return gp_start_with(mut d, '')
}

// gp_start_with — gp_start with `extra` flags on the daemon's command line
fn gp_start_with(mut d GpDaemon, extra string) string {
	path := os.join_path(d.dir, 'serve.cx')
	bin := if d.bin != '' { d.bin } else { gp_cx() }
	// CX_GRP_DAEMON_GRANT: the daemons' grant flags (default --allow-all), to
	// run them under the chart's grant
	grant := if os.getenv('CX_GRP_DAEMON_GRANT') != '' {
		os.getenv('CX_GRP_DAEMON_GRANT')
	} else {
		'--allow-all'
	}
	r :=
		os.execute('${bin} store-serve --config ${path} ${grant}${extra} >>${d.dir}/serve.log 2>&1 & echo \$!')
	// the shell's status is not the daemon's: the pid it printed is (a status
	// 13 was seen once with the daemon started)
	d.pid = r.output.trim_space().int()
	if d.pid <= 0 {
		return 'daemon ${d.id} did not start: exit ${r.exit_code}: ${r.output}'
	}
	for _ in 0 .. 100 {
		h :=
			os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${d.hport}/cx-store/v1/health')
		if h.output.trim_space() == '200' {
			return ''
		}
		time.sleep(100 * time.millisecond)
	}
	log := os.read_file('${d.dir}/serve.log') or { '' }
	return 'daemon ${d.id} did not come up: ${log.split_into_lines().last()}'
}

fn gp_sample_rss(mut ds []GpDaemon) {
	for mut d in ds {
		if d.pid <= 0 {
			continue
		}
		r := os.execute('ps -o rss= -p ${d.pid}')
		k := r.output.trim_space().int()
		if k > d.peak_kib {
			d.peak_kib = k
		}
	}
}

// every "leads group g in term T" line of every log: (term, node)
fn gp_leaders(ds []GpDaemon) map[int][]int {
	mut out := map[int][]int{}
	for d in ds {
		log := os.read_file('${d.dir}/serve.log') or { continue }
		for l in log.split_into_lines() {
			if l.contains('leads group g in term ') {
				t := l.all_after('in term ').int()
				mut v := out[t] or { []int{} }
				if d.id !in v {
					v << d.id
				}
				out[t] = v
			}
		}
	}
	return out
}

// the voter that last announced it leads the group (and is up)
fn gp_leader(ds []GpDaemon) int {
	mut best := 0
	mut best_term := -1
	for t, ids in gp_leaders(ds) {
		for id in ids {
			if t > best_term && ds[id - 1].pid > 0 {
				best_term = t
				best = id
			}
		}
	}
	return best
}

fn gp_open_line(ds []GpDaemon, did string) string {
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {group: "g" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
}

// the writer: appends w1..wN; one line per append: val, invocation and answer
// times (wall-clock ns; ret=-1 when refused), and the seq it got
fn gp_writer(ds []GpDaemon, did string, n int, out string) string {
	return
		"[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n" +
		'[?let [= \$j ${gp_open_line(ds, did)}]\n' + '  [?for [in \$i [\$range 1 ${n}]] [yield\n' +
		'    [?let [= \$t0 [\$string [\$time:instant-now]]]\n' +
		'          [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]]\n' +
		'          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' +
		'        [case [err \$e] [\$io:append-file "${out}" [\$concat "w" [\$string \$i] " " \$t0 " -1 0\\n"]]]\n' +
		'        [else [\$io:append-file "${out}" [\$concat "w" [\$string \$i] " " \$t0 " " \$t1 " " [\$string \$r@seq] "\\n"]]]]]]]]\n'
}

// gp_entry_lines — a chain read's "seq val" lines, each once, in order (the
// reader's program also prints its result)
fn gp_entry_lines(chain string) []string {
	mut seen := map[string]bool{}
	mut out := []string{}
	for l in chain.split_into_lines() {
		f := l.split(' ')
		if f.len == 2 && f[0].len > 0 && f[0].bytes().all(it.is_digit()) && f[1].starts_with('w')
			&& l !in seen {
			seen[l] = true
			out << l
		}
	}
	return out
}

// gp_transfer runs `group-transfer` of the lease to voter `to` at daemon `at`
fn gp_transfer(at GpDaemon, to int, did string, root string) string {
	prog := os.join_path(root, 'transfer.cx')
	os.write_file(prog, "[?lib 'cx-platform/store']\n" +
		'[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${at.xport}/m" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$store:group-transfer \$s "g" "${to}"]]\n') or { panic(err) }
	return os.execute('${gp_cx()} --allow-all ${prog}').output
}

// a voter's chain from its store directory (daemons down): "seq val" lines, then verify
fn gp_chain(dir string, tmp string) string {
	prog := os.join_path(tmp, 'read.cx')
	os.write_file(prog,
		"[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n" +
		'[?let [= \$j [\$journal:open "file://${dir}/store" "t" {create: "false" read-only: "true"}]]\n' +
		'      [= \$v [\$journal:verify \$j]]\n' +
		'      [= \$w [\$io:write-line [\$env:stdout] [\$concat "verify valid=" [\$string \$v@valid]]]]\n' +
		'  [?for [in \$e [\$journal:since \$j 1]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat [\$string \$e@seq] " " [\$string \$e/event/like/@i]]]]]]\n') or {
		panic(err)
	}
	r := os.execute('${gp_cx()} --allow-all ${prog}')
	return r.output
}

struct GpRng {
mut:
	x u64
}

fn (mut r GpRng) intn(n int) int {
	mut x := r.x
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.x = x
	return if n <= 0 { 0 } else { int(x % u64(n)) }
}

fn gp_pct(v []i64, q f64) i64 {
	if v.len == 0 {
		return -1
	}
	mut s := v.clone()
	s.sort()
	mut i := int(q * f64(s.len))
	if i >= s.len {
		i = s.len - 1
	}
	return s[i]
}

// one run: three daemons behind the proxy, the writer, `faults` faults of
// `kind` (kill | partition) on the seed's schedule; its row
fn gp_run(kind string, seed u64, faults int) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_${kind}_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut rng := GpRng{
		x: seed * 0x9E3779B97F4A7C15 + 7
	}
	mut dids := []string{}
	for i, s in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(s) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	// the layout: three voters, or (zone, region) five voters placed in
	// zones and regions, and for zone a learner in another region
	survive := match kind {
		'zone' { 'zone' }
		'region' { 'region' }
		else { '' }
	}

	layout := match kind {
		'zone' {
			[['us', 'a'], ['us', 'a'], ['us', 'b'], ['us', 'b'],
				['us', 'c'], ['eu', 'a']]
		}
		'region' {
			[['us', 'a'], ['us', 'b'], ['eu', 'a'], ['eu', 'b'],
				['ap', 'a']]
		}
		else {
			[['', ''], ['', ''], ['', '']]
		}
	}

	n := layout.len
	backup := if kind == 'pitr' { 'file://${root}/backup/store' } else { '' }
	// ports: n x (http, xsp), then n x (n - 1) proxy ports (from, to)
	base := gp_free_base(2 * n + n * (n - 1))
	pport := fn [base, n] (from int, to int) int {
		k := (from - 1) * (n - 1) + (if to > from { to - 2 } else { to - 1 })
		return base + 2 * n + k
	}
	mut ds := []GpDaemon{}
	for i in 1 .. n + 1 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:      i
			hport:   base + 2 * (i - 1)
			xport:   base + 2 * (i - 1) + 1
			dir:     dir
			region:  layout[i - 1][0]
			zone:    layout[i - 1][1]
			learner: kind == 'zone' && i == 6
		}
	}
	mut px := &GpProxy{}
	mut lts := []thread{}
	for a in 1 .. n + 1 {
		for b in 1 .. n + 1 {
			if a != b {
				lts << spawn gp_listen(mut px, pport(a, b), a, b, ds[b - 1].xport)
			}
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	for d in ds {
		os.write_file(os.join_path(d.dir, 'serve.cx'), gp_cfg(d, ds, dids, pport, survive, backup)) or {
			panic(err)
		}
	}
	mut why := ''
	n1 := os.getenv('CX_GROUP_N1_BIN')
	if kind == 'upgrade' {
		if n1 == '' || !os.exists(n1) {
			why = 'proc-rolling-upgrade needs the N-1 build: CX_GROUP_N1_BIN (tooling/group_faults.cx --n1-bin)'
		}
		for mut d in ds {
			d.bin = n1
		}
	}
	for mut d in ds {
		if why == '' {
			why = gp_start(mut d)
		}
	}
	for _ in 0 .. 200 {
		if gp_leader(ds) != 0 {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	if why == '' && gp_leader(ds) == 0 {
		why = 'no voter leads the group within 10 s'
	}
	hist := os.join_path(root, 'writer.txt')
	nappends := 1_000_000
	wprog := os.join_path(root, 'w.cx')
	os.write_file(wprog, gp_writer(ds, cdid, nappends, hist)) or { panic(err) }
	wr := os.execute('${gp_cx()} --allow-all ${wprog} >${root}/w.log 2>&1 & echo \$!')
	wpid := wr.output.trim_space().int()
	t_start := time.now().unix_nano()
	time.sleep(2 * time.second)
	mut fault_at := []i64{}
	nfaults := if kind == 'upgrade' { ds.len } else { faults }
	for fi in 0 .. nfaults {
		if why != '' {
			break
		}
		gp_sample_rss(mut ds)
		lead := gp_leader(ds)
		if lead == 0 {
			why = 'no leaseholder before a fault'
			break
		}
		fault_at << time.now().unix_nano()
		flog := os.join_path(root, 'faults.txt')
		os.write_file(flog, (os.read_file(flog) or { '' }) + '${fault_at.last()} ${kind} ${lead}\n') or {}
		match kind {
			'kill', 'pitr' {
				os.execute('kill -9 ${ds[lead - 1].pid}')
				ds[lead - 1].pid = 0
				time.sleep(1500 * time.millisecond)
				why = gp_start(mut ds[lead - 1])
			}
			'partition' {
				px.cut_off(lead, true)
				time.sleep(2 * time.second)
				px.cut_off(lead, false)
			}
			'upgrade' {
				// daemon k in turn: the lease off it first (to an upgraded
				// voter when there is one), stopped, restarted on this build
				k := fi + 1
				if lead == k {
					mut to := 0
					for o in ds {
						if o.id != k && o.bin == '' {
							to = o.id
							break
						}
					}
					if to == 0 {
						to = if k == 1 { 2 } else { 1 }
					}
					out := gp_transfer(ds[k - 1], to, cdid, root)
					if !out.contains('[group-transfer-ok') {
						why = 'group-transfer ${k} -> ${to} before its upgrade: ${out.trim_space()}'
					}
				}
				pid := ds[k - 1].pid
				os.execute('kill ${pid} 2>/dev/null')
				for _ in 0 .. 100 {
					if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
						break
					}
					time.sleep(50 * time.millisecond)
				}
				ds[k - 1].pid = 0
				ds[k - 1].bin = ''
				if why == '' {
					why = gp_start(mut ds[k - 1])
				}
				// caught up: localhost replays the log in well under this
				time.sleep(2 * time.second)
			}
			'transfer' {
				others := ds.filter(it.id != lead && !it.learner)
				to := others[rng.intn(others.len)].id
				out := gp_transfer(ds[lead - 1], to, cdid, root)
				if !out.contains('[group-transfer-ok') {
					why = 'group-transfer ${lead} -> ${to}: ${out.trim_space()}'
				}
			}
			else {
				// zone or region: the leaseholder's half the time, else any
				lead_d := ds[lead - 1]
				zones := ['a', 'b', 'c']
				regions := ['us', 'eu', 'ap']
				pick := if rng.intn(2) == 0 {
					if kind == 'zone' { lead_d.zone } else { lead_d.region }
				} else {
					if kind == 'zone' { zones[rng.intn(3)] } else { regions[rng.intn(3)] }
				}
				lost_ids := ds.filter(!it.learner && (if kind == 'zone' {
					it.zone == pick && it.region == 'us'
				} else {
					it.region == pick
				})).map(it.id)
				for id in lost_ids {
					os.execute('kill -9 ${ds[id - 1].pid}')
					ds[id - 1].pid = 0
				}
				time.sleep(time.Duration(i64(if kind == 'zone' { 1500 } else { 2000 }) * time.millisecond))
				for id in lost_ids {
					if why == '' {
						why = gp_start(mut ds[id - 1])
					}
				}
			}
		}

		time.sleep(time.Duration(i64(1500 + rng.intn(1000)) * time.millisecond))
	}
	gp_sample_rss(mut ds)
	os.execute('kill ${wpid} 2>/dev/null')
	time.sleep(300 * time.millisecond)
	t_end := time.now().unix_nano()
	// settle, then stop every daemon cleanly and read the chains
	time.sleep(1 * time.second)
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid} 2>/dev/null')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	px.mu.@lock()
	px.stop = true
	px.mu.unlock()
	lts.wait()
	// the writer's history
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	mut acked := map[string]int{} // val -> seq
	mut calls := [][]i64{} // [invoked, answered] of every acknowledged append
	mut nack := 0
	mut refused := 0
	for l in lines {
		f := l.split(' ')
		if f.len >= 4 && f[2] == '-1' {
			refused++
		}
		if f.len < 4 || f[2] == '-1' {
			continue
		}
		acked[f[0]] = f[3].int()
		calls << [f[1].i64(), f[2].i64()]
		nack++
	}
	// the failovers: each fault to the first acknowledgement of an append
	// INVOKED at or after it — a write the new leaseholder took. An append in
	// flight at the fault, committed before it, answers within milliseconds
	// and says nothing about the failover.
	mut fos := []i64{}
	for k in fault_at {
		mut first := i64(-1)
		for c in calls {
			if c[0] >= k && (first < 0 || c[1] < first) {
				first = c[1]
			}
		}
		if first >= 0 {
			fos << (first - k) / 1_000_000
		}
	}
	if why == '' && fos.len < fault_at.len {
		why = 'no append was acknowledged after a fault'
	}
	// a transfer fails no request (§5.2 Leaseholder transfer), nor does a
	// rolling upgrade (§5.2 Mixed versions)
	if why == '' && kind in ['transfer', 'upgrade'] && refused > 0 {
		what := if kind == 'transfer' { 'transfers' } else { 'upgrade' }
		why = '${refused} append(s) failed across the ${what}'
	}
	// the upgraded group records this build's version, once
	mut recorded := 0
	if kind == 'upgrade' {
		for d in ds {
			log := os.read_file('${d.dir}/serve.log') or { '' }
			if log.contains('group g records group protocol version ${gp_proto_version}') {
				recorded++
			}
		}
		if why == '' && recorded != ds.len {
			why = '${recorded} of ${ds.len} daemons applied the group protocol version ${gp_proto_version} entry'
		}
	}
	// the chains: identical, verified, holding every acknowledged append at its seq
	mut c0 := ''
	for d in ds {
		c := gp_chain(d.dir, root)
		if !c.all_before('\n').contains('valid=true') {
			if why == '' {
				why = 'voter ${d.id} chain does not verify: ${c.all_before('\n')}'
			}
		}
		if c0 == '' {
			c0 = c
		} else if c != c0 && why == '' {
			why = 'voter ${d.id} chain differs from voter 1: ${c.all_before('\n')} vs ${c0.all_before('\n')}'
		}
	}
	mut at := map[string]int{}
	for l in c0.split_into_lines()[1..] {
		f := l.split(' ')
		if f.len == 2 {
			at[f[1]] = f[0].int()
		}
	}
	mut lost := 0
	for v, s in acked {
		if (at[v] or { -1 }) != s {
			lost++
			if why == '' {
				why = 'acknowledged ${v} at seq ${s} is at ${at[v] or { -1 }} in the chain'
			}
		}
	}
	// pitr: three restores from the backup, each the live chain's prefix
	mut restored := []string{}
	if kind == 'pitr' && why == '' {
		mut top := 0
		for _, sq in acked {
			if sq > top {
				top = sq
			}
		}
		live := gp_entry_lines(c0)
		for k, sq in [top / 4, top / 2, top] {
			if sq < 1 {
				continue
			}
			rdir := os.join_path(root, 'r${k}')
			os.mkdir_all(rdir) or {}
			prog := os.join_path(root, 'restore${k}.cx')
			os.write_file(prog, "[?lib 'cx-platform/store']\n" +
				'[?let [= \$d [\$store:open "file://${rdir}/store"]] [\$store:group-restore "${backup}" "g" \$d [at [head stream=":default" seq=${sq}]]]]\n') or {
				panic(err)
			}
			out := os.execute('${gp_cx()} --allow-all ${prog}').output
			if !out.contains('[group-restored') {
				why = 'restore to seq ${sq}: ${out.trim_space()}'
				break
			}
			rc := gp_chain(rdir, root)
			if !rc.all_before('\n').contains('valid=true') {
				why = 'the restore to seq ${sq} does not verify: ${rc.all_before('\n')}'
				break
			}
			got := gp_entry_lines(rc)
			want := live.filter(it.all_before(' ').int() <= sq)
			if got != want {
				why = 'the restore to seq ${sq} holds ${got.len} entries; the live chain ${want.len} up to it'
				break
			}
			restored << '${sq}'
		}
	}
	mut max_leaders := 0
	for t, ids in gp_leaders(ds) {
		if ids.len > max_leaders {
			max_leaders = ids.len
		}
		if ids.len > 1 && why == '' {
			why = 'term ${t} has leaders ${ids}'
		}
	}
	// a zero-downtime event (§5.2 Leaseholder transfer, Mixed versions):
	// the appends' p99 over the events against the steady state before the
	// first (store#18 T-2: within 2x the same run's steady-state p99)
	mut zd := ''
	if kind in ['transfer', 'upgrade'] && fault_at.len > 0 {
		// the writer's first append carries its client's connection and
		// handshake to the group: a cold start, not the steady state
		steady :=
			calls.filter(it[0] < fault_at[0] && it[0] != calls[0][0]).map((it[1] - it[0]) / 1_000_000)
		event := calls.filter(it[0] >= fault_at[0]).map((it[1] - it[0]) / 1_000_000)
		zd = ' steady-p99-ms=${gp_pct(steady, 0.99)} event-p99-ms=${gp_pct(event, 0.99)}'
		if kind == 'upgrade' {
			zd += ' upgrade-p99-ms=${gp_pct(event, 0.99)} bar-ms=${gp_upgrade_p99_bound_ms}'
			if why == '' {
				why = gp_upgrade_verdict(refused, event, gp_upgrade_p99_bound_ms)
			}
		}
	}
	// liveness here; the bar (p99 < 1 s) is the table's, over every run's failovers
	p99 := gp_pct(fos, 0.99)
	if why == '' && gp_pct(fos, 1.0) >= 3000 {
		why = 'a failover took ${gp_pct(fos, 1.0)} ms (liveness: < 3000)'
	}
	secs := f64(t_end - t_start) / 1e9
	mut peak := 0
	for d in ds {
		if d.peak_kib > peak {
			peak = d.peak_kib
		}
	}
	res := if why == '' { 'pass' } else { 'fail' }
	scenario := match kind {
		'kill' { 'leaseholder-kill' }
		'partition' { 'partition' }
		'transfer' { 'leaseholder-transfer' }
		'zone' { 'zone-loss' }
		'upgrade' { 'rolling-upgrade' }
		'pitr' { 'pitr-restore' }
		else { 'region-loss' }
	}

	nvoters := ds.filter(!it.learner).len
	upg := if kind == 'upgrade' {
		' from=n-1 version-recorded-at=${recorded}'
	} else if kind == 'pitr' {
		" restored-at='${restored.join(' ')}'"
	} else {
		''
	}
	return "[run part=proc scenario=proc-${scenario} seed=${seed} voters=${nvoters} learners=${ds.len - nvoters}${upg} failed=${refused} faults=${fault_at.len} appends=${lines.len} acked=${nack} lost=${lost} appends-per-s=${f64(nack) / secs:.1f} failover-p50-ms=${gp_pct(fos,
		0.5)} failover-p99-ms=${p99} failover-max-ms=${gp_pct(fos, 1.0)} failovers='${fos.map(it.str()).join(' ')}' max-leaders-per-term=${max_leaders}${zd} peak-rss-mb=${peak / 1024} result=${res} why='${why.replace("'",
		'"')}']"
}

// gp_run_rebalance — proc-rebalance-under-load (above)
fn gp_run_rebalance(seed u64) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_rebalance_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	base := gp_free_base(8)
	mut ds := []GpDaemon{}
	for i in 1 .. 5 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	vlist := fn [ds, dids] (ids []int) string {
		return ids.map(' [voter id=${it} url="xsp://127.0.0.1:${ds[it - 1].xport}" did="${dids[it - 1]}"]').join('')
	}
	for d in ds {
		gv := vlist([1, 2, 3]) + if d.id == 4 {
			' [voter id=4 url="xsp://127.0.0.1:${d.xport}" did="${dids[3]}" joins=true]'
		} else {
			''
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${vlist([
			1,
			2,
			3,
			4,
		])}]
    [group name="g1" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${gv}]
    [group name="g2" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${gv}]]]') or {
			panic(err)
		}
	}
	mut why := ''
	for mut d in ds {
		if why == '' {
			why = gp_start(mut d)
		}
	}
	for _ in 0 .. 200 {
		if ds.any((os.read_file('${it.dir}/serve.log') or { '' }).contains('leads group placement in term')) {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n"
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${gp_cx()} --allow-all ${p}').output
	}
	if why == '' {
		setup := run('setup', libs +
			'[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
			'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[..3].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
		if !setup.contains('[entry') {
			why = 'the slot map was not appended: ${setup.trim_space()}'
		}
	}
	time.sleep(500 * time.millisecond)
	// the writer: one line per append: aggregate, val, invocation and answer
	// times (ns; -1 when refused), seq; the aggregates' order from the seed
	hist := os.join_path(root, 'writer.txt')
	off := int(seed % 20)
	wpid := if why == '' {
		os.write_file(os.join_path(root, 'w.cx'), libs +
			'[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
			'  [?for [in \$i [\$range 1 1000000]] [yield\n' +
			'    [?let [= \$s [\$concat "m" [\$string [\$mod [+ \$i ${off}] 20]]]]\n' +
			'          [= \$t0 [\$string [\$time:instant-now]]]\n' +
			'          [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a" stream: \$s}]]\n' +
			'          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${hist}" [\$concat \$s " w" [\$string \$i] " " \$t0 " -1 0\\n"]]]\n' +
			'        [else [\$io:append-file "${hist}" [\$concat \$s " w" [\$string \$i] " " \$t0 " " \$t1 " " [\$string \$r@seq] "\\n"]]]]]]]]\n') or {
			panic(err)
		}
		os.execute('${gp_cx()} --allow-all ${root}/w.cx >${root}/w.log 2>&1 & echo \$!').output.trim_space().int()
	} else {
		0
	}
	t_start := time.now().unix_nano()
	time.sleep(2 * time.second)
	gp_sample_rss(mut ds)
	t0 := time.now().unix_nano()
	plan := if why == '' {
		run('rebalance', libs +
			'[?let [= \$s [\$store:open-opts "${at1}" {xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]] [\$store:rebalance \$s {apply: "true"}]]\n')
	} else {
		''
	}
	t1 := time.now().unix_nano()
	gp_sample_rss(mut ds)
	time.sleep(2 * time.second)
	gp_sample_rss(mut ds)
	if wpid > 0 {
		os.execute('kill ${wpid}')
	}
	t_end := time.now().unix_nano()
	time.sleep(1 * time.second)
	moves := plan.count('result=done') + plan.count("result='done'")
	if why == '' && (!plan.contains('rebalance-plan') || moves == 0) {
		why = 'the rebalance moved nothing: ${plan.trim_space()}'
	}
	// each group's holders once the plan has run
	mut holders := {
		'g1': [1, 2, 3]
		'g2': [1, 2, 3]
	}
	for mv in plan.split('[move ')[1..] {
		g := mv.all_after('group=').trim_left('\'"').all_before(' ').trim_right('\'"]')
		from := mv.all_after('from=').trim_left('\'"').all_before(' ').trim_right('\'"]').int()
		to := mv.all_after('to=').trim_left('\'"').all_before(' ').trim_right('\'"]').int()
		if g in holders && to > 0 {
			holders[g] = holders[g].filter(it != from)
			holders[g] << to
		}
	}
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid}')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	// the history
	mut refused := 0
	mut nack := 0
	mut acked := map[string]int{} // aggregate/val -> seq
	mut lat := []i64{} // ms, of the appends invoked in the rebalance's window
	mut steady := []i64{} // ms, of the appends invoked before it
	// the same, of the aggregates whose group no move touched (#784 M1)
	mut moved := map[string]bool{}
	for mv in plan.split('[move ')[1..] {
		moved[mv.all_after('group=').trim_left('\'"').all_before(' ').trim_right('\'"]')] = true
	}
	mut lat_other := []i64{}
	mut steady_other := []i64{}
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	for l in lines {
		f := l.split(' ')
		if f.len < 5 {
			continue
		}
		if f[3] == '-1' {
			refused++
			continue
		}
		nack++
		acked['${f[0]}/${f[1]}'] = f[4].int()
		other := !moved[if gp_slot_of('t', f[0], 1) == 0 { 'g1' } else { 'g2' }]
		if f[2].i64() >= t0 && f[2].i64() <= t1 {
			lat << (f[3].i64() - f[2].i64()) / 1_000_000
			if other {
				lat_other << (f[3].i64() - f[2].i64()) / 1_000_000
			}
		} else if f[2].i64() < t0 && nack > 1 {
			// (the writer's first append, its client's cold start, is not
			// the steady state)
			steady << (f[3].i64() - f[2].i64()) / 1_000_000
			if other {
				steady_other << (f[3].i64() - f[2].i64()) / 1_000_000
			}
		}
	}
	if why == '' && refused > 0 {
		why = '${refused} append(s) failed across the rebalance'
	}
	// every holder's chain of each aggregate: identical, every acknowledged
	// append at its seq
	mut lost := 0
	for k in 0 .. 20 {
		agg := 'm${k}'
		g := if gp_slot_of('t', agg, 1) == 0 { 'g1' } else { 'g2' }
		mut c0 := ''
		for h in holders[g] {
			out := run('c${h}${agg}', libs + '[?let [= \$j [\$journal:open "file://${ds[h -
				1].dir}/store" "t" {create: "false" read-only: "true"}]]\n' +
				'  [?for [in \$e [\$journal:since \$j 1 "${agg}"]] [where [= [\$name \$e] "entry"]] [yield [\$io:append-file "${root}/c${h}${agg}.txt" [\$concat [\$string \$e@seq] " " [\$string \$e/event/like/@i] " " [\$string \$e@hash] "\\n"]]]]]\n')
			_ = out
			c := os.read_file('${root}/c${h}${agg}.txt') or { '' }
			if c0 == '' {
				c0 = c
			} else if c != c0 && why == '' {
				why = 'daemon ${h} holds ${agg} differently from daemon ${holders[g][0]}'
			}
		}
		mut at := map[string]int{}
		for l in c0.split_into_lines() {
			f := l.split(' ')
			if f.len == 3 {
				at[f[1]] = f[0].int()
			}
		}
		for key, sq in acked {
			if key.all_before('/') != agg {
				continue
			}
			v := key.all_after('/')
			if (at[v] or { -1 }) != sq {
				lost++
				if why == '' {
					why = 'acknowledged ${v} of ${agg} at seq ${sq} is at ${at[v] or { -1 }} in the chain'
				}
			}
		}
	}
	mut peak := 0
	for d in ds {
		if d.peak_kib > peak {
			peak = d.peak_kib
		}
	}
	secs := f64(t_end - t_start) / 1e9
	res := if why == '' { 'pass' } else { 'fail' }
	return "[run part=proc scenario=proc-rebalance-under-load seed=${seed} nodes=4 groups=2 moves=${moves} failed=${refused} appends=${lines.len} acked=${nack} lost=${lost} appends-per-s=${f64(nack) / secs:.1f} rebalance-ms=${(t1 - t0) / 1_000_000} steady-p99-ms=${gp_pct(steady,
		0.99)} append-p50-ms=${gp_pct(lat, 0.5)} append-p99-ms=${gp_pct(lat, 0.99)} append-max-ms=${gp_pct(lat,
		1.0)} other-steady-p99-ms=${gp_pct(steady_other, 0.99)} other-append-p99-ms=${gp_pct(lat_other,
		0.99)} other-appends=${lat_other.len} peak-rss-mb=${peak / 1024} result=${res} why='${why.replace("'",
		'"')}']"
}

// gp_run_move — proc-ownership-move (above): six daemons, placement on all
// six, g1 on daemons 1-3 and g2 on daemons 4-6 (no daemon in both, so the
// pre-copy is a real copy between stores); `pre` entries appended to one
// aggregate of g1's slot first, then a {placement: true} writer on it the
// whole run while $store:group-move moves it to g2 (distributed_store.md §5.4
// Ownership move; #784 S3, row M2)
// gp_readback_window — entries one read of a daemon's chain takes at a time
// in the move's read-back (cx-private#784 M2 at 10 M)
const gp_readback_window = 100_000

// GpLines reads a file a line at a time (a 10 M-entry chain is ~1 GB of
// text; the move's read-back holds none whole)
struct GpLines {
mut:
	f  os.File
	r  &io.BufferedReader = unsafe { nil }
	ok bool
}

fn gp_lines(p string) GpLines {
	f := os.open(p) or { return GpLines{} }
	return GpLines{
		f:  f
		r:  io.new_buffered_reader(reader: f, cap: 1 << 20)
		ok: true
	}
}

// next is the file's next non-empty line, none at its end
fn (mut g GpLines) next() ?string {
	for g.ok {
		l := g.r.read_line() or {
			g.ok = false
			g.f.close()
			return none
		}
		if l.trim_space() != '' {
			return l.trim_space()
		}
	}
	return none
}

// gp_same_file — two files byte for byte (cmp streams them)
fn gp_same_file(a string, b string) bool {
	return os.execute('cmp -s "${a}" "${b}"').exit_code == 0
}

// gp_prefix_of — a's line count, and whether each of a's lines is b's line
// at the same place (a is a prefix of b); empty lines are skipped
fn gp_prefix_of(a string, b string) (int, bool) {
	mut la := gp_lines(a)
	mut lb := gp_lines(b)
	mut n := 0
	mut agrees := true
	for {
		x := la.next() or { break }
		n++
		if agrees {
			y := lb.next() or { '' }
			if x != y {
				agrees = false
			}
		}
	}
	if lb.ok {
		lb.f.close()
	}
	return n, agrees
}

fn gp_run_move(seed u64, pre int) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_move_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	base := gp_free_base(12)
	mut ds := []GpDaemon{}
	for i in 1 .. 7 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	vlist := fn [ds, dids] (ids []int) string {
		return ids.map(' [voter id=${it} url="xsp://127.0.0.1:${ds[it - 1].xport}" did="${dids[it - 1]}"]').join('')
	}
	// cx-private#2073 point 3: CX_GROUP_FAULTS_KEEP_BYTES=<n> sets the data groups' keep-bytes
	// (0 = a voter that falls behind is sent an image: the forced-image row); unset keeps the
	// host's default (64 MiB, the keep-lag rule)
	kb := os.getenv('CX_GROUP_FAULTS_KEEP_BYTES')
	kattr := if kb == '' { '' } else { ' keep-bytes=${kb.i64()}' }
	for d in ds {
		g := if d.id <= 3 {
			'[group name="g1" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${kattr}${vlist([
				1,
				2,
				3,
			])}]'
		} else {
			'[group name="g2" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${kattr}${vlist([
				4,
				5,
				6,
			])}]'
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${vlist([
			1,
			2,
			3,
			4,
			5,
			6,
		])}]
    ${g}]]') or { panic(err) }
	}
	mut why := ''
	for mut d in ds {
		if why == '' {
			why = gp_start(mut d)
		}
	}
	for _ in 0 .. 200 {
		if ds.any((os.read_file('${it.dir}/serve.log') or { '' }).contains('leads group placement in term')) {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n"
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${gp_cx()} --allow-all ${p}').output
	}
	if why == '' {
		setup := run('setup', libs +
			'[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
			'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[3..].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
		if !setup.contains('[entry') {
			why = 'the slot map was not appended: ${setup.trim_space()}'
		}
	}
	time.sleep(500 * time.millisecond)
	mut agg := ''
	for k in 0 .. 64 {
		if gp_slot_of('t', 's${seed}m${k}', 1) == 0 {
			agg = 's${seed}m${k}'
			break
		}
	}
	// one line per append: val, invocation and answer times (ns; -1 when
	// refused), seq
	hist := os.join_path(root, 'writer.txt')
	wprog := fn [libs, at1, opts, agg] (tag string, first int, last int, out string, timed bool) string {
		t0 := if timed { '[= \$t0 [\$string [\$time:instant-now]]]' } else { '[= \$t0 "0"]' }
		t1 := if timed { '[= \$t1 [\$string [\$time:instant-now]]]' } else { '[= \$t1 "0"]' }
		return libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
			'  [?for [in \$i [\$range ${first} ${last}]] [yield\n' + '    [?let ${t0}\n' +
			'          [= \$r [\$journal:append \$j [like i=[\$concat "${tag}" [\$string \$i]]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
			'          ${t1}\n' + '      [?match \$r\n' +
			'        [case [err \$e] [?let [= \$w [\$io:append-file "${out}" [\$concat "${tag}" [\$string \$i] " " \$t0 " -1 0\\n"]]] [\$io:append-file "${out}.err" [\$concat "${tag}" [\$string \$i] " " [\$string \$e@code] " " [\$string \$e@message] "\\n"]]]]\n' +
			'        [else [\$io:append-file "${out}" [\$concat "${tag}" [\$string \$i] " " \$t0 " " \$t1 " " [\$string \$r@seq] "\\n"]]]]]]]]\n'
	}
	// the pre-copy's bulk: `pre` appends from `nw` writers at once (the group
	// commits them together; CX_GROUP_FAULTS_MOVE_WRITERS, eight by default —
	// the 10 M block needs more than eight one-append-at-a-time writers)
	nw := if os.getenv('CX_GROUP_FAULTS_MOVE_WRITERS').int() > 0 {
		os.getenv('CX_GROUP_FAULTS_MOVE_WRITERS').int()
	} else {
		8
	}
	tp0 := time.now().unix_nano()
	if why == '' && pre > 0 {
		mut pids := []int{}
		per := (pre + nw - 1) / nw
		for w in 0 .. nw {
			first := w * per + 1
			last := if (w + 1) * per < pre { (w + 1) * per } else { pre }
			if first > last {
				continue
			}
			os.write_file(os.join_path(root, 'pre${w}.cx'), wprog('p', first, last, os.join_path(root,
				'pre${w}.txt'), false)) or { panic(err) }
			pids << os.execute('${gp_cx()} --allow-all ${root}/pre${w}.cx >${root}/pre${w}.log 2>&1 & echo \$!').output.trim_space().int()
		}
		// the wait: an hour, or ten milliseconds an append, whichever is longer
		// (the cell's own time limit bounds the run)
		ticks := if pre / 10 > 36000 { pre / 10 } else { 36000 }
		for _ in 0 .. ticks {
			if pids.all(os.execute('kill -0 ${it} 2>/dev/null').exit_code != 0) {
				break
			}
			time.sleep(100 * time.millisecond)
		}
	}
	tp1 := time.now().unix_nano()
	mut prelines := []string{}
	for w in 0 .. nw {
		prelines << (os.read_file(os.join_path(root, 'pre${w}.txt')) or { '' }).split_into_lines()
	}
	if why == '' && (prelines.len != pre || prelines.any(it.contains(' -1 '))) {
		// cx-private#2029: the refusals' codes (box-p-m2029v rows 4 and 7)
		mut refused := []string{}
		for w in 0 .. nw {
			refused << (os.read_file(os.join_path(root, 'pre${w}.txt.err')) or { '' }).split_into_lines()
		}
		first := if refused.len > 0 { refused[0].replace("'", '"') } else { 'none recorded' }
		why = 'the pre-copy load: ${prelines.filter(!it.contains(' -1 ')).len} of ${pre} appends acknowledged; ${refused.len} refused, the first: ${first}'
	}
	wpid := if why == '' {
		os.write_file(os.join_path(root, 'w.cx'), wprog('w', 1, 1000000, hist, true)) or {
			panic(err)
		}
		os.execute('${gp_cx()} --allow-all ${root}/w.cx >${root}/w.log 2>&1 & echo \$!').output.trim_space().int()
	} else {
		0
	}
	t_start := time.now().unix_nano()
	time.sleep(2 * time.second)
	gp_sample_rss(mut ds)
	t0 := time.now().unix_nano()
	mv := if why == '' {
		run('move', libs +
			'[?let [= \$s [\$store:open-opts "${at1}" {xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$store:group-move \$s "t" "${agg}" "g2"]]\n')
	} else {
		''
	}
	t1 := time.now().unix_nano()
	gp_sample_rss(mut ds)
	time.sleep(2 * time.second)
	gp_sample_rss(mut ds)
	if wpid > 0 {
		os.execute('kill ${wpid}')
	}
	t_end := time.now().unix_nano()
	time.sleep(1 * time.second)
	if why == '' && !(mv.contains('group-moved') && mv.contains('from=g1') && mv.contains('to=g2')) {
		why = 'the move: ${mv.trim_space()}'
	}
	frozen := mv.all_after('seq=').trim_left('\'"').all_before(' ').trim_right('\'"]').int()
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid}')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	// the history: the appends invoked in the move's window, before it, and
	// the longest wait between two acknowledgements once the move began (the
	// freeze as the writer sees it: tail, flip and the re-route)
	mut refused := 0
	mut nack := 0
	mut acked := map[string]int{} // val -> seq
	for l in prelines {
		f := l.split(' ')
		if f.len == 4 {
			acked[f[0]] = f[3].int()
		}
	}
	mut lat := []i64{}
	mut steady := []i64{}
	mut answers := []i64{}
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	for l in lines {
		f := l.split(' ')
		if f.len < 4 {
			continue
		}
		if f[2] == '-1' {
			refused++
			continue
		}
		nack++
		acked[f[0]] = f[3].int()
		inv := f[1].i64()
		ans := f[2].i64()
		if inv >= t0 && inv <= t1 {
			lat << (ans - inv) / 1_000_000
		} else if inv < t0 && nack > 1 {
			steady << (ans - inv) / 1_000_000
		}
		if ans >= t0 {
			answers << ans
		}
	}
	answers.sort()
	mut stall := i64(0)
	mut prev := t0
	for a in answers {
		if a - prev > stall {
			stall = a - prev
		}
		prev = a
	}
	if why == '' && refused > 0 {
		why = '${refused} append(s) failed across the move'
	}
	if why == '' {
		why = gp_move_stall_verdict(stall / 1_000_000, gp_move_stall_bound_ms)
	}
	// g2's daemons: one chain, every acknowledged append at its seq; g1's:
	// that chain's prefix to the frozen head. Each daemon's chain is read in
	// windows of gp_readback_window entries and checked a line at a time: a
	// read of the whole stream held every entry at once (10 M entries: one
	// client at 15.9 GB after 44 min, no line written — cx-private#784 M2 on
	// box-1, 11-06), and so did six whole chains here (~1 GB of text each)
	mut lost := 0
	nwin := (prelines.len + lines.len) / gp_readback_window + 1
	mut cfiles := []string{}
	for d in ds {
		cf := '${root}/c${d.id}.txt'
		_ = run('c${d.id}', libs + "[?lib 'cx-stdlib/strings' as=str]\n" +
			'[?let [= \$j [\$journal:open "file://${d.dir}/store" "t" {create: "false" read-only: "true"}]]\n' +
			'  [?for [in \$w [\$range 0 ${nwin}]] [yield [\$io:append-file "${cf}" [\$str:join [?for [in \$e [\$journal:slice \$j [+ 1 [* \$w ${gp_readback_window}]] [* [+ \$w 1] ${gp_readback_window}] "${agg}"]] [where [= [\$name \$e] "entry"]] [yield [\$concat [\$string \$e@seq] " " [\$string \$e/event/like/@i] " " [\$string \$e@hash] "\\n"]]] ""]]]]]\n')
		cfiles << cf
	}
	if why == '' && (!gp_same_file(cfiles[4], cfiles[3]) || !gp_same_file(cfiles[5], cfiles[3])) {
		why = 'g2\'s daemons hold ${agg} differently'
	}
	g2n, _ := gp_prefix_of(cfiles[3], cfiles[3])
	nf := if frozen <= g2n { frozen } else { g2n }
	// every g1 voter holds a prefix of that (none diverges), and a majority
	// holds all of it: a voter that was behind when the daemons stopped (the
	// commit is a majority's; under a heavy pre-copy a follower applies
	// thousands of entries behind) is counted in g1-behind, not failed
	mut full := 0
	mut behind := 0
	for k in 0 .. 3 {
		n, agrees := gp_prefix_of(cfiles[k], cfiles[3])
		if agrees && n == nf {
			full++
			continue
		}
		if why == '' && (n > nf || !agrees) {
			why = 'daemon ${k + 1} (g1) holds ${n} entries that are not g2\'s chain to the frozen head ${frozen}'
		}
		if nf - n > behind {
			behind = nf - n
		}
	}
	if why == '' && full < 2 {
		why = 'only ${full} of g1\'s three voters hold g2\'s chain to the frozen head ${frozen}'
	}
	// the value at each seq of g2's chain (one append, one value)
	mut at := []string{}
	mut gl := gp_lines(cfiles[3])
	for {
		l := gl.next() or { break }
		f := l.split(' ')
		if f.len == 3 && f[0].int() >= 0 {
			sq := f[0].int()
			for at.len <= sq {
				at << ''
			}
			at[sq] = f[1]
		}
	}
	for v, sq in acked {
		got := if sq >= 0 && sq < at.len { at[sq] } else { '' }
		if got != v {
			lost++
			if why == '' {
				why = 'acknowledged ${v} at seq ${sq} is not at that seq in g2\'s chain (it holds "${got}")'
			}
		}
	}
	mut peak := 0
	for d in ds {
		if d.peak_kib > peak {
			peak = d.peak_kib
		}
	}
	secs := f64(t_end - t_start) / 1e9
	res := if why == '' { 'pass' } else { 'fail' }
	preload_s := f64(tp1 - tp0) / 1e9
	rate := f64(nack) / secs
	return "[run part=proc scenario=proc-ownership-move seed=${seed} nodes=6 pre-copied=${pre} writers=${nw} preload-s=${preload_s:.1f} frozen-seq=${frozen} g1-behind=${behind} move-ms=${(t1 - t0) / 1_000_000} stall-ms=${stall / 1_000_000} bar-ms=${gp_move_stall_bound_ms} steps='${gp_move_steps(mv)}' append-p50-ms=${gp_pct(lat,
		0.5)} append-p99-ms=${gp_pct(lat, 0.99)} append-max-ms=${gp_pct(lat, 1.0)} steady-p99-ms=${gp_pct(steady,
		0.99)} failed=${refused} appends=${lines.len} acked=${nack} lost=${lost} appends-per-s=${rate:.1f} peak-rss-mb=${peak / 1024} result=${res} why='${why.replace("'",
		'"')}']"
}

// gp_run_index — proc-index-build-under-load (above)
fn gp_run_index(seed u64) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_index_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	base := gp_free_base(6)
	mut ds := []GpDaemon{}
	for i in 1 .. 4 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	cfg := fn [ds, dids] (d GpDaemon, decl string) string {
		vs :=
			ds.map(' [voter id=${it.id} url="xsp://127.0.0.1:${it.xport}" did="${dids[it.id - 1]}"]').join('')
		ri := if decl == '' { '' } else { ' range-index="${decl}"' }
		return '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"${ri}]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${vs}]]]'
	}
	for d in ds {
		os.write_file(os.join_path(d.dir, 'serve.cx'), cfg(d, '')) or { panic(err) }
	}
	mut why := ''
	for mut d in ds {
		if why == '' {
			why = gp_start(mut d)
		}
	}
	for _ in 0 .. 200 {
		if gp_leader(ds) != 0 {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	if why == '' && gp_leader(ds) == 0 {
		why = 'no voter leads the group within 10 s'
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n"
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${gp_cx()} --allow-all ${p}').output
	}
	store_at := fn [cdid] (d GpDaemon) string {
		return '[\$store:open-opts "cx-store+xsp://127.0.0.1:${d.xport}/m" {xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	}
	hist := os.join_path(root, 'writer.txt')
	wpid := if why == '' {
		os.write_file(os.join_path(root, 'w.cx'), libs +
			'[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {group: "g" group-voters: "${urls.join(' ')}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [?for [in \$i [\$range 1 1000000]] [yield\n' +
			'    [?let [= \$t0 [\$string [\$time:instant-now]]]\n' +
			'          [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]] n=[\$string \$i]] {actor: "u" authority: "a"}]]\n' +
			'          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " \$t0 " -1 0\\n"]]]\n' +
			'        [else [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " \$t0 " " \$t1 " " [\$string \$r@seq] "\\n"]]]]]]]]\n') or {
			panic(err)
		}
		os.execute('${gp_cx()} --allow-all ${root}/w.cx >${root}/w.log 2>&1 & echo \$!').output.trim_space().int()
	} else {
		0
	}
	// a document writer at every daemon's mount: [doc i=dK n=K], one line
	// per put (K, then ok or the refusal); the range index covers documents
	mut dpids := []int{}
	for d in ds {
		if why != '' {
			break
		}
		dh := os.join_path(root, 'docs${d.id}.txt')
		os.write_file(os.join_path(root, 'd${d.id}.cx'), libs + '[?let [= \$s ${store_at(d)}]\n' +
			'  [?for [in \$k [\$range 1 1000000]] [yield\n' +
			'    [?match [\$store:put-doc \$s [doc i=[\$concat "d" [\$string \$k]] n=[\$string \$k]]]\n' +
			'      [case [err \$e] [\$io:append-file "${dh}" [\$concat [\$string \$k] " " \$e@code "\\n"]]]\n' +
			'      [else [\$io:append-file "${dh}" [\$concat [\$string \$k] " ok\\n"]]]]]]]\n') or {
			panic(err)
		}
		dpids << os.execute('${gp_cx()} --allow-all ${root}/d${d.id}.cx >${root}/d${d.id}.log 2>&1 & echo \$!').output.trim_space().int()
	}
	t_start := time.now().unix_nano()
	time.sleep(2 * time.second)
	gp_sample_rss(mut ds)
	// the index declared on every daemon's mount by config-reload, while the
	// writer goes on; then a reader at every daemon
	thr := 50 + int(seed % 50)
	t0 := time.now().unix_nano()
	mut reloaded := 0
	// CX_GP_INDEX_NONE=1: the same reader with no index added (the scan's own
	// cost under the writers, beside the build's)
	no_index := os.getenv('CX_GP_INDEX_NONE') != ''
	for d in ds {
		if why != '' || no_index {
			break
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), cfg(d, '//doc/@n')) or { panic(err) }
		out := run('reload${d.id}', libs +
			'[?let [= \$s ${store_at(d)}] [\$store:config-reload \$s]]\n')
		if out.contains('config-reload')
			&& (out.contains('applied=true') || out.contains("applied='true'")) {
			reloaded++
		} else {
			why = 'daemon ${d.id} did not take the index: ${out.trim_space()}'
		}
	}
	t_reload := time.now().unix_nano()
	mut queries := 0
	mut failed_q := 0
	for round in 0 .. 5 {
		for d in ds {
			out := run('q${round}${d.id}', libs +
				'[?let [= \$s ${store_at(d)}] [= \$q [\$store:query \$s "//doc[> \$_@n ${thr}]"]] [\$count \$q]]\n')
			queries++
			if out.contains('cx-err') || out.trim_space() == '' {
				failed_q++
				if why == '' {
					why = 'a query at daemon ${d.id} failed: ${out.trim_space()}'
				}
			}
		}
		gp_sample_rss(mut ds)
	}
	t1 := time.now().unix_nano()
	time.sleep(1 * time.second)
	if wpid > 0 {
		os.execute('kill ${wpid}')
	}
	for p in dpids {
		if p > 0 {
			os.execute('kill ${p}')
		}
	}
	t_end := time.now().unix_nano()
	time.sleep(1500 * time.millisecond)
	// quiescent: each daemon's indexed rows against its scan's (an [or …] is
	// the full scan)
	mut index_rows := []string{}
	mut failed_puts := 0
	for d in ds {
		ix := run('ix${d.id}', libs +
			'[?let [= \$s ${store_at(d)}] [= \$q [\$store:query \$s "//doc[> \$_@n ${thr}]"]] [\$string [\$count \$q]]]\n').trim_space().trim('\'"')
		sc := run('sc${d.id}', libs +
			'[?let [= \$s ${store_at(d)}] [= \$q [\$store:query \$s "//doc[or [> \$_@n ${thr}] [> \$_@n ${thr}]]"]] [\$string [\$count \$q]]]\n').trim_space().trim('\'"')
		index_rows << '${ix}/${sc}'
		if ix != sc && why == '' {
			why = 'daemon ${d.id}: the index answers ${ix} rows, the scan ${sc}'
		}
		// every acknowledged put above the threshold is a row; none refused
		puts := (os.read_file(os.join_path(root, 'docs${d.id}.txt')) or { '' }).split_into_lines()
		bad := puts.filter(it.fields().len == 2 && it.fields()[1] != 'ok').len
		over := puts.filter(it.fields().len == 2 && it.fields()[1] == 'ok'
			&& it.fields()[0].int() > thr).len
		failed_puts += bad
		if why == '' && bad > 0 {
			why = 'daemon ${d.id}: ${bad} put(s) refused across the index build'
		}
		if why == '' && (over == 0 || ix.int() < over) {
			why = 'daemon ${d.id}: ${over} acknowledged documents above ${thr}, the index answers ${ix}'
		}
	}
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid}')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	mut refused := 0
	mut nack := 0
	mut acked := map[string]int{}
	mut lat := []i64{}
	mut steady := []i64{}
	for l in lines {
		f := l.split(' ')
		if f.len < 4 {
			continue
		}
		if f[2] == '-1' {
			refused++
			continue
		}
		nack++
		acked[f[0]] = f[3].int()
		if f[1].i64() >= t0 && f[1].i64() <= t1 {
			lat << (f[2].i64() - f[1].i64()) / 1_000_000
		} else if f[1].i64() < t0 && nack > 1 {
			// (the writer's first append, its client's cold start, is not
			// the steady state)
			steady << (f[2].i64() - f[1].i64()) / 1_000_000
		}
	}
	if why == '' && refused > 0 {
		why = '${refused} append(s) failed across the index build'
	}
	mut c0 := ''
	for d in ds {
		c := gp_chain(d.dir, root)
		if !c.all_before('\n').contains('valid=true') && why == '' {
			why = 'daemon ${d.id} chain does not verify: ${c.all_before('\n')}'
		}
		if c0 == '' {
			c0 = c
		} else if c != c0 && why == '' {
			why = 'daemon ${d.id} chain differs from daemon 1'
		}
	}
	mut at := map[string]int{}
	for l in c0.split_into_lines()[1..] {
		f := l.split(' ')
		if f.len == 2 {
			at[f[1]] = f[0].int()
		}
	}
	mut lost := 0
	for v, sq in acked {
		if (at[v] or { -1 }) != sq {
			lost++
			if why == '' {
				why = 'acknowledged ${v} at seq ${sq} is at ${at[v] or { -1 }} in the chain'
			}
		}
	}
	mut peak := 0
	for d in ds {
		if d.peak_kib > peak {
			peak = d.peak_kib
		}
	}
	secs := f64(t_end - t_start) / 1e9
	res := if why == '' { 'pass' } else { 'fail' }
	return "[run part=proc scenario=proc-index-build-under-load seed=${seed} voters=3 reloaded=${reloaded} failed=${refused} failed-puts=${failed_puts} queries=${queries} failed-queries=${failed_q} appends=${lines.len} acked=${nack} lost=${lost} appends-per-s=${f64(nack) / secs:.1f} reload-ms=${(t_reload - t0) / 1_000_000} steady-p99-ms=${gp_pct(steady,
		0.99)} append-p50-ms=${gp_pct(lat, 0.5)} append-p99-ms=${gp_pct(lat, 0.99)} append-max-ms=${gp_pct(lat,
		1.0)} index-scan-rows='${index_rows.join(' ')}' peak-rss-mb=${peak / 1024} result=${res} why='${why.replace("'",
		'"')}']"
}

// gp_run_txn — proc-txn-commit-latency (distributed_store.md §5.3): three
// daemons with groups g (tenant t) and h (tenant u); 100 plain appends to g,
// then 200 transfers, each one transaction over both groups (a debit to g, a
// credit to h, no read), one after another from one client; both streams read
// back linearizably through the group
fn gp_run_txn(seed u64) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_txn_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	nplain := 100
	ntxn := 200
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	base := gp_free_base(6)
	mut ds := []GpDaemon{}
	for i in 1 .. 4 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	vs :=
		ds.map(' [voter id=${it.id} url="xsp://127.0.0.1:${it.xport}" did="${dids[it.id - 1]}"]').join('')
	for d in ds {
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${vs}]
    [group name="h" node=${d.id} mount="m" tenant="u" dir="${d.dir}/group"${vs}]]]') or {
			panic(err)
		}
	}
	mut why := ''
	for mut d in ds {
		if why == '' {
			why = gp_start(mut d)
		}
	}
	led := fn [ds] (g string) bool {
		for d in ds {
			log := os.read_file('${d.dir}/serve.log') or { continue }
			if log.contains('leads group ${g} in term ') {
				return true
			}
		}
		return false
	}
	for _ in 0 .. 200 {
		if led('g') && led('h') {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	if why == '' && !(led('g') && led('h')) {
		why = 'groups g and h have no leader within 10 s'
	}
	open := fn [ds, urls, cdid] (tenant string, group string, read string) string {
		return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "${tenant}" {group: "${group}" group-read: "${read}" group-voters: "${urls.join(' ')}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/time' as=time]\n"
	// one client program at a time, the daemons' RSS sampled while it runs
	run := fn [root] (name string, prog string, mut ds []GpDaemon) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		pid :=
			os.execute('${gp_cx()} --allow-all ${p} >${root}/${name}.log 2>&1 & echo \$!').output.trim_space().int()
		if pid <= 0 {
			return 'the ${name} client did not start'
		}
		for _ in 0 .. 3000 {
			if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
				return ''
			}
			gp_sample_rss(mut ds)
			time.sleep(100 * time.millisecond)
		}
		os.execute('kill -9 ${pid} 2>/dev/null')
		return 'the ${name} client did not finish within 300 s'
	}
	hist := os.join_path(root, 'hist.txt')
	if why == '' {
		why = run('plain', libs + '[?let [= \$a ${open('t', 'g', 'replica')}]\n' +
			'  [?for [in \$i [\$range 1 ${nplain}]] [yield\n' +
			'    [?let [= \$t0 [\$string [\$time:instant-now]]]\n' +
			'          [= \$r [\$journal:append \$a [p k=[\$concat "x" [\$string \$i] "y"]] {actor: "u" authority: "a" stream: "plain"}]]\n' +
			'          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${hist}" [\$concat "a " [\$string \$i] " " \$t0 " -1 " \$e@code "\\n"]]]\n' +
			'        [else [\$io:append-file "${hist}" [\$concat "a " [\$string \$i] " " \$t0 " " \$t1 " ok\\n"]]]]]]]]\n', mut ds)
	}
	t_start := time.now().unix_nano()
	if why == '' {
		why = run('txn', libs + '[?let [= \$a ${open('t', 'g', 'replica')}]\n' +
			'      [= \$b ${open('u', 'h', 'replica')}]\n' +
			'  [?for [in \$i [\$range 1 ${ntxn}]] [yield\n' +
			'    [?let [= \$t0 [\$string [\$time:instant-now]]]\n' +
			'          [= \$r [\$journal:txn (\$a, \$b) [?fn (\$t) [?let\n' + '              [= \$d [\$journal:txn-append \$t \$a [d k=[\$concat "x" [\$string \$i] "y"]] {actor: "u" authority: "a" stream: "acct"}]]\n' + '              [= \$c [\$journal:txn-append \$t \$b [c k=[\$concat "x" [\$string \$i] "y"]] {actor: "u" authority: "a" stream: "acct"}]]\n' + '            [\$concat "o" "k"]]]]]\n' + '          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' + '        [case [err \$e] [\$io:append-file "${hist}" [\$concat "t " [\$string \$i] " " \$t0 " -1 " \$e@code "\\n"]]]\n' + '        [else [\$io:append-file "${hist}" [\$concat "t " [\$string \$i] " " \$t0 " " \$t1 " ok\\n"]]]]]]]]\n', mut ds)
	}
	t_end := time.now().unix_nano()
	// both streams read back linearizably through the group: x<i>y per entry
	for g in [['t', 'g', 'd'], ['u', 'h', 'c']] {
		if why != '' {
			break
		}
		why = run('read-${g[1]}', libs + '[?let [= \$j ${open(g[0], g[1], 'linearizable')}]\n' +
			'  [?for [in \$e [\$journal:since \$j 1 "acct"]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "e " [\$string \$e/event/${g[2]}/@k]]]]]]\n', mut ds)
	}
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid}')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	mut plain := []i64{}
	mut lat := []i64{}
	mut failed := 0
	mut failed_plain := 0
	mut committed := map[string]bool{}
	mut first_plain := true
	mut first_txn := true
	for l in (os.read_file(hist) or { '' }).split_into_lines() {
		f := l.split(' ')
		if f.len < 5 {
			continue
		}
		if f[3] == '-1' {
			if f[0] == 't' {
				failed++
				if why == '' {
					why = 'transfer ${f[1]} refused: ${f[4]}'
				}
			} else {
				failed_plain++
				if why == '' {
					why = 'plain append ${f[1]} refused: ${f[4]}'
				}
			}
			continue
		}
		ms := (f[3].i64() - f[2].i64()) / 1_000_000
		// (each client's first operation, its cold start, is not the steady state)
		if f[0] == 't' {
			committed['x${f[1]}y'] = true
			if !first_txn {
				lat << ms
			}
			first_txn = false
		} else {
			if !first_plain {
				plain << ms
			}
			first_plain = false
		}
	}
	if why == '' && committed.len != ntxn {
		why = '${committed.len} of ${ntxn} transfers answered'
	}
	mut lost := 0
	mut doubled := 0
	for g in ['g', 'h'] {
		mut seen := map[string]int{}
		for l in (os.read_file('${root}/read-${g}.log') or { '' }).split_into_lines() {
			if l.starts_with('e x') && l.ends_with('y') {
				k := l[2..]
				seen[k] = (seen[k] or { 0 }) + 1
			}
		}
		for k, _ in committed {
			n := seen[k] or { 0 }
			if n == 0 {
				lost++
				if why == '' {
					why = 'committed transfer ${k} is not in ${g}'
				}
			} else if n > 1 {
				doubled++
				if why == '' {
					why = 'committed transfer ${k} is in ${g} ${n} times'
				}
			}
		}
		for k, _ in seen {
			if k !in committed && why == '' {
				why = '${g} holds ${k}, which no transfer committed'
			}
		}
	}
	mut peak := 0
	for d in ds {
		if d.peak_kib > peak {
			peak = d.peak_kib
		}
	}
	secs := f64(t_end - t_start) / 1e9
	res := if why == '' { 'pass' } else { 'fail' }
	return "[run part=proc scenario=proc-txn-commit-latency seed=${seed} voters=3 groups=2 transfers=${ntxn} committed=${committed.len} failed=${failed} lost=${lost} doubled=${doubled} transfers-per-s=${f64(committed.len) / secs:.1f} txn-p50-ms=${gp_pct(lat,
		0.5)} txn-p99-ms=${gp_pct(lat, 0.99)} txn-max-ms=${gp_pct(lat, 1.0)} plain-appends=${nplain} failed-plain=${failed_plain} append-p50-ms=${gp_pct(plain,
		0.5)} append-p99-ms=${gp_pct(plain, 0.99)} peak-rss-mb=${peak / 1024} result=${res} why='${why.replace("'",
		'"')}']"
}

// gp_slot_of — an aggregate's slot (distributed_store.md §5.4)
fn gp_slot_of(tenant string, stream string, b u32) u64 {
	mut data := tenant.bytes()
	data << u8(0)
	data << stream.bytes()
	dg := sha256.sum(data)
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(dg[i])
	}
	return v & ((u64(1) << b) - 1)
}

// cx-private#2036 row O2 (#784 §7): a rolling upgrade of 3 nodes under load,
// zero failed writes, the appends' p99 across the upgrade within its bound —
// one constant, gp_upgrade_p99_bound_ms; the row prints upgrade-p99-ms and
// bar-ms, and an upgrade over the bound or with a failed write is a fail
// cx-private#2033 row M2: an ownership move's freeze stall is at most
// 1,000 ms (box-p-p2m2j's 10 M row read stall-ms=1400 result=pass: the row did
// not hold the bar), and the row names each step's time from the move's answer
fn test_the_ownership_move_row_holds_the_freeze_stall_to_the_bound() {
	assert gp_move_stall_bound_ms == 1000
	assert gp_move_stall_verdict(743, gp_move_stall_bound_ms) == ''
	assert gp_move_stall_verdict(1000, gp_move_stall_bound_ms) == ''
	assert gp_move_stall_verdict(1001, gp_move_stall_bound_ms).contains('1001 ms'), gp_move_stall_verdict(1001,
		gp_move_stall_bound_ms)
	assert gp_move_stall_verdict(1400, gp_move_stall_bound_ms).contains('at most 1000 ms')
	mv := "[group-moved tenant=t stream=s1m2 from=g1 to=g2 seq=10279482 freeze-ms=12 tail-ms=840 tail-entries=31 tail-rids=31 flip-ms=402 flip-tries=1 thaw-ms=9 record-ms=30]"
	assert gp_move_steps(mv) == 'freeze-ms=12 tail-ms=840 tail-entries=31 tail-rids=31 flip-ms=402 flip-tries=1 thaw-ms=9 record-ms=30', gp_move_steps(mv)
	assert gp_move_steps('[group-moved tenant=t stream=s from=g1 to=g2 seq=5]') == ''
}

fn test_the_rolling_upgrade_row_holds_failed_writes_and_p99_to_the_bound() {
	// 200 appends across the upgrade (gp_pct: the p99 is the 199th of 200)
	mut ok := []i64{len: 200, init: 40}
	ok[199] = 2500 // one slow append is past the p99
	assert gp_upgrade_verdict(0, ok, gp_upgrade_p99_bound_ms) == ''
	mut slow := []i64{len: 200, init: 40}
	slow[198] = 1000
	slow[199] = 1200
	assert gp_upgrade_verdict(0, slow, gp_upgrade_p99_bound_ms).contains('p99 1000 ms'), gp_upgrade_verdict(0,
		slow, gp_upgrade_p99_bound_ms)

	assert gp_upgrade_verdict(1, ok, gp_upgrade_p99_bound_ms).contains('1 append(s) failed')
	assert gp_upgrade_verdict(0, []i64{}, gp_upgrade_p99_bound_ms).contains('no append')
	assert gp_upgrade_p99_bound_ms == 1000
}

fn test_the_fault_harness_proc() {
	if os.getenv('CX_GROUP_FAULTS_PROC') == '' {
		return
	}
	one := os.getenv('CX_GROUP_FAULTS_SEED').int()
	n := if os.getenv('CX_GROUP_FAULTS_SEEDS') == '' {
		3
	} else {
		os.getenv('CX_GROUP_FAULTS_SEEDS').int()
	}
	seeds := if one > 0 { [u64(one)] } else { []u64{len: n, init: u64(index + 1)} }
	only := os.getenv('CX_GROUP_FAULTS_SCENARIO')
	faults := if os.getenv('CX_GROUP_FAULTS_PROC_FAULTS') == '' {
		10
	} else {
		os.getenv('CX_GROUP_FAULTS_PROC_FAULTS').int()
	}
	// proc-ownership-move: the entries appended to the aggregate before it
	// moves (#784 M2: 1 k / 100 k / 10 M pre-copied)
	pre := if os.getenv('CX_GROUP_FAULTS_MOVE_PRE') == '' {
		1000
	} else {
		os.getenv('CX_GROUP_FAULTS_MOVE_PRE').int()
	}
	out_path := os.getenv('CX_GROUP_FAULTS_PROC_OUT')
	mut out := []string{}
	mut failed := 0
	for seed in seeds {
		mut rows := []string{}
		if only in ['', 'proc-leaseholder-kill'] {
			rows << gp_run('kill', seed, faults)
		}
		if only in ['', 'proc-partition'] {
			rows << gp_run('partition', seed, faults)
		}
		if only in ['', 'proc-leaseholder-transfer'] {
			rows << gp_run('transfer', seed, faults)
		}
		if only in ['', 'proc-zone-loss'] {
			rows << gp_run('zone', seed, faults)
		}
		if only in ['', 'proc-region-loss'] {
			rows << gp_run('region', seed, faults)
		}
		if only in ['', 'proc-rolling-upgrade'] {
			rows << gp_run('upgrade', seed, faults)
		}
		if only in ['', 'proc-pitr-restore'] {
			rows << gp_run('pitr', seed, faults)
		}
		if only in ['', 'proc-rebalance-under-load'] {
			rows << gp_run_rebalance(seed)
		}
		if only in ['', 'proc-ownership-move'] {
			rows << gp_run_move(seed, pre)
		}
		if only in ['', 'proc-index-build-under-load'] {
			rows << gp_run_index(seed)
		}
		if only in ['', 'proc-txn-commit-latency'] {
			rows << gp_run_txn(seed)
		}
		if only in ['', 'proc-self-join'] {
			rows << gp_run_self_join(seed)
		}
		if only in ['', 'proc-tls-rotate'] {
			rows << gp_run_tls_rotate(seed)
		}
		if only in ['', 'proc-operator'] {
			rows << gp_run_operator(seed)
		}
		for r in rows {
			println(r)
			out << r
			if r.contains(' result=fail ') {
				failed++
			}
		}
		if out_path != '' {
			os.write_file(out_path, out.join('\n') + '\n') or { panic(err) }
		}
	}
	assert failed == 0, '${failed} run(s) failed; each row names its seed'
}

// gp_join_token — a join token as store_join_token_mint writes it:
// cxjt1.<cluster>.<expiry>.<hex HMAC-SHA256(secret, the rest)>
fn gp_join_token(secret string, cluster string, expires i64) string {
	body := 'cxjt1.${cluster}.${expires}'
	return '${body}.${hmac.new(secret.bytes(), body.bytes(), sha256.sum, sha256.block_size).hex()}'
}

// proc-self-join (cx-private#2036 row O3, slice S7 piece 1): see the header
fn gp_run_self_join(seed u64) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_selfjoin_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	secret := 'gp-self-join-secret-${seed}-0123456789'
	os.setenv('CX_GRP_JOIN_SECRET', secret, true)
	exp := time.now().unix() + 3600
	os.setenv('CX_GRP_JOIN_TOKEN', gp_join_token(secret, 'c1', exp), true)
	os.setenv('CX_GRP_JOIN_FORGED', gp_join_token('another-secret-0123456789', 'c1', exp), true)
	base := gp_free_base(8)
	mut ds := []GpDaemon{}
	for i in 1 .. 5 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	// daemon 1 alone in the first configuration; every other names daemon 1
	// and itself with joins=true — no daemon's config names a later one
	for d in ds {
		mut vs := ' [voter id=1 url="xsp://127.0.0.1:${ds[0].xport}" did="${dids[0]}"]'
		if d.id > 1 {
			vs += ' [voter id=${d.id} url="xsp://127.0.0.1:${d.xport}" did="${dids[d.id - 1]}" joins=true]'
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [cluster name="c1" join-secret-env="CX_GRP_JOIN_SECRET"]
    [group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${vs}]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${vs}]]]') or {
			panic(err)
		}
	}
	logs := fn (d GpDaemon) string {
		return os.read_file('${d.dir}/serve.log') or { '' }
	}
	wait_log := fn [logs] (d GpDaemon, s string, ms int) bool {
		for _ in 0 .. ms / 50 {
			if logs(d).contains(s) {
				return true
			}
			time.sleep(50 * time.millisecond)
		}
		return false
	}
	mut why := gp_start_with(mut ds[0], ' --init')
	if why == '' && !wait_log(ds[0], 'cluster initialised by node 1', 30000) {
		why = 'daemon 1 did not record the cluster: ${logs(ds[0]).trim_space().split_into_lines().last()}'
	}
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n"
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${gp_cx()} --allow-all ${p}').output
	}
	// the writer, through group g, from before the first join to after the leave
	hist := os.join_path(root, 'writer.txt')
	wpid := if why == '' {
		os.write_file(os.join_path(root, 'w.cx'), libs +
			'[?let [= \$j ${gp_open_line(ds[..1], cdid)}]\n' +
			'  [?for [in \$i [\$range 1 1000000]] [yield\n' +
			'    [?let [= \$t0 [\$string [\$time:instant-now]]]\n' +
			'          [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]]\n' +
			'          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " \$t0 " -1 0\\n"]]]\n' +
			'        [else [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " \$t0 " " \$t1 " " [\$string \$r@seq] "\\n"]]]]]]]]\n') or {
			panic(err)
		}
		os.execute('${gp_cx()} --allow-all ${root}/w.cx >${root}/w.log 2>&1 & echo \$!').output.trim_space().int()
	} else {
		0
	}
	t_start := time.now().unix_nano()
	time.sleep(1 * time.second)
	// daemons 2 and 3 join one after the other
	for k in 1 .. 3 {
		if why == '' {
			why = gp_start_with(mut ds[k],
				' --join xsp://127.0.0.1:${ds[0].xport} --join-token-env CX_GRP_JOIN_TOKEN')
		}
		if why == '' && !wait_log(ds[k], 'node ${k + 1} joined through', 60000) {
			why = 'daemon ${k + 1} did not join: ${logs(ds[k]).trim_space().split_into_lines().last()}'
		}
		gp_sample_rss(mut ds)
		time.sleep(1 * time.second)
	}
	// a fourth with a forged token is refused, naming the signature
	if why == '' {
		why = gp_start_with(mut ds[3],
			' --join xsp://127.0.0.1:${ds[0].xport} --join-token-env CX_GRP_JOIN_FORGED')
	}
	if why == '' && !wait_log(ds[3], 'join failed', 60000) {
		why = 'daemon 4 (a forged token) was not refused: ${logs(ds[3]).trim_space().split_into_lines().last()}'
	}
	if why == '' && !logs(ds[3]).contains('signature') {
		why = 'daemon 4 was refused for another reason: ${logs(ds[3]).trim_space().split_into_lines().last()}'
	}
	if ds[3].pid > 0 {
		os.execute('kill -9 ${ds[3].pid}')
		ds[3].pid = 0
	}
	// daemon 3 leaves: a voter change by daemon 1's identity (a voter, so no
	// token), then its [node op=leave]
	if why == '' {
		urls := ds[..3].map('xsp://127.0.0.1:${it.xport}').join(' ')
		left := run('leave', libs +
			'[?let [= \$s [\$store:open-opts "${at1}" {xsp-did: "${dids[0]}" xsp-seed-env: "CX_GRP_SEED_1"}]]\n' +
			'      [= \$a [\$store:group-change \$s "g" [voters [voter id="1"] [voter id="2"]]]]\n' +
			'      [= \$b [\$store:group-change \$s "placement" [voters [voter id="1"] [voter id="2"]]]]\n' +
			'      [= \$p [\$journal:open "${at1}" "system" {group: "placement" group-voters: "${urls}" xsp-did: "${dids[0]}" xsp-seed-env: "CX_GRP_SEED_1"}]]\n' +
			'      [= \$c [\$journal:append \$p [node op="leave" id="3"] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n' +
			'  [left \$a \$b \$c]]\n')
		if left.count('group-conf') < 2 || !left.contains('[entry') {
			why = 'daemon 3 did not leave: ${left.trim_space()}'
		}
	}
	time.sleep(1 * time.second)
	if wpid > 0 {
		os.execute('kill ${wpid}')
	}
	t_end := time.now().unix_nano()
	time.sleep(1 * time.second)
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid}')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	mut refused := 0
	mut nack := 0
	mut acked := map[string]int{}
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	for l in lines {
		f := l.split(' ')
		if f.len < 4 {
			continue
		}
		if f[2] == '-1' {
			refused++
			continue
		}
		nack++
		acked[f[0]] = f[3].int()
	}
	if why == '' && refused > 0 {
		why = '${refused} append(s) failed across the joins and the leave'
	}
	if why == '' && nack == 0 {
		why = 'no append was acknowledged'
	}
	// the staying voters' chains: identical, verified, every acknowledged append at its seq
	c1 := gp_chain(ds[0].dir, root)
	c2 := gp_chain(ds[1].dir, root)
	if why == '' && (!c1.contains('verify valid=true') || !c2.contains('verify valid=true')) {
		why = "a staying voter's chain does not verify"
	}
	e1 := gp_entry_lines(c1)
	if why == '' && e1 != gp_entry_lines(c2) {
		why = 'daemons 1 and 2 hold different chains (${e1.len} and ${gp_entry_lines(c2).len} entries)'
	}
	mut at := map[string]int{}
	for l in e1 {
		at[l.all_after(' ')] = l.all_before(' ').int()
	}
	mut lost := 0
	for v, sq in acked {
		if (at[v] or { -1 }) != sq {
			lost++
			if why == '' {
				why = 'acknowledged ${v} at seq ${sq} is at ${at[v] or { -1 }} in the chain'
			}
		}
	}
	// the placement journal as daemon 1 holds it
	pl := run('place', libs + "[?lib 'cx-stdlib/env']\n" +
		'[?let [= \$j [\$journal:open "file://${ds[0].dir}/store" "system" {create: "false" read-only: "true"}]]\n' +
		'  [?for [in \$e [\$journal:since \$j 1 "cx:placement"]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "node op=" [\$string \$e/event/node/@op] " id=" [\$string \$e/event/node/@id]]]]]]\n')
	nodes :=
		pl.split_into_lines().filter(it.starts_with('node op=') && !it.starts_with('node op= '))
	want := ['node op=init id=1', 'node op=join id=2', 'node op=join id=3', 'node op=leave id=3']
	if why == '' && nodes != want {
		why = 'the placement journal records ${nodes} (want ${want})'
	}
	mut peak := 0
	for d in ds {
		if d.peak_kib > peak {
			peak = d.peak_kib
		}
	}
	secs := f64(t_end - t_start) / 1e9
	res := if why == '' { 'pass' } else { 'fail' }
	return "[run part=proc scenario=proc-self-join seed=${seed} nodes=4 joined=2 refused-joins=1 left=1 failed=${refused} appends=${lines.len} acked=${nack} lost=${lost} appends-per-s=${f64(nack) / secs:.1f} peak-rss-mb=${peak / 1024} result=${res} why='${why.replace("'",
		'"')}']"
}

// gp_tls_issue — openssl: `name`.crt / `name`.key under `dir`, signed by the
// CA in `dir` (ca.crt / ca.key; made first when absent), for localhost and
// 127.0.0.1; '' or why it failed
fn gp_tls_issue(dir string, name string) string {
	o := 'openssl'
	if !os.exists('${dir}/ca.crt') {
		os.write_file('${dir}/ca.ext', 'basicConstraints=critical,CA:TRUE\nkeyUsage=critical,keyCertSign,cRLSign\n') or {
			return err.msg()
		}
		for c in ['${o} req -new -newkey rsa:2048 -nodes -keyout ${dir}/ca.key -out ${dir}/ca.csr -subj /CN=cx-gp-test-ca',
			'${o} x509 -req -in ${dir}/ca.csr -signkey ${dir}/ca.key -out ${dir}/ca.crt -days 2 -extfile ${dir}/ca.ext'] {
			r := os.execute('${c} 2>&1')
			if r.exit_code != 0 {
				return 'the CA: ${c}: ${r.output.trim_space()}'
			}
		}
	}
	os.write_file('${dir}/node.ext', 'basicConstraints=CA:FALSE\nkeyUsage=critical,digitalSignature,keyEncipherment\nextendedKeyUsage=serverAuth,clientAuth\nsubjectAltName=DNS:localhost,IP:127.0.0.1\n') or {
		return err.msg()
	}
	for c in ['${o} req -new -newkey rsa:2048 -nodes -keyout ${dir}/${name}.key -out ${dir}/${name}.csr -subj /CN=localhost',
		'${o} x509 -req -in ${dir}/${name}.csr -CA ${dir}/ca.crt -CAkey ${dir}/ca.key -CAcreateserial -out ${dir}/${name}.crt -days 2 -extfile ${dir}/node.ext'] {
		r := os.execute('${c} 2>&1')
		if r.exit_code != 0 {
			return '${name}: ${c}: ${r.output.trim_space()}'
		}
	}
	return ''
}

// gp_start_tls — gp_start_with for a daemon whose listeners serve TLS (its
// health answered over https; the certificate is the scenario's, not checked)
fn gp_start_tls(mut d GpDaemon, extra string) string {
	path := os.join_path(d.dir, 'serve.cx')
	bin := if d.bin != '' { d.bin } else { gp_cx() }
	r := os.execute('${bin} store-serve --config ${path} --allow-all${extra} >>${d.dir}/serve.log 2>&1 & echo \$!')
	d.pid = r.output.trim_space().int()
	if d.pid <= 0 {
		return 'daemon ${d.id} did not start: exit ${r.exit_code}: ${r.output}'
	}
	for _ in 0 .. 100 {
		h := os.execute('curl -sk -o /dev/null -w "%{http_code}" --max-time 2 https://127.0.0.1:${d.hport}/cx-store/v1/health')
		if h.output.trim_space() == '200' {
			return ''
		}
		time.sleep(100 * time.millisecond)
	}
	log := os.read_file('${d.dir}/serve.log') or { '' }
	return 'daemon ${d.id} did not come up over TLS: ${log.split_into_lines().last()}'
}

// proc-tls-rotate (cx-private#2036 row O3, slice S7 piece 7): see the header
fn gp_run_tls_rotate(seed u64) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_tls_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cdid := code.did_key_from_seed(hex.decode(gp_client_seed) or { panic(err) }) or { panic(err) }
	secret := 'gp-tls-rotate-secret-${seed}-0123456789'
	os.setenv('CX_GRP_JOIN_SECRET', secret, true)
	os.setenv('CX_GRP_JOIN_TOKEN', gp_join_token(secret, 'c1', time.now().unix() + 3600), true)
	tls := os.join_path(root, 'tls')
	os.mkdir_all(tls) or { panic(err) }
	mut why := ''
	for i in 1 .. 5 {
		if why == '' {
			why = gp_tls_issue(tls, 'n${i}')
		}
	}
	if why == '' {
		why = gp_tls_issue(tls, 'n1b')
	}
	os.setenv('CX_STORE_TLS_CA', '${tls}/ca.crt', true)
	defer {
		os.unsetenv('CX_STORE_TLS_CA')
	}
	base := gp_free_base(8)
	mut ds := []GpDaemon{}
	for i in 1 .. 5 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		os.cp('${tls}/n${i}.crt', '${dir}/tls.crt') or {}
		os.cp('${tls}/n${i}.key', '${dir}/tls.key') or {}
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	for d in ds {
		mut vs := ' [voter id=1 url="xsps://localhost:${ds[0].xport}" did="${dids[0]}"]'
		if d.id > 1 {
			vs += ' [voter id=${d.id} url="xsps://localhost:${d.xport}" did="${dids[d.id - 1]}" joins=true]'
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [tls cert="${d.dir}/tls.crt" key="${d.dir}/tls.key"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [cluster name="c1" join-secret-env="CX_GRP_JOIN_SECRET"]
    [group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${vs}]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${vs}]]]') or {
			panic(err)
		}
	}
	logs := fn (d GpDaemon) string {
		return os.read_file('${d.dir}/serve.log') or { '' }
	}
	wait_log := fn [logs] (d GpDaemon, s string, ms int) bool {
		for _ in 0 .. ms / 50 {
			if logs(d).contains(s) {
				return true
			}
			time.sleep(50 * time.millisecond)
		}
		return false
	}
	if why == '' {
		why = gp_start_tls(mut ds[0], ' --init')
	}
	if why == '' && !wait_log(ds[0], 'cluster initialised by node 1', 30000) {
		why = 'daemon 1 did not record the cluster: ${logs(ds[0]).trim_space().split_into_lines().last()}'
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n"
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${gp_cx()} --allow-all ${p} 2>&1').output
	}
	open1 := '[\$journal:open "cx-store://localhost:${ds[0].xport}/m" "t" {group: "g" group-voters: "xsps://localhost:${ds[0].xport}" xsp-did: "${cdid}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	hist := os.join_path(root, 'writer.txt')
	wpid := if why == '' {
		os.write_file(os.join_path(root, 'w.cx'), libs + '[?let [= \$j ${open1}]\n' +
			'  [?for [in \$i [\$range 1 1000000]] [yield\n' +
			'    [?let [= \$t0 [\$string [\$time:instant-now]]]\n' +
			'          [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]]\n' +
			'          [= \$t1 [\$string [\$time:instant-now]]]\n' + '      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " \$t0 " -1 0 " [\$string \$e] "\\n"]]]\n' +
			'        [else [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " \$t0 " " \$t1 " " [\$string \$r@seq] "\\n"]]]]]]]]\n') or {
			panic(err)
		}
		os.execute('${gp_cx()} --allow-all ${root}/w.cx >${root}/w.log 2>&1 & echo \$!').output.trim_space().int()
	} else {
		0
	}
	t_start := time.now().unix_nano()
	time.sleep(1 * time.second)
	for k in 1 .. 3 {
		if why == '' {
			why = gp_start_tls(mut ds[k], ' --join xsps://localhost:${ds[0].xport} --join-token-env CX_GRP_JOIN_TOKEN')
		}
		if why == '' && !wait_log(ds[k], 'node ${k + 1} joined through', 60000) {
			why = 'daemon ${k + 1} did not join over TLS: ${logs(ds[k]).trim_space().split_into_lines().last()}'
		}
		time.sleep(1 * time.second)
	}
	// a fourth that does not trust the CA: refused at the handshake
	if why == '' {
		ds[3].bin = 'env -u CX_STORE_TLS_CA ${gp_cx()}'
		why = gp_start_tls(mut ds[3], ' --join xsps://localhost:${ds[0].xport} --join-token-env CX_GRP_JOIN_TOKEN')
	}
	if why == '' && !wait_log(ds[3], 'join failed', 90000) {
		why = 'daemon 4 (no trust) was not refused: ${logs(ds[3]).trim_space().split_into_lines().last()}'
	}
	if ds[3].pid > 0 {
		os.execute('kill -9 ${ds[3].pid}')
		ds[3].pid = 0
	}
	// daemon 1's certificate is replaced (same CA) and reloaded
	old_pem := os.read_file('${ds[0].dir}/tls.crt') or { '' }
	new_pem := os.read_file('${tls}/n1b.crt') or { '' }
	if why == '' {
		os.cp('${tls}/n1b.key', '${ds[0].dir}/tls.key.new') or {}
		os.cp('${tls}/n1b.crt', '${ds[0].dir}/tls.crt.new') or {}
		os.mv('${ds[0].dir}/tls.key.new', '${ds[0].dir}/tls.key') or {}
		os.mv('${ds[0].dir}/tls.crt.new', '${ds[0].dir}/tls.crt') or {}
		os.execute('kill -HUP ${ds[0].pid}')
		if !wait_log(ds[0], 'certificate rotation recorded', 60000) {
			why = 'daemon 1 did not record its rotation: ${logs(ds[0]).trim_space().split_into_lines().last()}'
		}
	}
	// a fresh client (a new handshake, against the second certificate)
	if why == '' {
		fresh := run('fresh', libs + '[?let [= \$j ${open1}]\n' +
			'  [\$journal:append \$j [like i="fresh"] {actor: "u" authority: "a"}]]\n')
		if !fresh.contains('seq') || fresh.contains('[err') {
			why = 'a fresh client after the rotation did not append: ${fresh.trim_space().limit(300)}'
		}
	}
	time.sleep(1 * time.second)
	if wpid > 0 {
		os.execute('kill ${wpid}')
	}
	t_end := time.now().unix_nano()
	time.sleep(1 * time.second)
	for mut d in ds {
		if d.pid > 0 {
			os.execute('kill ${d.pid}')
		}
	}
	for _ in 0 .. 50 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	for mut d in ds {
		d.pid = 0
	}
	mut refused := 0
	mut nack := 0
	mut first_refusal := ''
	mut acked := map[string]int{}
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	for l in lines {
		f := l.split(' ')
		if f.len < 4 {
			continue
		}
		if f[2] == '-1' {
			refused++
			if first_refusal == '' {
				first_refusal = l.limit(240)
			}
			continue
		}
		nack++
		acked[f[0]] = f[3].int()
	}
	if why == '' && refused > 0 {
		why = '${refused} append(s) failed across the joins and the rotation (first: ${first_refusal})'
	}
	if why == '' && nack == 0 {
		why = 'no append was acknowledged: ${(os.read_file('${root}/w.log') or { '' }).trim_space().limit(300)}'
	}
	c1 := gp_chain(ds[0].dir, root)
	mut lost := 0
	for k in 1 .. 3 {
		ck := gp_chain(ds[k].dir, root)
		if why == '' && (!c1.contains('verify valid=true') || !ck.contains('verify valid=true')) {
			why = "a voter's chain does not verify"
		}
		if why == '' && gp_entry_lines(c1) != gp_entry_lines(ck) {
			why = 'daemons 1 and ${k + 1} hold different chains'
		}
	}
	mut at := map[string]int{}
	for l in gp_entry_lines(c1) {
		at[l.all_after(' ')] = l.all_before(' ').int()
	}
	for v, sq in acked {
		if (at[v] or { -1 }) != sq {
			lost++
			if why == '' {
				why = 'acknowledged ${v} at seq ${sq} is at ${at[v] or { -1 }} in the chain'
			}
		}
	}
	pl := run('place', libs + "[?lib 'cx-stdlib/env']\n" +
		'[?let [= \$j [\$journal:open "file://${ds[0].dir}/store" "system" {create: "false" read-only: "true"}]]\n' +
		'  [?for [in \$e [\$journal:since \$j 1 "cx:placement"]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "node op=" [\$string \$e/event/node/@op] " id=" [\$string \$e/event/node/@id] " cert=" [\$string \$e/event/node/@cert]]]]]]\n')
	nodes := pl.split_into_lines().filter(it.starts_with('node op=') && !it.starts_with('node op= '))
	fp := fn (pem string) string {
		return if pem == '' { '' } else { sha256.hexhash(pem)[..16] }
	}
	fp2 := fp(os.read_file('${tls}/n2.crt') or { '' })
	fp3 := fp(os.read_file('${tls}/n3.crt') or { '' })
	want := ['node op=init id=1 cert=${fp(old_pem)}', 'node op=join id=2 cert=${fp2}',
		'node op=join id=3 cert=${fp3}', 'node op=rotate id=1 cert=${fp(new_pem)}']
	if why == '' && nodes != want {
		why = 'the placement journal records ${nodes} (want ${want})'
	}
	secs := f64(t_end - t_start) / 1e9
	res := if why == '' { 'pass' } else { 'fail' }
	return "[run part=proc scenario=proc-tls-rotate seed=${seed} nodes=4 joined=2 refused-joins=1 rotated=1 failed=${refused} appends=${lines.len} acked=${nack} lost=${lost} appends-per-s=${f64(nack) / secs:.1f} result=${res} why='${why.replace("'",
		'"')}']"
}

// proc-operator (cx-private#2036 row O3, slice S7 piece 4): the operator's run
// loop against three self-joined daemons and a fake Kubernetes API server.
// The CxStoreCluster asks for a new version: round 1 moves the StatefulSet
// template's image and drains one node (each group's lease moved off it,
// over the store wire, while a writer appends through group g); round 2 sees
// that node hold no lease and restarts its Pod (a DELETE at the API). Asserts
// zero failed appends, round 2 restarting the drained node (its status shows
// no lease), and exactly those two API writes.
struct GpFakeApi {
mut:
	mu      &sync.Mutex = sync.new_mutex()
	writes  []string
	cluster string
	sts     string
	pods    string
}

fn (mut f GpFakeApi) handle(req http.Request) http.Response {
	f.mu.lock()
	defer {
		f.mu.unlock()
	}
	if req.method != .get {
		f.writes << '${req.method} ${req.url.all_before('?')}'
		// the API server applies a template patch: the next read sees the image
		if req.method == .patch && req.url.ends_with('/statefulsets/cxs')
			&& req.data.contains('r/cxstore:2') {
			f.sts = f.sts.replace('r/cxstore:1', 'r/cxstore:2')
		}
	}
	body := match true {
		req.url.contains('/cxstoreclusters/') { f.cluster }
		req.url.contains('/statefulsets/') { f.sts }
		req.url.contains('/pods?') { f.pods }
		else { '{}' }
	}

	return http.new_response(body: body)
}

fn gp_run_operator(seed u64) string {
	root := os.join_path(os.temp_dir(), 'cx_gp_operator_${seed}_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, sd in gp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', gp_client_seed, true)
	cseed := hex.decode(gp_client_seed) or { panic(err) }
	cdid := code.did_key_from_seed(cseed) or { panic(err) }
	secret := 'gp-operator-secret-${seed}-0123456789'
	os.setenv('CX_GRP_JOIN_SECRET', secret, true)
	os.setenv('CX_GRP_JOIN_TOKEN', gp_join_token(secret, 'c1', time.now().unix() + 3600), true)
	base := gp_free_base(6)
	mut ds := []GpDaemon{}
	for i in 1 .. 4 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
		}
	}
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	for d in ds {
		mut vs := ' [voter id=1 url="xsp://127.0.0.1:${ds[0].xport}" did="${dids[0]}"]'
		if d.id > 1 {
			vs += ' [voter id=${d.id} url="xsp://127.0.0.1:${d.xport}" did="${dids[d.id - 1]}" joins=true]'
		}
		os.write_file(os.join_path(d.dir, 'serve.cx'), '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [stores [store name="m" url="file://${d.dir}/store"]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    [cluster name="c1" join-secret-env="CX_GRP_JOIN_SECRET"]
    [group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${vs}]
    [group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${vs}]]]') or {
			panic(err)
		}
	}
	logs := fn (d GpDaemon) string {
		return os.read_file('${d.dir}/serve.log') or { '' }
	}
	wait_log := fn [logs] (d GpDaemon, s string, ms int) bool {
		for _ in 0 .. ms / 50 {
			if logs(d).contains(s) {
				return true
			}
			time.sleep(50 * time.millisecond)
		}
		return false
	}
	mut why := gp_start_with(mut ds[0], ' --init')
	if why == '' && !wait_log(ds[0], 'cluster initialised by node 1', 30000) {
		why = 'daemon 1 did not record the cluster'
	}
	for k in 1 .. 3 {
		if why == '' {
			why = gp_start_with(mut ds[k],
				' --join xsp://127.0.0.1:${ds[0].xport} --join-token-env CX_GRP_JOIN_TOKEN')
		}
		if why == '' && !wait_log(ds[k], 'node ${k + 1} joined through', 60000) {
			why = 'daemon ${k + 1} did not join: ${logs(ds[k]).trim_space().split_into_lines().last()}'
		}
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/time' as=time]\n"
	hist := os.join_path(root, 'writer.txt')
	wpid := if why == '' {
		os.write_file(os.join_path(root, 'w.cx'), libs +
			'[?let [= \$j ${gp_open_line(ds, cdid)}]\n' +
			'  [?for [in \$i [\$range 1 1000000]] [yield\n' +
			'    [?let [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]]\n' +
			'      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " -1\\n"]]]\n' +
			'        [else [\$io:append-file "${hist}" [\$concat "w" [\$string \$i] " " [\$string \$r@seq] "\\n"]]]]]]]]\n') or {
			panic(err)
		}
		os.execute('${gp_cx()} --allow-all ${root}/w.cx >${root}/w.log 2>&1 & echo \$!').output.trim_space().int()
	} else {
		0
	}
	time.sleep(1 * time.second)
	pod := fn (n int) string {
		return '{"metadata":{"name":"cxs-${n}"},"spec":{"containers":[{"name":"cx-store","image":"r/cxstore:1"}]},"status":{"conditions":[{"type":"Ready","status":"True"}]}}'
	}
	mut f := &GpFakeApi{
		cluster: '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"version":"2","nodes":3}}'
		sts:     '{"metadata":{"name":"cxs","namespace":"db"},"spec":{"replicas":3,"template":{"spec":{"containers":[{"name":"cx-store","image":"r/cxstore:1"}]}}}}'
		pods:    '{"items":[${pod(0)},${pod(1)},${pod(2)}]}'
	}
	mut srv := &http.Server{
		addr: '127.0.0.1:0'
		// a listener made here: a zero listener's address is fd 0's, and with
		// stdin a socket listen_and_serve took it for one already open and never
		// listened (a 'unix addr has no port' panic)
		listener:       net.listen_tcp(.ip, '127.0.0.1:0') or { panic(err) }
		handler:        f
		accept_timeout: 200 * time.millisecond
	}
	spawn srv.listen_and_serve()
	srv.wait_till_running(max_retries: 3000) or { panic(err) }
	defer {
		srv.close()
	}
	aport := srv.listener.addr() or { panic(err) }.port() or { panic(err) }
	api := store.K8sApi{
		base: 'http://127.0.0.1:${aport}'
	}
	mut sio := &store.OpStoreXsp{
		did:         cdid
		seed:        cseed
		join_secret: secret.bytes()
		cluster:     'c1'
	}
	for i, d in ds {
		sio.addrs['cxs-${i}'] = store.OpPodAddr{
			http: '127.0.0.1:${d.hport}'
			xsp:  'xsp://127.0.0.1:${d.xport}'
		}
	}
	// this process is the operator: granted everything unless
	// CX_GRP_OPERATOR_CAPS names a grant spec (as --allow= takes) to try a
	// narrower one
	ocaps := os.getenv('CX_GRP_OPERATOR_CAPS')
	if ocaps == '' {
		code.caps_set_all()
	} else {
		code.caps_apply_spec(ocaps) or { panic(err) }
	}
	mut st := store.OpRoundState{}
	mut drained := ''
	if why == '' {
		r1 := store.store_operator_round(api, mut sio, 'db', 'cxs', ['g'], 60_000, 0, mut st) or {
			why = 'round 1: ${err.msg()}'
			store.OpRound{}
		}
		acts := r1.actions.map('${it.kind} ${it.node}')
		if why != '' {
		} else if acts.len != 1 || !acts[0].starts_with('drain ') {
			why = 'round 1 did ${acts} (want one drain)'
		} else {
			drained = r1.actions[0].node
		}
	}
	if why == '' {
		r2 := store.store_operator_round(api, mut sio, 'db', 'cxs', ['g'], 60_000, 1000, mut st) or {
			why = 'round 2: ${err.msg()}'
			store.OpRound{}
		}
		acts := r2.actions.map('${it.kind} ${it.node}')
		if why == '' && acts != ['restart ${drained}'] {
			why = 'round 2 did ${acts} (want restart ${drained})'
		}
	}
	time.sleep(1 * time.second)
	if wpid > 0 {
		os.execute('kill ${wpid}')
	}
	f.mu.lock()
	writes := f.writes.clone()
	f.mu.unlock()
	want := ['PATCH /apis/apps/v1/namespaces/db/statefulsets/cxs',
		'DELETE /api/v1/namespaces/db/pods/${drained}']
	if why == '' && writes != want {
		why = 'the API saw ${writes} (want ${want})'
	}
	lines := (os.read_file(hist) or { '' }).split_into_lines()
	failed := lines.filter(it.ends_with(' -1')).len
	acked := lines.len - failed
	if why == '' && failed > 0 {
		why = '${failed} append(s) failed across the drain'
	}
	if why == '' && acked == 0 {
		why = 'no append was acknowledged'
	}
	res := if why == '' { 'pass' } else { 'fail' }
	return "[run part=proc scenario=proc-operator seed=${seed} nodes=3 drained=${drained} failed=${failed} acked=${acked} api-writes=${writes.len} result=${res} why='${why.replace("'",
		'"')}']"
}
