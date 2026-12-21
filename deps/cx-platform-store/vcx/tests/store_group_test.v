module main

import code
import crypto.sha256
import encoding.hex
import net
import os
import testenv
import time

#include <fcntl.h>

fn C.fcntl(fd i32, cmd i32, arg ...voidptr) i32

// cx-private#784 S2 (distributed_store.md §5.2): a replication group of three
// `cx store-serve` daemons on this box, each a voter with its own store, its
// own group log and its own identity. A client journal opened with group=
// appends through the leaseholder; every voter holds the same chain, byte
// for byte; the leaseholder is killed (kill -9) under load, a new one takes
// the appends, and no acknowledged append is lost — the killed voter comes
// back from its own log and holds the same chain again.

const grp_seeds = ['9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60',
	'4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb',
	'c5aa8df43f9f837bedb7442f31dcb7b166d38535076f094b85ce3a2e0b4458f7',
	'2222222222222222222222222222222222222222222222222222222222222222'] // RFC 8032 TESTs 1-3, and a fourth

struct GrpDaemon {
	id    int
	hport int
	xport int
	dir   string
	joins bool // not in the group's first configuration (a voter change adds it)
	two   bool // a second group `h` (tenant `u`) beside `g`, the same voters
	zone  string // its zone in region us; the group then names survive=zone
	backup string // the store URL group g names as backup= (window 8)
	placed bool   // groups placement (tenant system), g1 and g2 (tenant t) in place of g (§5.4)
	split  bool   // placed, with g1 on daemons 1-3 and g2 on daemons 2-4 (placement on all)
	spare  bool   // placed, g1 and g2 on daemons 1-3, daemon 4 naming both as joins=true (placement on all)
	three  bool   // placed, with a third group g3 (tenant t) beside g1 and g2 on every daemon
mut:
	pid    int
	tether int = -1 // the write end of the daemon's stdin (#201): the test holds it; when the test dies it closes, and the daemon's --exit-on-stdin-eof drains it
}

// a base of 8 free ports in 28100-28419, a band no other test uses (27100
// overlapped the serve test's 27350-27449: a daemon of store_remote_umbrella
// failed to bind 27414 while these ran beside it): the salt varies per call (microseconds, not the
// clock's nanoseconds, which this box rounds to whole microseconds), and a
// base any of whose ports is taken (another test's daemons still exiting)
// is skipped
fn grp_base_port() int {
	salt0 := (u64(os.getpid()) * u64(2654435761) + u64(time.now().unix_nano() / 1000)) % 40
	for k in 0 .. 40 {
		base := 28100 + int((salt0 + u64(k)) % 40) * 8
		mut free := true
		for p in base .. base + 8 {
			mut l := net.listen_tcp(.ip, '127.0.0.1:${p}') or {
				free = false
				break
			}
			l.close() or {}
		}
		if free {
			return base
		}
	}
	return 28100 + int(salt0) * 8
}

// grp_voters — the [voter …] list of daemons `all`
fn grp_voters(all []GrpDaemon, dids []string) string {
	mut voters := ''
	for o in all {
		voters += ' [voter id=${o.id} url="xsp://127.0.0.1:${o.xport}" did="${dids[o.id - 1]}"${if o.joins {
			' joins=true'
		} else {
			''
		}}${if o.zone != '' {
			' zone="${o.zone}" region="us"'
		} else {
			''
		}}]'
	}
	return voters
}

// the drain grace of a test daemon ([timeouts drain-ms]): a TERMed daemon holds its
// listeners open this long before it drains and exits, 5 s by default — and every
// function's grp_down TERMs its daemons and waits for them (cx-platform-store#178
// slice 2: ~25 functions x 5 s). No function reads the grace; the drain after it
// (what a voter applied reaches its journal before it exits) is the same.
const grp_drain_ms = 500

fn grp_cfg(d GrpDaemon, all []GrpDaemon, dids []string) string {
	mut voters := grp_voters(all, dids)
	// spare: g1 and g2 on daemons 1-3; daemon 4 names itself joins=true
	gv := grp_voters(all.filter(it.id <= 3), dids) + if d.spare && d.id == 4 {
		' [voter id=4 url="xsp://127.0.0.1:${d.xport}" did="${dids[3]}" joins=true]'
	} else {
		''
	}
	if d.zone != '' {
		voters = ' survive="zone"' + voters
	}
	if d.backup != '' {
		voters = ' backup="${d.backup}"' + voters
	}
	return '[cxstore-service
  [bind addr="127.0.0.1:${d.hport}"]
  [timeouts drain-ms=${grp_drain_ms}]
  [stores [store name="m" url="file://${d.dir}/store"${grp_kek_attr()}]]
  [xsp enabled=true addr="127.0.0.1:${d.xport}"
    [identity did="${dids[d.id - 1]}" seed-env="CX_GRP_SEED_${d.id}"]
    ${if d.spare {
		'[group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${voters}]\n    [group name="g1" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${gv}]\n    [group name="g2" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${gv}]'
	} else if d.split {
		'[group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${voters}]' +
			(if d.id <= 3 { '\n    [group name="g1" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${grp_voters(all.filter(it.id <= 3), dids)}]' } else { '' }) +
			(if d.id >= 2 { '\n    [group name="g2" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${grp_voters(all.filter(it.id >= 2), dids)}]' } else { '' })
	} else if d.placed {
		'[group name="placement" node=${d.id} mount="m" tenant="system" dir="${d.dir}/group"${voters}]\n    [group name="g1" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${voters}]\n    [group name="g2" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${voters}]' +
			(if d.three { '\n    [group name="g3" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${voters}]' } else { '' })
	} else {
		'[group name="g" node=${d.id} mount="m" tenant="t" dir="${d.dir}/group"${grp_keep_attr()}${grp_logdur_attr()}${voters}]'
	}}${if d.two {
		'\n    [group name="h" node=${d.id} mount="m" tenant="u" dir="${d.dir}/group"${grp_logdur_attr()}${voters}]'
	} else {
		''
	}}]]'
}

// grp_keep_attr — the log a leaseholder keeps for a voter behind it
// (keep-bytes, cx-private#2060) when a test sets CX_GRP_TEST_KEEP_BYTES
fn grp_keep_attr() string {
	k := os.getenv('CX_GRP_TEST_KEEP_BYTES')
	return if k == '' { '' } else { ' keep-bytes=${k}' }
}

// grp_logdur_attr — the group log's device flush (log-durability, decision 95 (a))
// when a test sets CX_GRP_TEST_LOG_DURABILITY; unset, the daemon's default (full)
fn grp_logdur_attr() string {
	k := os.getenv('CX_GRP_TEST_LOG_DURABILITY')
	return if k == '' { '' } else { ' log-durability=${k}' }
}

// grp_kek_attr — the mount's at-rest key when a test sets
// CX_GRP_TEST_KEK_ID (a subject's data needs a store that can seal it)
fn grp_kek_attr() string {
	k := os.getenv('CX_GRP_TEST_KEK_ID')
	return if k == '' { '' } else { ' encrypt-key-id="${k}"' }
}

fn grp_start(mut d GrpDaemon, all []GrpDaemon, dids []string) {
	cfg := os.join_path(d.dir, 'serve.cx')
	os.write_file(cfg, grp_cfg(d, all, dids)) or { panic(err) }
	// #201: the daemon's stdin is a pipe this test holds (its tether), so a
	// killed test takes its daemons with it (--exit-on-stdin-eof, #648). The
	// shell backgrounds the daemon (it is reparented, so a killed daemon leaves
	// no zombie for `kill -0` to see) with stdin passed explicitly through fd 3,
	// and the held end is close-on-exec, so no later daemon or shell inherits it.
	grp_release(mut d)
	mut p := os.new_process('/bin/sh')
	p.set_args(['-c',
		'exec 3<&0; ${testenv.cx_bin()} store-serve --config ${cfg} --exit-on-stdin-eof --allow-all <&3 >>${d.dir}/serve.log 2>&1 & echo \$!'])
	p.set_redirect_stdio()
	p.run()
	out := p.stdout_slurp()
	p.wait()
	assert p.code == 0, out
	for i in 1 .. 3 {
		if p.stdio_fd[i] >= 0 {
			os.fd_close(p.stdio_fd[i])
		}
	}
	d.tether = p.stdio_fd[0]
	C.fcntl(d.tether, C.F_SETFD, C.FD_CLOEXEC)
	d.pid = out.trim_space().int()
	grp_track('daemon', d.pid)
	for _ in 0 .. 100 {
		h :=
			os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${d.hport}/cx-store/v1/health')
		if h.output.trim_space() == '200' {
			return
		}
		time.sleep(100 * time.millisecond)
	}
	panic('daemon ${d.id} did not come up: ${os.read_file('${d.dir}/serve.log') or { '' }}')
}

// grp_release (#201) — what the test's death does to one daemon: its tether
// closes. A daemon started with no tether (-1) is left running.
fn grp_release(mut d GrpDaemon) {
	if d.tether >= 0 {
		os.fd_close(d.tether)
		d.tether = -1
	}
}

// grp_gone — pid has exited within ms milliseconds
fn grp_gone(pid int, ms int) bool {
	for _ in 0 .. ms / 100 {
		if os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0 {
			return true
		}
		time.sleep(100 * time.millisecond)
	}
	return os.execute('kill -0 ${pid} 2>/dev/null').exit_code != 0
}

// #201: a daemon the group test starts ends with the test. Two voters are
// started; releasing the first (what a SIGKILL of the test does to its pipe)
// ends the first within 5 s while the second, started after it, runs on, so a
// later daemon does not hold an earlier one's tether open.
fn test_a_group_daemon_ends_when_its_test_dies() {
	base := grp_base_port()
	root := os.join_path(os.temp_dir(), 'cx_grp_tether_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		os.rmdir_all(root) or {}
	}
	mut dids := []string{}
	for i, s in grp_seeds {
		dids << code.did_key_from_seed(hex.decode(s) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', s, true)
	}
	mut ds := []GrpDaemon{}
	for i in 1 .. 3 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GrpDaemon{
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
	for mut d in ds {
		grp_start(mut d, ds, dids)
	}
	grp_release(mut ds[0])
	first_gone := grp_gone(ds[0].pid, 5000)
	second_up := os.execute('kill -0 ${ds[1].pid} 2>/dev/null').exit_code == 0
	assert first_gone, 'daemon 1 (pid ${ds[0].pid}) still runs 5 s after its test let go of it: a killed test leaves it orphaned'
	assert second_up, 'daemon 2 ended with daemon 1'
	grp_release(mut ds[1])
	assert grp_gone(ds[1].pid, 5000), 'daemon 2 (pid ${ds[1].pid}) still runs 5 s after its test let go of it'
}

// the voter that last announced it leads the group
fn grp_leader(ds []GrpDaemon) int {
	mut best := 0
	mut best_term := -1
	for d in ds {
		if d.pid == 0 {
			continue
		}
		log := os.read_file('${d.dir}/serve.log') or { continue }
		for l in log.split_into_lines() {
			if l.contains(if ds[0].placed { 'leads group placement in term ' } else { 'leads group g in term ' }) {
				t := l.all_after('in term ').int()
				if t > best_term {
					best_term = t
					best = d.id
				}
			}
		}
	}
	return best
}

// grp_group_leader — the daemon whose serve.log names it the leader of
// `group` in the highest term (0 when none does)
fn grp_group_leader(ds []GrpDaemon, group string) int {
	mut best := 0
	mut best_term := -1
	for d in ds {
		log := os.read_file('${d.dir}/serve.log') or { continue }
		for l in log.split_into_lines() {
			if l.contains('leads group ${group} in term ') {
				t := l.all_after('in term ').int()
				if t > best_term {
					best_term = t
					best = d.id
				}
			}
		}
	}
	return best
}

// a client program: N appends to the group, one line per acknowledged seq
const grp_client_seed = '1111111111111111111111111111111111111111111111111111111111111111'

fn grp_client(ds []GrpDaemon, first int, n int, out string) string {
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	return "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n" +
		'[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {group: "g" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [?for [in \$i [\$range ${first} ${first + n - 1}]] [yield\n' +
		'    [?match [\$journal:append \$j [like i=[\$string \$i]] {actor: "u" authority: "a"}]\n' +
		'      [case [err \$e] [\$io:append-file "${out}" [\$concat "ERR " \$e@code "\\n"]]]\n' +
		'      [else [\$io:append-file "${out}" [\$concat "OK " [\$string \$i] "\\n"]]]]]]]\n'
}

// each voter's chain, read from its store directory with the daemons down:
// the head hash and the payload `i` of every entry, in seq order
fn grp_chain(dir string, out string) string {
	prog := os.join_path(os.temp_dir(), 'cx_grp_read_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/journal']\n" +
		'[?let [= \$j [\$journal:open "file://${dir}/store" "t" {create: "false" read-only: "true"}]]\n' +
		'  [chain [head [\$journal:head \$j]] [verify [\$journal:verify \$j]]]]\n') or {
		panic(err)
	}
	r := os.execute('${testenv.cx_bin()} --allow-all ${prog}')
	os.write_file(out, r.output) or {}
	return r.output
}

fn test_a_group_of_three_daemons_replicates_and_survives_its_leaseholder_dying() {
	base := grp_base_port()
	root := os.join_path(os.temp_dir(), 'cx_grp_e2e_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut dids := []string{}
	for i, s in grp_seeds {
		dids << code.did_key_from_seed(hex.decode(s) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', grp_client_seed, true)
	mut ds := []GrpDaemon{}
	for i in 1 .. 4 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GrpDaemon{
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
	for mut d in ds {
		grp_start(mut d, ds, dids)
	}
	// a leader within 3 s
	for _ in 0 .. 60 {
		if grp_leader(ds) != 0 {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	assert grp_leader(ds) != 0, 'no voter leads the group'
	// 1. appends through the group
	acks := os.join_path(root, 'acks.txt')
	prog := os.join_path(root, 'c1.cx')
	os.write_file(prog, grp_client(ds, 1, 100, acks)) or { panic(err) }
	r1 := os.execute('${testenv.cx_bin()} --allow-all ${prog}')
	assert r1.exit_code == 0, r1.output
	a1 := os.read_file(acks) or { '' }
	assert a1.count('OK ') == 100, 'acknowledged ${a1.count('OK ')} of 100: ${a1.all_before('OK ')}'
	// 2. kill -9 the leaseholder while a second client appends
	prog2 := os.join_path(root, 'c2.cx')
	os.write_file(prog2, grp_client(ds, 101, 200, acks)) or { panic(err) }
	cl := os.execute('${testenv.cx_bin()} --allow-all ${prog2} >${root}/c2.out 2>&1 & echo \$!')
	cpid := cl.output.trim_space().int()
	grp_track('client', cpid)
	time.sleep(400 * time.millisecond)
	lead := grp_leader(ds)
	assert lead != 0
	os.execute('kill -9 ${ds[lead - 1].pid}')
	ds[lead - 1].pid = 0
	for _ in 0 .. 600 {
		if os.execute('kill -0 ${cpid} 2>/dev/null').exit_code != 0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	a2 := os.read_file(acks) or { '' }
	assert a2.count('OK ') == 300, 'acknowledged ${a2.count('OK ')} of 300 across the kill'
	// 3. the killed voter comes back from its own log
	grp_start(mut ds[lead - 1], ds, dids)
	// the restarted voter catches up from the others. Wait on every voter's
	// journal head, not on the clock: a fixed 3 s read voter 1 at seq=248 and
	// seq=249 on a loaded x86 box, with no append lost (cx-platform-store#100)
	sw := time.new_stopwatch()
	mut caught := 0
	for sw.elapsed().seconds() < 60 {
		caught = 0
		for d in ds {
			c := grp_chain(d.dir, os.join_path(root, 'catchup${d.id}.txt'))
			if c.contains('seq=300') || c.contains('seq="300"') {
				caught++
			}
		}
		if caught == ds.len {
			break
		}
		time.sleep(200 * time.millisecond)
	}
	eprintln('store_group_test: ${caught} of ${ds.len} voters read seq=300 after ${sw.elapsed().milliseconds()} ms')
	for d in ds {
		os.execute('kill ${d.pid} 2>/dev/null')
	}
	// a TERMed daemon drains what it has applied before it exits; read its
	// journal only after it is gone (a fixed 500 ms read voter 1 at seq=249
	// while the daemons were still draining on a loaded x86 box — after the
	// drain all three voters held seq=300: cx-platform-store#97)
	for d in ds {
		for _ in 0 .. 300 {
			if os.execute('kill -0 ${d.pid} 2>/dev/null').exit_code != 0 {
				break
			}
			time.sleep(100 * time.millisecond)
		}
	}
	for mut d in ds {
		d.pid = 0
	}
	// every voter holds the same verified chain, with every acknowledged append
	c1 := grp_chain(ds[0].dir, os.join_path(root, 'chain1.txt'))
	assert c1.contains('[chain'), c1
	assert c1.contains('seq=300') || c1.contains('seq="300"'), 'voter 1 head: ${c1}'
	for d in ds[1..] {
		c := grp_chain(d.dir, os.join_path(root, 'chain${d.id}.txt'))
		assert c == c1, 'voter ${d.id} chain differs:\n${c}\nvs\n${c1}'
	}
}

// ── S2b: reads, the history checker, voter changes ────────────────────────

// grp_up starts `n` daemons under `root` (ids 1..n); the ids in `joins` are
// not in the first configuration and know only themselves and the first
// voters. Returns once a voter leads.
fn grp_up(root string, n int, joins []int) ([]GrpDaemon, []string) {
	return grp_up_opt(root, n, joins, false)
}

fn grp_up_opt(root string, n int, joins []int, two bool) ([]GrpDaemon, []string) {
	return grp_up_z(root, n, joins, two, false)
}

// grp_up_z: zoned puts daemon i in zone a, b, c, … of region us under survive=zone
fn grp_up_z(root string, n int, joins []int, two bool, zoned bool) ([]GrpDaemon, []string) {
	return grp_up_all(root, n, joins, two, zoned, '')
}

// grp_up_all: backup names the store group g is copied to
fn grp_up_all(root string, n int, joins []int, two bool, zoned bool, backup string) ([]GrpDaemon, []string) {
	return grp_up_p(root, n, joins, two, zoned, backup, false)
}

fn grp_up_p(root string, n int, joins []int, two bool, zoned bool, backup string, placed bool) ([]GrpDaemon, []string) {
	return grp_up_s(root, n, joins, two, zoned, backup, placed, false)
}

fn grp_up_s(root string, n int, joins []int, two bool, zoned bool, backup string, placed bool, split bool) ([]GrpDaemon, []string) {
	return grp_up_m(root, n, joins, two, zoned, backup, placed, split, false)
}

fn grp_up_m(root string, n int, joins []int, two bool, zoned bool, backup string, placed bool, split bool, spare bool) ([]GrpDaemon, []string) {
	base := grp_base_port()
	mut dids := []string{}
	for i, s in grp_seeds {
		dids << code.did_key_from_seed(hex.decode(s) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', s, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', grp_client_seed, true)
	mut ds := []GrpDaemon{}
	for i in 1 .. n + 1 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GrpDaemon{
			id:    i
			hport: base + 2 * (i - 1)
			xport: base + 2 * (i - 1) + 1
			dir:   dir
			joins: i in joins
			two:   two
			zone:  if zoned { ['a', 'b', 'c', 'd', 'e'][i - 1] } else { '' }
			backup: backup
			placed: placed || split || spare
			split:  split
			spare:  spare
		}
	}
	for mut d in ds {
		// the first voters know one another; a joining daemon knows them and itself
		mut known := ds.filter(!it.joins)
		if d.joins {
			known << d
		}
		grp_start(mut d, known, dids)
	}
	for _ in 0 .. 200 {
		if grp_leader(ds) != 0 {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	if grp_leader(ds) == 0 {
		mut logs := ''
		for d in ds {
			logs += '--- daemon ${d.id}:\n${os.read_file('${d.dir}/serve.log') or { '' }}\n'
		}
		assert false, 'no voter leads the group within 10 s:\n${logs}'
	}
	return ds, dids
}

// What this file starts, it stops (box-p cs137b, p2sr35e, p2sr35f: cx
// clients of a failed function outlived the file and held make's output pipe
// 55 min). Every daemon grp_start starts and every client grp_run_bg starts
// is recorded (grp_pids_file: one pid a line, a file for daemons and one for
// clients, this test process's own); grp_down stops its daemons (SIGTERM,
// then SIGKILL past the drain) and every recorded client still running, on every path a function leaves by
// (its defers run on a failed assert too), and testsuite_end stops whatever
// is left once the file is done. A pid is signalled only while its command
// is still this door's cx (a recorded pid the OS has since reused is left
// alone).
fn grp_pids_file(kind string) string {
	return os.join_path(os.temp_dir(), 'cx_grp_${kind}_pids_${os.getpid()}')
}

fn grp_track(kind string, pid int) {
	if pid <= 0 {
		return
	}
	mut f := os.open_append(grp_pids_file(kind)) or { return }
	f.writeln('${pid}') or {}
	f.close()
}

// grp_ours — pid is alive and still runs this door's cx
fn grp_ours(pid int) bool {
	if pid <= 0 {
		return false
	}
	r := os.execute('ps -o command= -p ${pid}')
	return r.exit_code == 0 && r.output.trim_space().starts_with(testenv.cx_bin())
}

// grp_kill_hard — SIGCONT (a stopped process takes no SIGKILL action until
// it runs) then SIGKILL, and wait until it is gone (at most 2 s)
fn grp_kill_hard(pids []int) {
	mine := pids.filter(grp_ours(it))
	if mine.len == 0 {
		return
	}
	ps := mine.map(it.str()).join(' ')
	os.execute('kill -CONT ${ps} 2>/dev/null; kill -KILL ${ps} 2>/dev/null')
	for _ in 0 .. 20 {
		if mine.all(os.execute('kill -0 ${it} 2>/dev/null').exit_code != 0) {
			return
		}
		time.sleep(100 * time.millisecond)
	}
}

// grp_reap_tracked — stops every recorded process of `kind` that is still
// ours
fn grp_reap_tracked(kind string) {
	text := os.read_file(grp_pids_file(kind)) or { return }
	mut left := []int{}
	for l in text.split_into_lines() {
		p := l.trim_space().int()
		if p > 0 && p !in left {
			left << p
		}
	}
	grp_kill_hard(left)
}

fn testsuite_end() {
	for kind in ['client', 'daemon'] {
		grp_reap_tracked(kind)
		os.rm(grp_pids_file(kind)) or {}
	}
}

fn grp_down(mut ds []GrpDaemon) {
	for d in ds {
		if d.pid > 0 {
			os.execute('kill -CONT ${d.pid} 2>/dev/null; kill ${d.pid} 2>/dev/null')
		}
	}
	// a daemon drains for up to its drain-ms (grp_drain_ms) after SIGTERM
	for _ in 0 .. 80 {
		if ds.all(it.pid == 0 || os.execute('kill -0 ${it.pid} 2>/dev/null').exit_code != 0) {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	grp_kill_hard(ds.filter(it.pid > 0).map(it.pid))
	for mut d in ds {
		d.pid = 0
	}
	// and the clients this function started (another daemon set the same
	// function holds stays up: its own grp_down stops it)
	grp_reap_tracked('client')
}

fn grp_open_line(ds []GrpDaemon, at int, extra string) string {
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[at].xport}/m" "t" {group: "g" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"${extra}}]'
}

const grp_libs = "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/strings' as=strings]\n[?lib 'cx-stdlib/time' as=time]\n"

// the history clock (distributed_store.md §5.2, property 1; cx-platform-store#46):
// lincheck orders operations by these times, so they come from a clock that
// never steps. The wall clock does: the OS time sync sets it back (64 ms at
// 03:18:31 ET 11-02, which ordered a read that saw w131 before w130 was
// invoked). Each process reads the wall clock once, at its start, and adds
// its monotonic clock (ns) to it; the writer and the reader start together.
const grp_clock0 = '[= \$c0 [\$time:instant-now]] [= \$m0 [\$time:monotonic-now]]\n'
const grp_now = '[\$string [+ \$c0 [- [\$time:monotonic-now] \$m0]]]'

// a writer: appends w<first>..w<last>, one history line per append (times
// in ns on the history clock above)
fn grp_writer(ds []GrpDaemon, first int, last int, out string) string {
	return grp_libs + '[?let ' + grp_clock0 + '      [= \$j ${grp_open_line(ds, 0, '')}]\n' +
		'  [?for [in \$i [\$range ${first} ${last}]] [yield\n' +
		'    [?let [= \$t0 ' + grp_now + ']\n' +
		'          [= \$r [\$journal:append \$j [like i=[\$concat "w" [\$string \$i]]] {actor: "u" authority: "a"}]]\n' +
		'          [= \$t1 ' + grp_now + ']\n' +
		'      [?match \$r\n' +
		'        [case [err \$e] [\$io:append-file "${out}" [\$concat "[append agg=a val=w" [\$string \$i] " inv=" \$t0 " ret=-1 seq=0]\\n"]]]\n' +
		'        [else [\$io:append-file "${out}" [\$concat "[append agg=a val=w" [\$string \$i] " inv=" \$t0 " ret=" \$t1 " seq=" [\$string \$r@seq] "]\\n"]]]]]]]]\n'
}

// a reader: `n` linearizable reads of the whole aggregate, one history line
// per answered read
fn grp_reader(ds []GrpDaemon, at int, n int, out string) string {
	return grp_libs + '[?let ' + grp_clock0 + '      [= \$j ${grp_open_line(ds, at, ' group-read: "linearizable"')}]\n' +
		'  [?for [in \$k [\$range 1 ${n}]] [yield\n' +
		'    [?let [= \$t0 ' + grp_now + ']\n' +
		'          [= \$es [\$journal:since \$j 1]]\n' +
		'          [= \$t1 ' + grp_now + ']\n' +
		'          [= \$vals [?for [in \$e \$es] [where [= [\$name \$e] "entry"]] [yield [\$string \$e/event/like/@i]]]]\n' +
		'          [= \$bad [?for [in \$e \$es] [where [not [= [\$name \$e] "entry"]]] [yield 1]]]\n' +
		'      [?if [> [\$count \$bad] 0] [then [\$io:append-file "${out}.err" [\$concat [\$string \$es] "\\n"]]]\n' +
		'        [else [\$io:append-file "${out}" [\$concat "[read agg=a inv=" \$t0 " ret=" \$t1 " vals=\\"" [\$strings:join \$vals " "] "\\"]\\n"]]]]]]]]\n'
}

fn grp_run_bg(prog string, path string, log string) int {
	os.write_file(path, prog) or { panic(err) }
	r := os.execute('${testenv.cx_bin()} --allow-all ${path} >${log} 2>&1 & echo \$!')
	pid := r.output.trim_space().int()
	grp_track('client', pid)
	return pid
}

fn grp_wait_pids(pids []int, secs int) {
	for _ in 0 .. secs * 10 {
		if pids.all(os.execute('kill -0 ${it} 2>/dev/null').exit_code != 0) {
			return
		}
		time.sleep(100 * time.millisecond)
	}
}

// Property 1 (§5.2) on three daemons: a writer and a linearizable reader run
// while the leaseholder is killed (kill -9); their history, graded by
// tooling/lincheck.cx, is linearizable.
// cx-platform-store#46: every operation of the property-1 history is stamped on
// the history clock (start wall clock + monotonic ns), never on the wall clock
// itself, which the OS time sync sets back (distributed_store.md §5.2,
// property 1's grading; lincheck.cx's header). Red on the stamping it replaces:
// the writer and the reader read [$time:instant-now] at every operation.
fn test_the_history_is_stamped_on_a_clock_that_never_steps() {
	ds := [GrpDaemon{
		id:    1
		xport: 9001
	}, GrpDaemon{
		id:    2
		xport: 9002
	}]
	for name, prog in {
		'writer': grp_writer(ds, 1, 3, '/dev/null')
		'reader': grp_reader(ds, 1, 3, '/dev/null')
	} {
		head := prog.all_before('[?for')
		ops := prog.all_after('[?for')
		assert !ops.contains('instant-now'), '${name}: an operation is stamped on the wall clock'
		assert ops.count('[\$time:monotonic-now]') >= 2, '${name}: inv= and ret= are read on the monotonic clock'
		assert head.count('[\$time:instant-now]') == 1 && head.count('[\$time:monotonic-now]') == 1, '${name}: the wall clock is read once, at the start'
	}
}

fn test_a_writer_and_a_linearizable_reader_across_a_leaseholder_kill() {
	root := os.join_path(os.temp_dir(), 'cx_grp_p1_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut ds, _ := grp_up(root, 3, [])
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	hw := os.join_path(root, 'hw.txt')
	hr := os.join_path(root, 'hr.txt')
	w := grp_run_bg(grp_writer(ds, 1, 240, hw), os.join_path(root, 'w.cx'), os.join_path(root, 'w.log'))
	r := grp_run_bg(grp_reader(ds, 1, 400, hr), os.join_path(root, 'r.cx'), os.join_path(root, 'r.log'))
	time.sleep(600 * time.millisecond)
	lead := grp_leader(ds)
	assert lead != 0
	os.execute('kill -9 ${ds[lead - 1].pid}')
	ds[lead - 1].pid = 0
	grp_wait_pids([w, r], 120)
	appends := os.read_file(hw) or { '' }
	reads := os.read_file(hr) or { '' }
	acked := appends.split_into_lines().filter(!it.contains('ret=-1')).len
	assert acked >= 200, 'acknowledged ${acked} of 240: ${os.read_file(os.join_path(root, 'w.log')) or { '' }}'
	nreads := reads.split_into_lines().len
	assert nreads >= 100, 'answered ${nreads} of 400 reads: ${os.read_file(hr + '.err') or { '' }}${os.read_file(os.join_path(root,
		'r.log')) or { '' }}'
	hist := os.join_path(root, 'history.cx')
	os.write_file(hist, '[history\n${appends}${reads}]\n') or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'lincheck.cx'))
	v := os.execute('${testenv.cx_bin()} --data=${hist} ${checker}')
	assert v.output.starts_with('[lincheck ok=true'), v.output
	grp_down(mut ds)
}

// Property 2 (§5.2): a handle reading `own-writes` sees its acknowledged
// appends from whichever voter it is opened on; a head-set no voter has
// applied refuses `not-caught-up` after the wait.
fn test_own_writes_reads_at_every_voter_and_not_caught_up() {
	root := os.join_path(os.temp_dir(), 'cx_grp_p2_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut ds, _ := grp_up(root, 3, [])
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	for at in 0 .. 3 {
		prog := grp_libs + '[?let [= \$j ${grp_open_line(ds, at, ' group-read: "own-writes"')}]\n' +
			'  [?for [in \$i [\$range 1 25]] [yield\n' +
			'    [?let [= \$v [\$concat "v${at}-" [\$string \$i]]]\n' +
			'          [= \$r [\$journal:append \$j [like i=\$v] {actor: "u" authority: "a"}]]\n' +
			'          [= \$e [\$journal:read \$j \$r@seq]]\n' +
			'      [?if [= [\$string \$e/event/like/@i] \$v] [then "SAW"] [else [\$concat "MISSED " \$v " " [\$string \$e]]]]]]]]\n'
		path := os.join_path(root, 'p2-${at}.cx')
		os.write_file(path, prog) or { panic(err) }
		out := os.execute('${testenv.cx_bin()} --allow-all ${path}')
		assert out.exit_code == 0, out.output
		assert out.output.count('SAW') == 25, 'voter ${at + 1}: ${out.output}'
	}
	// a head-set past every voter's head, with a short wait
	ncu := grp_libs + '[?let [= \$j ${grp_open_line(ds, 1, ' group-at: "1000000" group-wait-ms: "200"')}]\n' +
		'  [?match [\$journal:read \$j 1] [case [err \$e] [\$concat "REFUSED " \$e@code]] [else "SERVED"]]]\n'
	path := os.join_path(root, 'ncu.cx')
	os.write_file(path, ncu) or { panic(err) }
	out := os.execute('${testenv.cx_bin()} --allow-all ${path}')
	assert out.output.contains('REFUSED cx-err:CXER5062'), out.output
	grp_down(mut ds)
}

// cx-platform-store#149: a group handle's head and head-fresh are group
// reads. On a handle opened at a voter that does not lead the group, each
// head read right after an acknowledged append answers that append's seq or
// later — never the voter's own head, which has not applied it yet — under
// every read profile: replica (the default), linearizable and own-writes.
// They answered the open URL daemon's head alias as it stood: one below the
// append, or absence after the first (cx-platform-fabric#17: a placed fabric
// mount's [fabric-sub] replied head=0 after the connection's own publish
// whenever the stream's leader was another daemon, 38 of 38).
fn test_a_group_handles_head_never_reads_below_its_own_acknowledged_append() {
	root := os.join_path(os.temp_dir(), 'cx_grp_h149_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut ds, _ := grp_up(root, 3, [])
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	lead := grp_group_leader(ds, 'g')
	assert lead > 0, 'no voter leads group g'
	at := ds.filter(it.id != lead)[0].id - 1
	for name, extra in {
		'replica':      ''
		'linearizable': ' group-read: "linearizable"'
		'own-writes':   ' group-read: "own-writes"'
	} {
		prog := grp_libs + '[?let [= \$j ${grp_open_line(ds, at, extra)}]\n' +
			'  [?for [in \$i [\$range 1 10]] [yield\n' +
			'    [?let [= \$r [\$journal:append \$j [like i=[\$string \$i]] {actor: "u" authority: "a" stream: "h-${name}"}]]\n' +
			'          [= \$h [\$journal:head \$j "h-${name}"]]\n' +
			'          [= \$f [\$journal:head-fresh \$j "h-${name}"]]\n' +
			'      [\$concat "ack=" [\$string \$r@seq] " head=" [\$string \$h@seq] " fresh=" [\$string \$f@seq] " event=" [\$string \$h/event/like/@i] ";"]]]]]\n'
		path := os.join_path(root, 'h149-${name}.cx')
		os.write_file(path, prog) or { panic(err) }
		out := os.execute('${testenv.cx_bin()} --allow-all ${path}')
		assert out.exit_code == 0, '${name}: ${out.output}'
		for i in 1 .. 11 {
			assert out.output.contains('ack=${i} head=${i} fresh=${i} event=${i};'), '${name}, voter ${at + 1} (leader ${lead}): the head read after the ${i}th acknowledged append must answer seq ${i} (cx-platform-store#149): ${out.output}'
		}
	}
	grp_down(mut ds)
}

// journal.md §3.3 the waiting read on a group handle (cx-platform-fabric#5):
// a reader on a follower asks `since 1 "s" {wait-ms: 5000}` of an empty
// stream; another process appends to it 300 ms later, and the reader answers
// that entry, not empty (the voter waits at the head-set s=1, §5.2). A
// waiting read past the head that nothing reaches answers empty at the
// wait's end, never CXER5062.
fn test_a_waiting_since_on_a_group_answers_an_entry_another_process_appends() {
	root := os.join_path(os.temp_dir(), 'cx_grp_sw_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut ds, _ := grp_up(root, 3, [])
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	lead := grp_leader(ds)
	follower := if lead == 1 { 1 } else { 0 } // an index whose daemon does not lead
	out := os.join_path(root, 'sw.out')
	rd := grp_libs + '[?let [= \$j ${grp_open_line(ds, follower, '')}]\n' +
		'      [= \$m [\$io:append-file "${out}.started" "1"]]\n' +
		'      [= \$es [\$journal:since \$j 1 "s" {wait-ms: 5000}]]\n' +
		'  [\$io:append-file "${out}" [\$concat "[got n=" [\$string [\$count \$es]] " ]\\n"]]]\n'
	pid := grp_run_bg(rd, os.join_path(root, 'sw-r.cx'), os.join_path(root, 'sw-r.log'))
	for _ in 0 .. 200 {
		if os.exists('${out}.started') {
			break
		}
		time.sleep(25 * time.millisecond)
	}
	assert os.exists('${out}.started'), os.read_file(os.join_path(root, 'sw-r.log')) or { '' }
	time.sleep(300 * time.millisecond)
	assert !os.exists(out), 'the waiting read answered before anything was appended: ${os.read_file(out) or { '' }}'
	wr := grp_libs + '[\$journal:append ${grp_open_line(ds, 0, '')} [like i="w1"] {actor: "u" authority: "a" stream: "s"}]\n'
	wpath := os.join_path(root, 'sw-w.cx')
	os.write_file(wpath, wr) or { panic(err) }
	w := os.execute('${testenv.cx_bin()} --allow-all ${wpath}')
	assert w.output.contains('[entry'), w.output
	grp_wait_pids([pid], 10)
	got := os.read_file(out) or { '' }
	assert got.contains('n=1 '), 'the entry appended during the wait (the stream was empty): ${got} ${os.read_file(os.join_path(root, 'sw-r.log')) or { '' }}'
	// past the head, nothing reaches it: empty at the wait's end
	em := grp_libs + '[?let [= \$j ${grp_open_line(ds, follower, '')}]\n' +
		'      [= \$es [\$journal:since \$j 2 "s" {wait-ms: 400}]]\n' +
		'  [?match \$es [case [err \$e] [\$concat "REFUSED " \$e@code]] [else [\$concat "EMPTY n=" [\$string [\$count \$es]]]]]]\n'
	epath := os.join_path(root, 'sw-e.cx')
	os.write_file(epath, em) or { panic(err) }
	t0 := time.now()
	e := os.execute('${testenv.cx_bin()} --allow-all ${epath}')
	assert e.output.contains('EMPTY n=0'), e.output
	assert time.since(t0).milliseconds() >= 400, 'answered before its wait ended'
	grp_down(mut ds)
}

// A voter change (§5.2 Membership): a fourth daemon, configured to join,
// is added and voter 3 removed through the joint configuration; appends go
// on through the change, and the new voter holds the same chain.
fn test_a_voter_change_adds_a_joining_daemon_and_removes_one() {
	root := os.join_path(os.temp_dir(), 'cx_grp_vc_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut ds, dids := grp_up(root, 4, [4])
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	acks := os.join_path(root, 'acks.txt')
	first := grp_client(ds[..3], 1, 40, acks)
	p1 := os.join_path(root, 'c1.cx')
	os.write_file(p1, first) or { panic(err) }
	r1 := os.execute('${testenv.cx_bin()} --allow-all ${p1}')
	assert r1.exit_code == 0, r1.output
	change := grp_libs + '[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" {xsp-did: "${code.did_key_from_seed(hex.decode(grp_client_seed) or {
		panic(err)
	}) or { panic(err) }}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$store:group-change \$s "g" [voters [voter id=1] [voter id=2] [voter id=4 url="xsp://127.0.0.1:${ds[3].xport}" did="${dids[3]}"]]]]\n'
	p2 := os.join_path(root, 'change.cx')
	os.write_file(p2, change) or { panic(err) }
	r2 := os.execute('${testenv.cx_bin()} --allow-all ${p2}')
	assert r2.output.contains('[group-conf') && r2.output.contains("voters='1 2 4'"), r2.output
	p3 := os.join_path(root, 'c2.cx')
	os.write_file(p3, grp_client([ds[0], ds[1], ds[3]], 41, 40, acks)) or { panic(err) }
	r3 := os.execute('${testenv.cx_bin()} --allow-all ${p3}')
	assert r3.exit_code == 0, r3.output
	a := os.read_file(acks) or { '' }
	assert a.count('OK ') == 80, 'acknowledged ${a.count('OK ')} of 80: ${a}'
	time.sleep(2 * time.second)
	grp_down(mut ds)
	c1 := grp_chain(ds[0].dir, os.join_path(root, 'chain1.txt'))
	assert c1.contains('seq=80') || c1.contains('seq="80"'), 'voter 1 head: ${c1}'
	c4 := grp_chain(ds[3].dir, os.join_path(root, 'chain4.txt'))
	assert c4 == c1, 'the new voter 4 differs:\n${c4}\nvs\n${c1}'
	c2 := grp_chain(ds[1].dir, os.join_path(root, 'chain2.txt'))
	assert c2 == c1, 'voter 2 differs:\n${c2}\nvs\n${c1}'
}

// distributed_store.md §5.2 Leaseholder transfer (cx-platform-store#18
// window 6), three daemons in three zones under survive=zone:
// `group-transfer` moves the lease to another voter while a writer appends — every append is acknowledged (the ones
// refused meanwhile retry at the target) and the target leads; a transfer to
// a voter that is stopped (SIGSTOP) is abandoned and refuses CXER5061, the
// group elects a leaseholder as usual; a voter change that breaks the
// placement policy refuses CXER5061; every voter ends with the same chain.
fn test_a_group_transfer_moves_the_lease_under_a_writer_and_an_abandoned_one_refuses() {
	root := os.join_path(os.temp_dir(), 'cx_grp_tr_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds, _ := grp_up_z(root, 3, [], false, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -CONT ${d.pid} 2>/dev/null')
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	transfer := fn [ds, did, root] (at int, to int, name string) string {
		prog := grp_libs + '[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[at - 1].xport}/m" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$store:group-transfer \$s "g" "${to}"]]\n'
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	acks := os.join_path(root, 'acks.txt')
	wpid := grp_run_bg(grp_client(ds, 1, 120, acks), os.join_path(root, 'w.cx'), os.join_path(root,
		'w.log'))
	time.sleep(400 * time.millisecond)
	// 1. the lease moves to another voter while the writer appends
	lead := grp_leader(ds)
	assert lead != 0
	to := lead % 3 + 1
	// sent to voter 1: a follower answers not-leaseholder, followed to the leader
	r1 := transfer(1, to, 't1')
	assert r1.contains('[group-transfer-ok') && r1.all_after('leader=').trim_left('\'"').starts_with('${to}'), r1
	assert grp_leader(ds) == to, 'voter ${to} leads after the transfer (${grp_leader(ds)} does)'
	grp_wait_pids([wpid], 60)
	a := os.read_file(acks) or { '' }
	assert a.count('OK ') == 120, 'acknowledged ${a.count('OK ')} of 120 across the transfer: ${a}'
	// 2. a transfer to a stopped voter is abandoned
	other := to % 3 + 1
	os.execute('kill -STOP ${ds[other - 1].pid}')
	r2 := transfer(to, other, 't2')
	os.execute('kill -CONT ${ds[other - 1].pid}')
	assert r2.contains('CXER5061') && r2.contains('abandoned'), r2
	// the group elects as usual and takes appends again
	p3 := os.join_path(root, 'c3.cx')
	os.write_file(p3, grp_client(ds, 121, 20, acks)) or { panic(err) }
	r3 := os.execute('${testenv.cx_bin()} --allow-all ${p3}')
	assert r3.exit_code == 0, r3.output
	a3 := os.read_file(acks) or { '' }
	assert a3.count('OK ') == 140, 'acknowledged ${a3.count('OK ')} of 140 after the abandoned transfer'
	// 3. the group is placed survive=zone (zones a, b, c of region us): a
	// change to voters 1 and 2 would leave no quorum on a zone's loss and is
	// refused (§5.2 Zones and regions)
	pc := os.join_path(root, 'change.cx')
	os.write_file(pc, grp_libs + '[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$store:group-change \$s "g" [voters [voter id=1] [voter id=2]]]]\n') or { panic(err) }
	r4 := os.execute('${testenv.cx_bin()} --allow-all ${pc}').output
	assert r4.contains('CXER5061') && r4.contains('survive=zone') && r4.contains('leaves no quorum'), r4
	time.sleep(2 * time.second)
	grp_down(mut ds)
	c1 := grp_chain(ds[0].dir, os.join_path(root, 'chain1.txt'))
	assert c1.contains('seq=140') || c1.contains('seq="140"'), 'voter 1 head: ${c1}'
	for d in ds[1..] {
		c := grp_chain(d.dir, os.join_path(root, 'chain${d.id}.txt'))
		assert c == c1, 'voter ${d.id} chain differs:\n${c}\nvs\n${c1}'
	}
}

// a journal's entries as "stream seq hash" lines, read from a store
// directory with the daemons down
fn grp_hashes(store_url string, tenant string, out string) string {
	prog := os.join_path(os.temp_dir(), 'cx_grp_hashes_${os.getpid()}.cx')
	os.write_file(prog, "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n" +
		'[?let [= \$j [\$journal:open "${store_url}" "${tenant}" {create: "false" read-only: "true"}]]\n' +
		'      [= \$x [?for [in \$s ("a", "b")] [yield [?for [in \$e [\$journal:since \$j 1 \$s]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "H " \$s " " [\$string \$e@seq] " " [\$string \$e@hash]]]]]]]]\n  0]\n') or {
		panic(err)
	}
	r := os.execute('${testenv.cx_bin()} --allow-all ${prog}')
	os.write_file(out, r.output) or {}
	return r.output.split_into_lines().filter(it.starts_with('H ')).map(it[2..]).join('\n')
}

// distributed_store.md §5.2 Backup and point-in-time restore
// (cx-platform-store#18 window 8), three daemons copying group g to a
// backup: a writer appends to streams a and b in turn while the leaseholder
// is killed -9 once and restarted (the next leaseholder goes on from the
// backup's last segment); three restores to three head-sets each give the
// live journal's entries, hash for hash, up to the head-set; a head-set no
// log prefix meets and one past the backup's end refuse CXER5061.
fn test_a_group_backup_restores_to_three_head_sets_hash_for_hash() {
	root := os.join_path(os.temp_dir(), 'cx_grp_pitr_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	backup := 'file://${root}/backup/store'
	mut ds, dids := grp_up_all(root, 3, [], false, false, backup)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	writer := fn [ds, urls, did, root] (first int, last int, name string) {
		prog := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n" +
			'[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {group: "g" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [?for [in \$i [\$range ${first} ${last}]] [yield\n' +
			'    [\$journal:append \$j [like i=[\$string \$i]] {actor: "u" authority: "a" stream: [?if [= [\$mod \$i 2] 1] [then "a"] [else "b"]]}]]]]\n'
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		r := os.execute('${testenv.cx_bin()} --allow-all ${p}')
		assert r.exit_code == 0, r.output
	}
	writer(1, 60, 'w1')
	// the leaseholder killed -9 and restarted; the writing goes on
	lead := grp_leader(ds)
	assert lead != 0
	os.execute('kill -9 ${ds[lead - 1].pid}')
	ds[lead - 1].pid = 0
	writer(61, 120, 'w2')
	grp_start(mut ds[lead - 1], ds, dids)
	writer(121, 160, 'w3')
	// a segment every 500 ms: the backup reaches the end
	time.sleep(3 * time.second)
	restore := fn [backup, root] (name string, at string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, "[?lib 'cx-platform/store']\n" +
			'[?let [= \$d [\$store:open "file://${root}/${name}/store"]] [\$store:group-restore "${backup}" "g" \$d ${at}]]\n') or {
			panic(err)
		}
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	// stream a holds the odd i (seq k = i 2k-1), b the even (seq k = i 2k)
	sets := [['r1', '[at [head stream="a" seq=10] [head stream="b" seq=10]]', '10', '10'],
		['r2', '[at [head stream="a" seq=45] [head stream="b" seq=44]]', '45', '44'],
		['r3', '[at [head stream="a" seq=80] [head stream="b" seq=80]]', '80', '80']]
	for st in sets {
		out := restore(st[0], st[1])
		assert out.contains('[group-restored group=g'), '${st[0]}: ${out}'
	}
	refused := restore('r4', '[at [head stream="a" seq=10] [head stream="b" seq=5]]')
	assert refused.contains('CXER5061') && refused.contains('no log prefix'), refused
	past := restore('r5', '[at [head stream="a" seq=500]]')
	assert past.contains('CXER5061') && past.contains('before the head-set'), past
	again := restore('r1', '[at [head stream="a" seq=10]]')
	assert again.contains('CXER1113'), 'a restore into a store that holds docs: ${again}'
	grp_down(mut ds)
	live := grp_hashes('file://${ds[0].dir}/store', 't', os.join_path(root, 'live.txt')).split_into_lines()
	assert live.len == 160, 'the live journal holds every append: ${live.len}'
	for st in sets {
		got := grp_hashes('file://${root}/${st[0]}/store', 't', os.join_path(root, '${st[0]}.txt')).split_into_lines()
		want := live.filter((it.starts_with('a ') && it.all_after('a ').all_before(' ').int() <= st[2].int())
			|| (it.starts_with('b ') && it.all_after('b ').all_before(' ').int() <= st[3].int()))
		assert got == want, '${st[0]}: the restore differs from the live journal:\n${got}\nvs\n${want}'
	}
}

// gp_slot — an aggregate's slot as distributed_store.md §5.4 defines it
fn grp_slot_of(tenant string, stream string, b u32) u64 {
	mut data := tenant.bytes()
	data << u8(0)
	data << stream.bytes()
	d := sha256.sum(data)
	mut v := u64(0)
	for i in 0 .. 8 {
		v = (v << 8) | u64(d[i])
	}
	return v & ((u64(1) << b) - 1)
}

// distributed_store.md §5.4 Placement and routing (cx-platform-store#18
// window 10, cx-private#784 S4), three daemons holding groups placement
// (tenant system), g1 and g2 (tenant t): a slot map of two slots (b=1)
// appended to cx:placement sends slot 0 to g1 and slot 1 to g2; a journal
// opened with {placement: true} appends to forty streams and reads them
// back, each through its own group; an append naming the other group is
// refused CXER5061 naming the group and the placement position; every
// voter's chain verifies.
fn test_placement_routes_each_aggregate_to_its_slots_group() {
	root := os.join_path(os.temp_dir(), 'cx_grp_place_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds, _ := grp_up_p(root, 3, [], false, false, '', true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/strings']\n"
	vs := urls.join(' ')
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${vs}"] [group name="g2" voters="${vs}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	// the daemons fold the placement as they apply it
	time.sleep(500 * time.millisecond)
	w := run('w', libs + '[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {placement: "true" ${opts}}]]\n' +
		'  [?for [in \$i [\$range 1 40]] [yield\n' +
		'    [?match [\$journal:append \$j [like i=[\$string \$i]] {actor: "u" authority: "a" stream: [\$concat "s" [\$string \$i]]}]\n' +
		'      [case [err \$e] [\$io:write-line [\$env:stdout] [\$concat "ERR " [\$string \$i] " " \$e@message]]]\n' +
		'      [else [\$io:write-line [\$env:stdout] [\$concat "OK " [\$string \$i]]]]]]]]\n')
	assert w.count('OK ') == 40, 'forty routed appends: ${w}'
	r := run('r', libs + '[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {placement: "true" group-read: "linearizable" ${opts}}]]\n' +
		'  [?for [in \$i [\$range 1 40]] [yield [?let [= \$e [\$journal:read \$j 1 [\$concat "s" [\$string \$i]]]]\n' +
		'    [?if [= [\$name \$e] "entry"] [then [\$io:write-line [\$env:stdout] [\$concat "READ " [\$string \$i]]]] [else 0]]]]]]\n')
	assert r.count('READ ') == 40, 'forty routed reads: ${r}'
	// s1 to the group its slot does not name
	wrong := if grp_slot_of('t', 's1', 1) == 0 { 'g2' } else { 'g1' }
	x := run('x', libs + '[?let [= \$j [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "t" {group: "${wrong}" ${opts}}]]\n' +
		'  [\$journal:append \$j [like i="x"] {actor: "u" authority: "a" stream: "s1"}]]\n')
	assert x.contains('CXER5061') && x.contains('placement=1'), x
	grp_down(mut ds)
	for d in ds {
		v := run('v${d.id}', libs + '[?let [= \$j [\$journal:open "file://${d.dir}/store" "t" {create: "false" read-only: "true"}]] [\$journal:verify \$j]]\n')
		assert v.contains('valid=true') || v.contains("valid='true'"), 'voter ${d.id}: ${v}'
	}
}

// distributed_store.md §5.5 (cx-platform-store#45): a document store over
// two groups on three daemons. A store opened with {placement: true} puts 40
// documents, each an append on stream doc: + its address in the group its
// slot names; its query asks both groups' leaseholders at its T and answers
// the rows a one-group store answers over the same puts, row for row and in
// the same order, and documents of both slots are among them. A second put
// of the same document answers the same address and adds no row; a query
// on a path the store does not answer refuses as the store does.
fn test_a_store_over_two_groups_answers_the_rows_one_store_answers() {
	root := os.join_path(os.temp_dir(), 'cx_grp_docs_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds, _ := grp_up_p(root, 3, [], false, false, '', true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/strings']\n"
	vs := urls.join(' ')
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${vs}"] [group name="g2" voters="${vs}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	out := run('docs', libs + "[?lib 'cx-stdlib/cx']\n" +
		'[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" {placement: "true" tenant: "t" ${opts}}]] [= \$m [\$store:open "mem://"]]\n' +
		'  ([?for [in \$i [\$range 1 40]] [yield [?let [= \$d [order id=\$i [line sku=[\$concat "s" [\$string \$i]]] [line n=\$i]]]\n' +
		'     [?let [= \$a [\$store:put-doc \$s \$d]] [= \$b [\$store:put-doc \$m \$d]]\n' +
		'       [\$io:write-line [\$env:stdout] [\$concat "PUT " \$a " " \$b]]]]]],\n' +
		'   [\$io:write-line [\$env:stdout] [\$concat "AGAIN " [\$store:put-doc \$s [order id=1 [line sku="s1"] [line n=1]]]]],\n' +
		'   [?for [in \$r [\$store:query \$s "//line"]] [yield [\$io:write-line [\$env:stdout] [\$concat "S " \$r@doc " " [\$cx:serialize \$r/*]]]]],\n' +
		'   [?for [in \$r [\$store:query \$m "//line"]] [yield [\$io:write-line [\$env:stdout] [\$concat "M " \$r@doc " " [\$cx:serialize \$r/*]]]]],\n' +
		'   [?let [= \$x [\$store:explain-query \$s "//line"]]\n' +
		'     ([?for [in \$c \$x/scatter] [yield [\$io:write-line [\$env:stdout] [\$concat "XS " [\$string \$c@groups]]]]],\n' +
		'      [?for [in \$g \$x/scatter/group] [yield [\$io:write-line [\$env:stdout] [\$concat "XG " \$g@name " " [\$string \$g@rows]]]]])],\n' +
		'   [?match [\$store:query \$s "//line["] [case [err \$e] [\$io:write-line [\$env:stdout] [\$concat "REFUSED " \$e@code]]] [else 0]])]\n')
	lines := out.split_into_lines()
	puts := lines.filter(it.starts_with('PUT '))
	assert puts.len == 40, out
	mut slots := map[u64]int{}
	for p in puts {
		f := p.fields()
		assert f.len == 3 && f[1] == f[2], 'the placed put answers the store\'s address: ${p}'
		slots[grp_slot_of('t', 'doc:' + f[1], 1)]++
	}
	assert slots.len == 2, 'documents in both groups\' slots: ${slots}'
	assert lines.filter(it.starts_with('AGAIN ')) == ['AGAIN ' + puts[0].fields()[1]], out
	srows := lines.filter(it.starts_with('S ')).map(it[2..])
	mrows := lines.filter(it.starts_with('M ')).map(it[2..])
	assert mrows.len == 80, out
	assert srows == mrows, 'the store over two groups answers the one-group rows:\n${out}'
	assert lines.any(it.starts_with('REFUSED ') && it.contains('CXER5012')), out
	// §5.5 explain-query names the groups: the scatter over g1 and g2, each
	// group's own plan and the rows it answers at T, the rows summing to the
	// one-store answer
	assert lines.filter(it.starts_with('XS ')) == ['XS 2'], out
	xg := lines.filter(it.starts_with('XG ')).map(it.fields())
	assert xg.map(it[1]) == ['g1', 'g2'], out
	mut sum := 0
	for g in xg {
		sum += g[2].int()
	}
	assert sum == mrows.len && xg.all(it[2].int() > 0), 'the groups\' rows sum to the one-store rows:\n${out}'
}

// distributed_store.md §5.5 The query and Ranked text, end to end: a store
// over two groups and a one-node store holding the same puts (some documents
// with their own id, some without, several with the same text so scores tie
// across groups) answer [$store:source] and its count, [$ft:search-store]
// and [$ft:search-store-with-opts] alike — the same values, and the same
// results, scores, hit counts and order (ties in the store's order; an
// id-less document named by its place in it), limited and not
fn test_a_store_over_two_groups_ranks_text_and_sources_values_as_one_store() {
	root := os.join_path(os.temp_dir(), 'cx_grp_ft_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds, _ := grp_up_p(root, 3, [], false, false, '', true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/strings']\n[?lib 'cx-stdlib/cx']\n[?lib 'cx-stdlib/ft']\n"
	vs := urls.join(' ')
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${vs}"] [group name="g2" voters="${vs}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	texts := ['a fast database server', 'the slow database', 'fast graph search over the database',
		'a server for search', 'database database fast', 'nothing to see']
	mut steps := []string{}
	for i in 0 .. 24 {
		id := if i % 3 == 0 { '' } else { ' id="n${i}"' }
		d := '[note${id} k=${i} "${texts[i % texts.len]}"]'
		steps << '[\$io:write-line [\$env:stdout] [\$concat "PUT " [\$store:put-doc \$s ${d}] " " [\$store:put-doc \$m ${d}]]]'
	}
	steps << '[?for [in \$v [\$store:source \$s "//note"]] [yield [\$io:write-line [\$env:stdout] [\$concat "OS " [\$cx:serialize \$v]]]]]'
	steps << '[?for [in \$v [\$store:source \$m "//note"]] [yield [\$io:write-line [\$env:stdout] [\$concat "OM " [\$cx:serialize \$v]]]]]'
	steps << '[\$io:write-line [\$env:stdout] [\$concat "CS " [\$string [\$count [\$store:source \$s "//note"]]]]]'
	steps << '[\$io:write-line [\$env:stdout] [\$concat "CM " [\$string [\$count [\$store:source \$m "//note"]]]]]'
	searches := ['[\$ft:search-store {S} [\$ft:parse-query "database"] 50]',
		'[\$ft:search-store {S} [\$ft:parse-query "fast database"] 50]',
		'[\$ft:search-store {S} [\$ft:parse-query "database"] 3]',
		'[\$ft:search-store {S} [\$ft:parse-query "search"] 10]',
		'[\$ft:search-store-with-opts {S} [\$ft:parse-query "database server"] {scoring: "bm25" limit: 4 offset: 2}]',
		'[\$ft:search-store-with-opts {S} [\$ft:parse-query "fast"] {scoring: "bm25" limit: 50}]']
	for k, q in searches {
		for side in ['S', 'M'] {
			h := if side == 'S' { '\$s' } else { '\$m' }
			steps << '[?for [in \$r ${q.replace('{S}', h)}] [yield [\$io:write-line [\$env:stdout] [\$concat "F${side}${k} " \$r@doc-id " " [\$string \$r@score] " " [\$string \$r@matches]]]]]'
		}
	}
	out := run('ft', libs + '[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" {placement: "true" tenant: "t" ${opts}}]] [= \$m [\$store:open "mem://"]]\n  (' +
		steps.join(',\n   ') + ')]\n')
	lines := out.split_into_lines()
	puts := lines.filter(it.starts_with('PUT '))
	assert puts.len == 24, out
	mut slots := map[u64]int{}
	for p in puts {
		f := p.fields()
		assert f.len == 3 && f[1] == f[2], p
		slots[grp_slot_of('t', 'doc:' + f[1], 1)]++
	}
	assert slots.len == 2, 'documents in both groups\' slots: ${slots}'
	os_ := lines.filter(it.starts_with('OS ')).map(it[3..])
	om := lines.filter(it.starts_with('OM ')).map(it[3..])
	assert om.len == 24 && os_ == om, 'the source over two groups answers the one store\'s values:\n${out}'
	assert lines.filter(it.starts_with('CS ') || it.starts_with('CM ')) == ['CS 24', 'CM 24'], out
	mut rows := 0
	for k in 0 .. searches.len {
		fs := lines.filter(it.starts_with('FS${k} ')).map(it.all_after(' '))
		fm := lines.filter(it.starts_with('FM${k} ')).map(it.all_after(' '))
		assert fm.len > 0 && fs == fm, 'search ${k} `${searches[k]}`: the store over two groups ranks as one store:\n  got  ${fs}\n  want ${fm}\n${out}'
		rows += fm.len
	}
	// the cut and the offset: 3 of the 16 database rows; "database server" holds in the 4
	// documents with both terms (ft.md §2.2.1: `a b` is [all a b]), so 2 after the first 2
	fm2 := lines.filter(it.starts_with('FM2 '))
	fm4 := lines.filter(it.starts_with('FM4 '))
	assert fm2.len == 3 && fm4.len == 2, out
	// an id-less document is named by its place in the store's order
	assert lines.any(it.starts_with('FS0 d')), out
	assert rows > 30, out
}

// grp_up_three starts three daemons, each a voter of placement, g1, g2 and g3
fn grp_up_three(root string) []GrpDaemon {
	base := grp_base_port()
	mut dids := []string{}
	for i, sd in grp_seeds {
		dids << code.did_key_from_seed(hex.decode(sd) or { panic(err) }) or { panic(err) }
		os.setenv('CX_GRP_SEED_${i + 1}', sd, true)
	}
	os.setenv('CX_GRP_CLIENT_SEED', grp_client_seed, true)
	mut ds := []GrpDaemon{}
	for i in 1 .. 4 {
		dir := os.join_path(root, 'n${i}')
		os.mkdir_all(dir) or { panic(err) }
		ds << GrpDaemon{
			id:     i
			hport:  base + 2 * (i - 1)
			xport:  base + 2 * (i - 1) + 1
			dir:    dir
			placed: true
			three:  true
		}
	}
	for mut d in ds {
		grp_start(mut d, ds, dids)
	}
	for _ in 0 .. 200 {
		if grp_leader(ds) != 0 {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	assert grp_leader(ds) != 0, 'no voter leads within 10 s'
	return ds
}

struct GrpRowsRun {
	out   string // the program's output
	times string // the CX_STORE_GROUP_TIMES lines
}

// grp_rows_run loads `docs` into a store over the groups `slotmap` routes to
// (a fresh three-daemon cluster under root), then runs every query `reps`
// times (timed, each line of CX_STORE_GROUP_TIMES one run) and once more
// printing its rows, and explain-query for every path query
fn grp_rows_run(root string, slotmap string, docs []string, queries []string, reps int) GrpRowsRun {
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds := grp_up_three(root)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/strings']\n[?lib 'cx-stdlib/cx']\n[?lib 'cx-stdlib/ft']\n"
	vs := urls.join(' ')
	sp := os.join_path(root, 'setup.cx')
	os.write_file(sp, libs + '[?let [= \$p [\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p ${slotmap.replace('{V}', vs)} {actor: "op" authority: "placement" stream: "cx:placement"}]]\n') or {
		panic(err)
	}
	setup := os.execute('${testenv.cx_bin()} --allow-all ${sp}').output
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	open := '[\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" {placement: "true" tenant: "t" ${opts}}]'
	lp := os.join_path(root, 'load.cx')
	mut lt := []string{cap: docs.len}
	for d in docs {
		lt << '[\$store:put-doc \$s ${d}]'
	}
	os.write_file(lp, libs + '[?let [= \$s ${open}]\n  [\$count (' + lt.join(',\n') + ')]]\n') or { panic(err) }
	load := os.execute('${testenv.cx_bin()} --allow-all ${lp}')
	assert load.exit_code == 0 && load.output.trim_space() == '${docs.len}', 'load: ${load.output#[..2000]}'
	tf := os.join_path(root, 'times.log')
	os.rm(tf) or {}
	mut steps := []string{}
	for k, q in queries {
		e := q.replace('{S}', '\$s')
		steps << '[?for [in \$w [\$range 1 ${reps}]] [yield [\$io:write-line [\$env:stdout] [\$concat "N${k} " [\$string [\$count ${e}]]]]]]'
	}
	mut outs := []string{}
	for k, q in queries {
		e := q.replace('{S}', '\$s')
		if q.contains('ft:search') {
			outs << '[?for [in \$r ${e}] [yield [\$io:write-line [\$env:stdout] [\$concat "R${k} " \$r@doc-id " " [\$string \$r@score] " " [\$string \$r@matches]]]]]'
		} else {
			outs << '[?for [in \$r ${e}] [yield [\$io:write-line [\$env:stdout] [\$concat "R${k} " \$r@doc " " [\$cx:serialize \$r/*]]]]]'
			p := e.all_after('\$s ').all_before_last(']')
			outs << '[?for [in \$g [\$store:explain-query \$s ${p}]/scatter/group] [yield [\$io:write-line [\$env:stdout] [\$concat "X${k} " \$g@name " " [\$string \$g@rows]]]]]'
		}
	}
	qp := os.join_path(root, 'query.cx')
	os.write_file(qp, libs + '[?let [= \$s ${open}]\n  (' + steps.join(',\n   ') + ',\n   ' + outs.join(',\n   ') + ')]\n') or {
		panic(err)
	}
	qr := os.execute('CX_STORE_GROUP_TIMES=${tf} ${testenv.cx_bin()} --allow-all ${qp}')
	assert qr.exit_code == 0, 'queries: ${qr.output#[..2000]}'
	return GrpRowsRun{
		out:   qr.output
		times: os.read_file(tf) or { '' }
	}
}

fn grp_median(xs []f64) f64 {
	mut v := xs.clone()
	v.sort()
	return if v.len == 0 { 0.0 } else { v[v.len / 2] }
}

// cx-platform-store#45's bar row (distributed_store.md §5.5 Graded by): the
// path, range and text queries over one corpus answered on a three-group
// store and on a one-group store over the same puts — identical rows, scores
// and order; on the three-group store each query's time at the handle at
// most 1.5 times the slowest group's own time for its share (the round trips
// of that group's requests, CX_STORE_GROUP_TIMES), medians of CX_GRP_ROWS_REPS
// runs; explain-query naming the three groups. A measurement: it runs only
// under CX_GRP_ROWS=1 and writes its table to CX_GRP_ROWS_OUT.
fn test_rows_45_three_groups_answer_one_groups_rows_within_the_slowest_group_time() {
	if os.getenv('CX_GRP_ROWS') != '1' {
		return
	}
	n := if os.getenv('CX_GRP_ROWS_N') != '' { os.getenv('CX_GRP_ROWS_N').int() } else { 20000 }
	reps := if os.getenv('CX_GRP_ROWS_REPS') != '' { os.getenv('CX_GRP_ROWS_REPS').int() } else { 5 }
	words := ['database', 'server', 'fast', 'slow', 'graph', 'search', 'index', 'query', 'store', 'group',
		'order', 'line', 'stamp', 'merge', 'scatter', 'gather', 'leaseholder', 'replica', 'journal', 'stream',
		'text', 'rank', 'score', 'term', 'range', 'path', 'node', 'tenant', 'slot', 'placement']
	mut x := u32(2463534242)
	mut docs := []string{cap: n}
	for i in 0 .. n {
		mut note := []string{}
		for _ in 0 .. 8 {
			x ^= x << 13
			x ^= x >> 17
			x ^= x << 5
			note << words[int(x % u32(words.len))]
		}
		docs << '[order id="o${i}" st=${i % 7} [line sku=${i % 97} n=${i % 1000}] [line sku=${(i * 7) % 97} n=${(i * 13) % 1000}] [note "${note.join(' ')}"]]'
	}
	queries := ['[\$store:query {S} "//line[= \$_@sku 7]"]', '[\$store:query {S} "//order[= \$_@st 2]"]',
		'[\$store:query {S} "//line[< \$_@n 20]"]', '[\$store:query {S} "//line[>= \$_@n 990]"]',
		'[\$ft:search-store {S} [\$ft:parse-query "leaseholder"] 100]',
		'[\$ft:search-store {S} [\$ft:parse-query "fast database"] 100]',
		'[\$ft:search-store-with-opts {S} [\$ft:parse-query "scatter gather"] {scoring: "bm25" limit: 100}]']
	kinds := ['path', 'path', 'range', 'range', 'text', 'text', 'text (bm25)']
	root := os.join_path(os.temp_dir(), 'cx_grp_rows_${os.getpid()}')
	three := grp_rows_run(root + '-3', '[slot-map b="4" [range from="0" to="4" group="g1"] [range from="5" to="9" group="g2"] [range from="10" to="15" group="g3"] [group name="g1" voters="{V}"] [group name="g2" voters="{V}"] [group name="g3" voters="{V}"]]',
		docs, queries, reps)
	one := grp_rows_run(root + '-1', '[slot-map b="4" [range from="0" to="15" group="g1"] [group name="g1" voters="{V}"]]',
		docs, queries, reps)
	l3 := three.out.split_into_lines()
	l1 := one.out.split_into_lines()
	mut table := ['| query | kind | rows (3 groups = 1 group) | 3-group time ms (median) | slowest group ms (median) | ratio | 1-group time ms | explain (3 groups) |',
		'|---|---|---|---|---|---|---|---|']
	mut same := true
	mut ratios := []f64{}
	t3 := three.times.split_into_lines()
	t1 := one.times.split_into_lines()
	for k, q in queries {
		// the timed runs come first, query by query (the printing runs after)
		at := k * reps
		r3 := l3.filter(it.starts_with('R${k} '))
		r1 := l1.filter(it.starts_with('R${k} '))
		eq := r3 == r1 && r3.len > 0
		same = same && eq
		mut tot := []f64{}
		mut slow := []f64{}
		mut tot1 := []f64{}
		for j in 0 .. reps {
			f := t3[at + j].fields()
			tot << f.filter(it.starts_with('total_us='))[0].all_after('=').f64() / 1000.0
			mut m := 0.0
			for g in f.filter(it.starts_with('g')) {
				m = if g.all_after('=').f64() > m { g.all_after('=').f64() } else { m }
			}
			slow << m / 1000.0
			tot1 << t1[at + j].fields().filter(it.starts_with('total_us='))[0].all_after('=').f64() / 1000.0
		}
		ratio := grp_median(tot) / grp_median(slow)
		ratios << ratio
		xg := l3.filter(it.starts_with('X${k} ')).map(it.fields()[1..].join(' rows='))
		table << '| `${q.replace('{S}', '$s').replace('|', '\\|')}` | ${kinds[k]} | ${r3.len} ${if eq { '=' } else { '≠' }} ${r1.len} | ${grp_median(tot):.2f} | ${grp_median(slow):.2f} | ${ratio:.2f} | ${grp_median(tot1):.2f} | ${xg.join(', ')} |'
	}
	report := 'cx-platform-store#45 rows: ${n} documents, ${reps} timed runs per query, three daemons on one host\n\n' +
		table.join('\n') + '\n'
	if f := os.getenv_opt('CX_GRP_ROWS_OUT') {
		os.write_file(f, report) or {}
	}
	println(report)
	assert same, 'the three-group rows differ from the one-group rows:\n${report}'
	assert ratios.all(it <= 1.5), 'a query over 1.5 times its slowest group:\n${report}'
}

// distributed_store.md §5.4 Ownership move (cx-platform-store#18 window 10
// slice 2, cx-private#784 S3), four daemons: placement on all four, g1 on
// daemons 1-3, g2 on daemons 2-4 (daemons 2 and 3 vote in both over one
// store). A writer on a {placement: true} journal appends 300 entries to an
// aggregate of g1's slot while $store:group-move moves it to g2: every
// append is acknowledged once, at seqs 1-300; the move answers the frozen
// head; run again it answers at once; g1 refuses the aggregate's appends
// naming g2; the placement journal records the steps and the override. The
// aggregate moves back to g1 and takes an append there, g2 refusing it. A
// move left in flight to g2 refuses a move to another target and, run again,
// ends. The four daemons end with one chain of 301 entries, hash for hash,
// and every daemon's journal verifies.
fn test_an_aggregate_moves_between_groups_under_a_placed_writer_and_back() {
	root := os.join_path(os.temp_dir(), 'cx_grp_move_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds, _ := grp_up_s(root, 4, [], false, false, '', true, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n"
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[1..].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	mut agg := ''
	for k in 0 .. 64 {
		if grp_slot_of('t', 'm${k}', 1) == 0 {
			agg = 'm${k}'
			break
		}
	}
	assert agg != ''
	acks := os.join_path(root, 'acks.txt')
	writer := fn [libs, at1, opts, agg, acks] (first int, last int) string {
		return libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
			'  [?for [in \$i [\$range ${first} ${last}]] [yield\n' +
			'    [?let [= \$r [\$journal:append \$j [like i=[\$string \$i]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
			'      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${acks}" [\$concat "ERR " [\$string \$i] " " \$e@code " " \$e@message "\\n"]]]\n' +
			'        [else [\$io:append-file "${acks}" [\$concat "OK " [\$string \$i] " " [\$string \$r@seq] "\\n"]]]]]]]]\n'
	}
	wpid := grp_run_bg(writer(1, 300), os.join_path(root, 'w.cx'), os.join_path(root, 'w.log'))
	for _ in 0 .. 300 {
		if (os.read_file(acks) or { '' }).count('OK ') >= 60 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	move := fn [run, libs, at1, did, agg] (name string, to string) string {
		return run(name, libs + '[?let [= \$s [\$store:open-opts "${at1}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$store:group-move \$s "t" "${agg}" "${to}"]]\n')
	}
	m1 := move('move1', 'g2')
	assert m1.contains('group-moved') && m1.contains('from=g1') && m1.contains('to=g2'), m1
	// cx-private#2033: the answer names each step's time from the freeze on
	for k in ['freeze-ms=', 'tail-ms=', 'tail-entries=', 'tail-rids=', 'flip-ms=', 'flip-tries=', 'thaw-ms=', 'record-ms='] {
		assert m1.contains(k), 'the move answer names ${k}: ${m1}'
	}
	frozen := m1.all_after('seq=').trim_left('\'"').all_before(' ').trim_right('\'"]').int()
	assert frozen >= 60 && frozen <= 300, 'the frozen head: ${m1}'
	grp_wait_pids([wpid], 120)
	a := os.read_file(acks) or { '' }
	assert a.count('OK ') == 300, 'every append acknowledged across the move: ${a.split_into_lines().filter(!it.starts_with('OK '))}'
	mut seqs := a.split_into_lines().filter(it.starts_with('OK ')).map(it.all_after_last(' ').int())
	seqs.sort()
	assert seqs == []int{len: 300, init: index + 1}, 'acknowledged once each, at seqs 1-300'
	// run again, the move answers at once
	m2 := move('move2', 'g2')
	assert m2.contains('group-moved') && m2.contains('from=g2') && m2.contains('to=g2'), m2
	// g1 takes the aggregate's appends no more
	x := run('x1', libs + '[?let [= \$j [\$journal:open "${at1}" "t" {group: "g1" ${opts}}]]\n' +
		'  [\$journal:append \$j [like i="x"] {actor: "u" authority: "a" stream: "${agg}"}]]\n')
	assert (x.contains('CXER5061') || x.contains('CXER5066')) && x.contains('g2'), x
	pl := run('pl', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" group-read: "linearizable" ${opts}}]]\n' +
		'  [?for [in \$e [\$journal:since \$p 1 "cx:placement"]] [yield [?if [= [\$name \$e/event/*] "move"]\n' +
		'    [then [\$io:write-line [\$env:stdout] [\$concat "move " [\$string \$e/event/move/@kind] " " [\$string \$e/event/move/@step] " id=" [\$string \$e/event/move/@id]]]]\n' +
		'    [else [?if [= [\$name \$e/event/*] "substrate"]\n' +
		'      [then [\$io:write-line [\$env:stdout] [\$concat "substrate " [\$string \$e/event/substrate/@kind] " " [\$string \$e/event/substrate/@id]]]]\n' +
		'      [else [\$io:write-line [\$env:stdout] [\$name \$e/event/*]]]]]]]]]\n')
	for want in ['move ownership pre-copy id=', 'move ownership done id=', 'override'] {
		assert pl.contains(want), 'the placement journal records ${want}: ${pl}'
	}
	// the substrates the move left (cx-private#2035 row D3): g1's voter outside
	// g2 keeps a moved-from copy, g2's voters are nodes
	assert pl.contains('substrate moved-from ${urls[0]}'), pl
	for u in urls[1..] {
		assert pl.contains('substrate node ${u}'), pl
	}
	// and back
	m3 := move('move3', 'g1')
	assert m3.contains('group-moved') && m3.contains('from=g2') && m3.contains('to=g1'), m3
	w2 := run('w2', writer(301, 301))
	assert (os.read_file(acks) or { '' }).contains('OK 301 301'), 'the append after the move back: ${w2} ${os.read_file(acks) or {
		''
	}}'
	y := run('y2', libs + '[?let [= \$j [\$journal:open "${at1}" "t" {group: "g2" ${opts}}]]\n' +
		'  [\$journal:append \$j [like i="y"] {actor: "u" authority: "a" stream: "${agg}"}]]\n')
	assert (y.contains('CXER5061') || y.contains('CXER5066')) && y.contains('g1'), y
	// a move left in flight (its pre-copy recorded, nothing after): one to
	// another target refuses, one to its own target is run again and ends
	fl := run('fl', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [move id="left" kind="ownership" tenant="t" stream="${agg}" from="g1" to="g2" step="pre-copy"] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert fl.contains('[entry'), fl
	m4 := move('move4', 'g1')
	assert m4.contains('CXER5061') && m4.contains('in flight'), m4
	m5 := move('move5', 'g2')
	assert m5.contains('group-moved') && m5.contains('from=g1') && m5.contains('to=g2'), m5
	time.sleep(1 * time.second)
	grp_down(mut ds)
	mut chains := []string{}
	for d in ds {
		c := run('c${d.id}', libs + '[?let [= \$j [\$journal:open "file://${d.dir}/store" "t" {create: "false" read-only: "true"}]]\n' +
			'  [?for [in \$e [\$journal:since \$j 1 "${agg}"]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "H " [\$string \$e@seq] " " [\$string \$e@hash]]]]]]\n')
		chains << c.split_into_lines().filter(it.starts_with('H ')).join('\n')
		v := run('v${d.id}', libs + '[?let [= \$j [\$journal:open "file://${d.dir}/store" "t" {create: "false" read-only: "true"}]] [\$journal:verify \$j]]\n')
		assert v.contains('valid=true') || v.contains("valid='true'"), 'daemon ${d.id}: ${v}'
	}
	assert chains[0].split_into_lines().len == 301, 'daemon 1 holds 301 entries'
	assert chains[1] == chains[0] && chains[2] == chains[0] && chains[3] == chains[0], 'the four daemons hold one chain'
}

// cx-private#2035 row D3 on daemons (the design §4.9): a shred reaches every
// daemon that held the aggregate — g2's three voters after a move from g1,
// and daemon 1, g1's voter outside g2, which keeps a moved-from copy — each
// voter running the erase walk on its own store from the erasure the group
// replicated; with g2's leaseholder killed -9 before the shred, the erasure
// goes through the next leaseholder, the killed voter reports pending, and once
// it is back (its log carries the erasure) a re-run reports it destroyed. A
// signed legal hold on another subject, replicated by the group the placement
// routes the tenant's holds to, blocks that subject's shred on every daemon
// (CXER4621). Every daemon's store then reads
// dana's payloads as erased, and bob's as he wrote them.
fn test_a_shred_reaches_every_daemon_that_held_the_aggregate_and_a_hold_blocks_it() {
	root := os.join_path(os.temp_dir(), 'cx_grp_shred_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	os.setenv('CX_STORE_KEK_tenant_a', '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
		true)
	os.setenv('CX_GRP_TEST_KEK_ID', 'tenant_a', true)
	mut ds, dids := grp_up_s(root, 4, [], false, false, '', true, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		os.unsetenv('CX_GRP_TEST_KEK_ID')
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/crypto']\n[?lib 'cx-stdlib/bytes']\n[?lib 'cx-stdlib/cx']\n"
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[1..].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	mut agg := ''
	for k in 0 .. 64 {
		if grp_slot_of('t', 'm${k}', 1) == 0 {
			agg = 'm${k}'
			break
		}
	}
	assert agg != ''
	// dana's two payloads and bob's one, through g1
	put := libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
		'  [= \$a1 [\$journal:append \$j [profile subject="did:ex:dana" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e5f" [name "Dana"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [= \$a2 [\$journal:append \$j [order subject="did:ex:dana" nonce="0badc0de0badc0de0badc0de0badc0de" [name "Dana"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [= \$a3 [\$journal:append \$j [order subject="did:ex:bob" nonce="a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5" [name "Bobby"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [\$concat [\$string \$a1] [\$string \$a2] [\$string \$a3]]]\n'
	w := run('put', put)
	assert w.contains('DanaDanaBobby') && !w.contains('err'), w
	mv := run('move', libs + '[?let [= \$s [\$store:open-opts "${at1}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$store:group-move \$s "t" "${agg}" "g2"]]\n')
	assert mv.contains('group-moved') && mv.contains('to=g2'), mv
	// g2's leaseholder dies before the shred
	lead := grp_group_leader(ds, 'g2')
	assert lead >= 2
	os.execute('kill -9 ${ds[lead - 1].pid}')
	ds[lead - 1].pid = 0
	shred := fn [run, libs, did, agg, ds, lead] (name string, subject string, req string) string {
		at := 'cx-store+xsp://127.0.0.1:${ds[if lead == 1 { 1 } else { 0 }].xport}/m'
		return run(name, libs + '[?let [= \$s [\$store:open-opts "${at}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$store:shred-reach \$s "t" "${agg}" "${subject}" {request: "${req}" actor: "dpo" authority: "rtbf-9"}]]\n')
	}
	s1 := shred('shred1', 'did:ex:dana', 'shred-dana-1')
	assert s1.contains('[shred-reach') && grp_has(s1, 'destroyed', '3') && grp_has(s1, 'pending',
		'1'), 'the shred with g2 leaseholder ${lead} down: ${s1}'
	// the killed voter is back: its log carries the erasure; a re-run reports it
	grp_start(mut ds[lead - 1], ds, dids)
	time.sleep(3 * time.second)
	s2 := shred('shred2', 'did:ex:dana', 'shred-dana-1')
	assert grp_has(s2, 'destroyed', '4') && grp_has(s2, 'pending', '0'), s2
	// a signed hold on bob, in the group its hold stream is routed to, blocks
	// bob's shred everywhere
	// RFC 8032 TEST 1's key pair (the hold conformance case's)
	hold := run('hold', libs + '[?let [= \$priv [\$bytes:from-hex "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"]]\n' +
		'      [= \$pub "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"]\n' +
		'      [= \$c [legal-hold [subject "did:ex:bob"] [signer "did:ex:counsel"] [at "2026-11-16"]]]\n' +
		'      [= \$sig [\$bytes:to-hex [\$crypto:ed25519-sign \$priv [\$bytes:from-string-utf8 [\$cx:canonical \$c]]]]]\n' +
		'      [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
		'  [\$journal:append \$j [legal-hold [subject "did:ex:bob"] [signer "did:ex:counsel"] [at "2026-11-16"] [sig alg=:ed25519 value=\$sig key=\$pub]] {actor: "counsel" authority: "h-1" stream: "cx:legal-hold"}]]\n')
	assert hold.contains('[entry'), hold
	s3 := shred('shred3', 'did:ex:bob', 'shred-bob-1')
	assert s3.contains('CXER4621'), 'a held subject: ${s3}'
	time.sleep(1 * time.second)
	grp_down(mut ds)
	for d in ds {
		r := run('read${d.id}', libs + '[?let [= \$j [\$journal:open "file://${d.dir}/store" "t" {create: "false" read-only: "true" encrypt-key-id: "tenant_a"}]]\n' +
			'  [?for [in \$e [\$journal:since \$j 1 "${agg}"]] [yield [\$io:write-line [\$env:stdout] [\$cx:canonical \$e]]]]]\n')
		assert !r.contains('Dana'), 'daemon ${d.id} still reads dana: ${r}'
		assert r.count('erased') >= 2, 'daemon ${d.id}: ${r}'
		assert r.contains('Bobby'), 'daemon ${d.id} lost bob (held): ${r}'
	}
}

// cx-private#2035 row D3, a registered offline replica (the design §4.8 and
// §4.9 step 4): a replica holding its own copy of an aggregate registers at
// any daemon ([$store:register-replica …]: a [substrate kind=replica] entry
// in cx:placement, through the placement group); a shred while it is offline
// reaches the group's three voters and leaves the replica pending; when it
// next pulls ([$store:replica-pull …]), it runs the group's erasures on its
// own store and its report is written to the placement through the daemon it
// pulled from, so the same shred run again answers it destroyed. A second
// pull reports nothing new, and a replica that never registered is refused.
fn test_a_registered_offline_replica_reports_its_shred_when_it_pulls() {
	root := os.join_path(os.temp_dir(), 'cx_grp_replica_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	os.setenv('CX_STORE_KEK_tenant_a', '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
		true)
	os.setenv('CX_GRP_TEST_KEK_ID', 'tenant_a', true)
	mut ds, _ := grp_up_s(root, 4, [], false, false, '', true, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		os.unsetenv('CX_GRP_TEST_KEK_ID')
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/cx']\n"
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	at4 := 'cx-store+xsp://127.0.0.1:${ds[3].xport}/m'
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[1..].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	mut agg := ''
	for k in 0 .. 64 {
		if grp_slot_of('t', 'm${k}', 1) == 0 {
			agg = 'm${k}'
			break
		}
	}
	assert agg != ''
	put := libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
		'  [= \$a1 [\$journal:append \$j [profile subject="did:ex:dana" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e5f" [name "Dana"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [= \$a2 [\$journal:append \$j [order subject="did:ex:bob" nonce="a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5" [name "Bobby"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [\$concat [\$string \$a1] [\$string \$a2]]]\n'
	w := run('put', put)
	assert w.contains('DanaBobby') && !w.contains('err'), w
	// the replica: its own store, its copy of the aggregate, registered at daemon 4
	rurl := 'file://${root}/replica'
	rep := run('replica', libs + '[?let [= \$r [\$journal:open "${rurl}" "t" {encrypt-key-id: "tenant_a"}]]\n' +
		'  [= \$c1 [\$journal:append \$r [profile subject="did:ex:dana" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e5f" [name "Dana"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [= \$c2 [\$journal:append \$r [order subject="did:ex:bob" nonce="a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5" [name "Bobby"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [= \$s [\$store:open-opts "${at4}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$cx:canonical [\$store:register-replica \$s "t" "${agg}" "laptop-9"]]]\n')
	assert rep.contains('[replica-registered') && grp_has(rep, 'id', 'laptop-9'), rep
	shred := fn [run, libs, did, agg, ds] (name string) string {
		return run(name, libs + '[?let [= \$s [\$store:open-opts "cx-store+xsp://127.0.0.1:${ds[1].xport}/m" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$store:shred-reach \$s "t" "${agg}" "did:ex:dana" {request: "shred-dana-1" actor: "dpo" authority: "rtbf-9"}]]\n')
	}
	// the replica is offline: g1's three voters destroy, the replica is pending
	s1 := shred('shred1')
	assert grp_has(s1, 'destroyed', '3') && grp_has(s1, 'pending', '1'), s1
	pull := fn [run, libs, did, agg, rurl, at1] (name string, id string) string {
		return run(name, libs + '[?let [= \$r [\$journal:open "${rurl}" "t" {encrypt-key-id: "tenant_a"}]]\n' +
			'  [= \$s [\$store:open-opts "${at1}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$cx:canonical [\$store:replica-pull \$s "t" "${agg}" \$r {id: "${id}"}]]]\n')
	}
	// it pulls: the erasure runs on its own store, and its report is written
	p1 := pull('pull1', 'laptop-9')
	assert p1.contains('[replica-pull') && grp_has(p1, 'applied', '1') && grp_has(p1, 'reported',
		'1'), p1
	s2 := shred('shred2')
	assert grp_has(s2, 'destroyed', '4') && grp_has(s2, 'pending', '0'), s2
	// a second pull applies and reports nothing new
	p2 := pull('pull2', 'laptop-9')
	assert grp_has(p2, 'applied', '0') && grp_has(p2, 'reported', '0'), p2
	// a replica that never registered is refused
	p3 := pull('pull3', 'tablet-2')
	assert p3.contains('CXER5061') && p3.contains('not registered'), p3
	r := run('readrep', libs + '[?let [= \$r [\$journal:open "${rurl}" "t" {encrypt-key-id: "tenant_a"}]]\n' +
		'  [?for [in \$e [\$journal:since \$r 1 "${agg}"]] [yield [\$io:write-line [\$env:stdout] [\$cx:canonical \$e]]]]]\n')
	assert !r.contains('Dana') && r.contains('erased'), 'the replica still reads dana: ${r}'
	assert r.contains('Bobby'), 'the replica lost bob: ${r}'
}

// cx-private#2035 row D3, the 24 h bound across daemons (the design §4.9
// step 6): [$store:shred-reach-check $store {now:}] is the scheduled pass.
// A g1 voter is down at the shred and a registered replica is offline, so
// both are pending. The voter comes back, applies the walk from its log, and
// the next pass re-asks it and reports it; the replica, still unreported 24 h
// after the erasure (not an hour after), is overdue: one [shred-overdue]
// entry in cx:placement, named by every pass until it pulls, and then gone
// from the answer.
fn test_the_shred_reach_check_re_drives_a_voter_and_alerts_an_offline_replica_at_24_hours() {
	root := os.join_path(os.temp_dir(), 'cx_grp_check_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	os.setenv('CX_STORE_KEK_tenant_a', '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
		true)
	os.setenv('CX_GRP_TEST_KEK_ID', 'tenant_a', true)
	mut ds, dids := grp_up_s(root, 4, [], false, false, '', true, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		os.unsetenv('CX_GRP_TEST_KEK_ID')
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/cx']\n"
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	at4 := 'cx-store+xsp://127.0.0.1:${ds[3].xport}/m'
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[1..].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	mut agg := ''
	for k in 0 .. 64 {
		if grp_slot_of('t', 'm${k}', 1) == 0 {
			agg = 'm${k}'
			break
		}
	}
	assert agg != ''
	w := run('put', libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
		'  [\$string [\$journal:append \$j [profile subject="did:ex:dana" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e5f" [name "Dana"]] {actor: "u" authority: "a" stream: "${agg}"}]]]\n')
	assert w.contains('Dana') && !w.contains('err'), w
	rurl := 'file://${root}/replica'
	rep := run('replica', libs + '[?let [= \$r [\$journal:open "${rurl}" "t" {encrypt-key-id: "tenant_a"}]]\n' +
		'  [= \$c1 [\$journal:append \$r [profile subject="did:ex:dana" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e5f" [name "Dana"]] {actor: "u" authority: "a" stream: "${agg}"}]]\n' +
		'  [= \$s [\$store:open-opts "${at4}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$cx:canonical [\$store:register-replica \$s "t" "${agg}" "laptop-9"]]]\n')
	assert rep.contains('[replica-registered'), rep
	// a g1 voter that does not hold the lease is down at the shred
	lead := grp_group_leader(ds, 'g1')
	down := if lead == 1 { 2 } else { 1 }
	os.execute('kill -9 ${ds[down - 1].pid}')
	ds[down - 1].pid = 0
	t0 := time.now().unix()
	s1 := run('shred', libs + '[?let [= \$s [\$store:open-opts "${at4}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$store:shred-reach \$s "t" "${agg}" "did:ex:dana" {request: "shred-dana-1" actor: "dpo" authority: "rtbf-9"}]]\n')
	assert grp_has(s1, 'destroyed', '2') && grp_has(s1, 'pending', '2'), s1
	check := fn [run, libs, did, at4] (name string, now i64) string {
		return run(name, libs + '[?let [= \$s [\$store:open-opts "${at4}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$cx:canonical [\$store:shred-reach-check \$s {now: ${now}}]]]\n')
	}
	// the voter is back: the next pass (an hour on) re-asks it and reports it; nothing is overdue
	grp_start(mut ds[down - 1], ds, dids)
	time.sleep(3 * time.second)
	c1 := check('check1', t0 + 3600)
	assert c1.contains('[shred-reach-check') && grp_has(c1, 'reported', '1')
		&& grp_has(c1, 'overdue', '0'), c1
	// 24 h on, the replica is overdue: named, and one [shred-overdue] entry
	c2 := check('check2', t0 + 86_400 + 120)
	assert grp_has(c2, 'overdue', '1') && c2.contains('[overdue') && grp_has(c2, 'kind', 'replica')
		&& grp_has(c2, 'id', 'laptop-9'), c2
	c3 := check('check3', t0 + 90_000)
	assert grp_has(c3, 'overdue', '1'), c3
	// cx-platform-store#198: read at the leaseholder (after its barrier) — the default `replica`
	// profile answers at the daemon the handle is on, and at1 is the g1 voter this case killed and
	// restarted (unless it led g1): beside the test-v pool on box-p it had applied seq 1-9 and not
	// check2's [shred-overdue] (seq 10), in both arms. The placement's own reads are linearizable
	// (grp_move_journal)
	pl := run('place', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" group-read: "linearizable" ${opts}}]]\n' +
		'  [?for [in \$e [\$journal:since \$p 1 "cx:placement"]] [yield [\$io:write-line [\$env:stdout] [\$cx:canonical \$e]]]]]\n')
	assert pl.count('[shred-overdue') == 1, 'the placement carries one overdue entry: ${pl}'
	// the replica pulls: the next pass alerts nothing
	p1 := run('pull', libs + '[?let [= \$r [\$journal:open "${rurl}" "t" {encrypt-key-id: "tenant_a"}]]\n' +
		'  [= \$s [\$store:open-opts "${at1}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
		'  [\$cx:canonical [\$store:replica-pull \$s "t" "${agg}" \$r {id: "laptop-9"}]]]\n')
	assert grp_has(p1, 'reported', '1'), p1
	c4 := check('check4', t0 + 93_600)
	assert grp_has(c4, 'overdue', '0') && !c4.contains('[overdue'), c4
}

// cx-private#2035 row D3, a cold copy (the design §4.7 and §4.9 step 3):
// [$store:cold-copy $store $tenant $stream $object {encrypt-key-id:}] reads
// the aggregate at its group's leaseholder and writes it to a cold object
// sealed under the tenant's key (no payload in plain text on disk), and the
// placement names it ([substrate kind=cold]); dana's shred crypto-shreds the
// object (the erase walk destroys her key there) and deletes it, reported
// with the group's three voters. A signed hold on bob blocks his shred
// before any destroy, so the second cold object is still there.
fn test_a_cold_copy_is_named_in_the_placement_then_crypto_shredded_and_deleted() {
	root := os.join_path(os.temp_dir(), 'cx_grp_cold_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	os.setenv('CX_STORE_KEK_tenant_a', '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
		true)
	os.setenv('CX_GRP_TEST_KEK_ID', 'tenant_a', true)
	mut ds, _ := grp_up_s(root, 4, [], false, false, '', true, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		os.unsetenv('CX_GRP_TEST_KEK_ID')
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n[?lib 'cx-stdlib/crypto']\n[?lib 'cx-stdlib/bytes']\n[?lib 'cx-stdlib/cx']\n"
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	at4 := 'cx-store+xsp://127.0.0.1:${ds[3].xport}/m'
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[1..].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	mut aggs := []string{}
	for k in 0 .. 64 {
		if grp_slot_of('t', 'm${k}', 1) == 0 {
			aggs << 'm${k}'
			if aggs.len == 2 {
				break
			}
		}
	}
	assert aggs.len == 2
	// dana's payload in the first aggregate, bob's in the second
	w := run('put', libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
		'  [= \$a1 [\$journal:append \$j [profile subject="did:ex:dana" nonce="f3a9c2e77b104d5c8e6f0a1b2c3d4e5f" [name "Danaxq"]] {actor: "u" authority: "a" stream: "${aggs[0]}"}]]\n' +
		'  [= \$a2 [\$journal:append \$j [order subject="did:ex:bob" nonce="a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5a5" [name "Bobbyq"]] {actor: "u" authority: "a" stream: "${aggs[1]}"}]]\n' +
		'  [\$concat [\$string \$a1] [\$string \$a2]]]\n')
	assert w.contains('DanaxqBobbyq') && !w.contains('err'), w
	cold := [os.join_path(root, 'cold-1'), os.join_path(root, 'cold-2')]
	for i in 0 .. 2 {
		c := run('cold${i}', libs + '[?let [= \$s [\$store:open-opts "${at4}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$cx:canonical [\$store:cold-copy \$s "t" "${aggs[i]}" "file://${cold[i]}" {encrypt-key-id: "tenant_a"}]]]\n')
		assert c.contains('[cold-copied') && grp_has(c, 'entries', '1'), c
		assert os.exists(cold[i]), 'cold object ${i} written'
		// sealed at rest: no payload text in the object's files
		g := os.execute('grep -rl -e Danaxq -e Bobbyq ${cold[i]}')
		assert g.output.trim_space() == '', 'cold object ${i} holds plain text: ${g.output}'
	}
	// the cold object reads back the aggregate under its key
	rc := run('readcold', libs + '[?let [= \$c [\$journal:open "file://${cold[0]}" "t" {create: "false" encrypt-key-id: "tenant_a"}]]\n' +
		'  [?for [in \$e [\$journal:since \$c 1 "${aggs[0]}"]] [yield [\$io:write-line [\$env:stdout] [\$cx:canonical \$e]]]]]\n')
	assert rc.contains('Danaxq'), rc
	shred := fn [run, libs, did, at4] (name string, agg string, subject string, req string) string {
		return run(name, libs + '[?let [= \$s [\$store:open-opts "${at4}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [\$store:shred-reach \$s "t" "${agg}" "${subject}" {request: "${req}" actor: "dpo" authority: "rtbf-9"}]]\n')
	}
	s1 := shred('shred1', aggs[0], 'did:ex:dana', 'shred-dana-1')
	assert grp_has(s1, 'destroyed', '4') && grp_has(s1, 'pending', '0'), s1
	assert !os.exists(cold[0]), 'the crypto-shredded cold object is deleted'
	// a signed hold on bob blocks his shred: his cold object stays
	hold := run('hold', libs + '[?let [= \$priv [\$bytes:from-hex "9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60"]]\n' +
		'      [= \$pub "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a"]\n' +
		'      [= \$c [legal-hold [subject "did:ex:bob"] [signer "did:ex:counsel"] [at "2026-11-16"]]]\n' +
		'      [= \$sig [\$bytes:to-hex [\$crypto:ed25519-sign \$priv [\$bytes:from-string-utf8 [\$cx:canonical \$c]]]]]\n' +
		'      [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
		'  [\$journal:append \$j [legal-hold [subject "did:ex:bob"] [signer "did:ex:counsel"] [at "2026-11-16"] [sig alg=:ed25519 value=\$sig key=\$pub]] {actor: "counsel" authority: "h-1" stream: "cx:legal-hold"}]]\n')
	assert hold.contains('[entry'), hold
	s2 := shred('shred2', aggs[1], 'did:ex:bob', 'shred-bob-1')
	assert s2.contains('CXER4621'), s2
	assert os.exists(cold[1]), 'a held subject: the cold object stays'
}

// grp_has — whether the rendering carries attribute k=v, however quoted
fn grp_has(s string, k string, v string) bool {
	return s.contains('${k}=${v} ') || s.contains('${k}=${v}]') || s.contains("${k}='${v}'")
		|| s.contains('${k}="${v}"')
}

// distributed_store.md §5.4 Replica move, split and the rebalancer
// (cx-platform-store#18 window 10 slice 3, cx-private#784 S5 and §4.6), four
// daemons: placement on all four, g1 and g2 on daemons 1-3, daemon 4 holding
// no replica (it names both groups joins=true). A writer on a {placement:
// true} journal appends 600 entries across 20 aggregates of both groups
// while the rebalancer runs. Its dry run plans one move, a group from
// daemon 1 to daemon 4, and changes nothing; run, it moves it (learner,
// promote, lease, remove, slot map). A replica move left in flight refuses
// another of its group and, run again, ends. Every append is acknowledged
// once, each aggregate's seqs contiguous; a dry run plans nothing more. A
// split doubles the slots, each child in its parent's group, and the
// aggregates append where they did. Each group's three daemons end with one
// chain of each of its aggregates, and every daemon's journal verifies.
fn test_a_rebalance_moves_a_replica_to_an_empty_node_under_a_placed_writer() {
	root := os.join_path(os.temp_dir(), 'cx_grp_rebal_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	mut ds, dids := grp_up_m(root, 4, [], false, false, '', true, false, true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -9 ${d.pid} 2>/dev/null')
			}
		}
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	urls := ds.map('xsp://127.0.0.1:${it.xport}')
	opts := 'group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"'
	run := fn [root] (name string, prog string) string {
		p := os.join_path(root, '${name}.cx')
		os.write_file(p, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${p}').output
	}
	libs := "[?lib 'cx-platform/journal']\n[?lib 'cx-platform/store']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/env']\n"
	at1 := 'cx-store+xsp://127.0.0.1:${ds[0].xport}/m'
	setup := run('setup', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [slot-map b="1" [range from="0" to="0" group="g1"] [range from="1" to="1" group="g2"] [group name="g1" voters="${urls[..3].join(' ')}"] [group name="g2" voters="${urls[..3].join(' ')}"]] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert setup.contains('[entry'), setup
	time.sleep(500 * time.millisecond)
	acks := os.join_path(root, 'acks.txt')
	writer := fn [libs, at1, opts, acks] (first int, last int) string {
		return libs + '[?let [= \$j [\$journal:open "${at1}" "t" {placement: "true" ${opts}}]]\n' +
			'  [?for [in \$i [\$range ${first} ${last}]] [yield\n' +
			'    [?let [= \$s [\$concat "m" [\$string [\$mod \$i 20]]]]\n' +
			'          [= \$r [\$journal:append \$j [like i=[\$string \$i]] {actor: "u" authority: "a" stream: \$s}]]\n' +
			'      [?match \$r\n' +
			'        [case [err \$e] [\$io:append-file "${acks}" [\$concat "ERR " [\$string \$i] " " \$e@code " " \$e@message "\\n"]]]\n' +
			'        [else [\$io:append-file "${acks}" [\$concat "OK " [\$string \$i] " " \$s " " [\$string \$r@seq] "\\n"]]]]]]]]\n'
	}
	wpid := grp_run_bg(writer(1, 600), os.join_path(root, 'w.cx'), os.join_path(root, 'w.log'))
	for _ in 0 .. 300 {
		if (os.read_file(acks) or { '' }).count('OK ') >= 100 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	store_open := '[\$store:open-opts "${at1}" {xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	rebal := fn [run, libs, store_open] (name string, o string) string {
		return run(name, libs + '[?let [= \$s ${store_open}] [\$store:rebalance \$s {${o}}]]\n')
	}
	dry := rebal('dry', '')
	assert dry.contains('rebalance-plan') && grp_has(dry, 'moves', '1') && grp_has(dry, 'from', '1') && grp_has(dry, 'to', '4'), dry
	moved := dry.all_after('[move group=').trim_left('\'"').all_before(' ').trim_right('\'"')
	assert moved in ['g1', 'g2'], dry
	recs := fn [run, libs, at1, opts] (name string) string {
		return run(name, libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" group-read: "linearizable" ${opts}}]]\n' +
			'  [?for [in \$e [\$journal:since \$p 1 "cx:placement"]] [yield\n' +
			'    [?if [= [\$name \$e/event/*] "move"]\n' +
			'      [then [\$io:write-line [\$env:stdout] [\$concat "MOVE " [\$string \$e/event/move/@group] " " [\$string \$e/event/move/@step]]]]\n' +
			'      [else [?if [= [\$name \$e/event/*] "slot-map"]\n' +
			'        [then [\$io:write-line [\$env:stdout] [\$concat "MAP " [\$string \$e/event/slot-map/@b] " " [\$string [\$count \$e/event/slot-map/range]] " " [\$string \$e/event/slot-map/group[= \$_@name "g1"]/@voters] "|" [\$string \$e/event/slot-map/group[= \$_@name "g2"]/@voters]]]]\n' +
			'        [else 0]]]]]]]\n')
	}
	r0 := recs('r0')
	assert !r0.contains('MOVE ') && r0.count('MAP ') == 1, 'the dry run changes nothing: ${r0}'
	other := if moved == 'g1' { 'g2' } else { 'g1' }
	// step (2) moves the lease only off a leaving voter that holds it
	// (distributed_store.md §5.4 Replica move and split; §5.2 Leaseholder
	// transfer): the daemons' elections give the moved group any of 1-3 as
	// leader, so voter 1 takes its lease first and the step runs every time
	if grp_group_leader(ds, moved) != 1 {
		tr := run('tr1', libs + '[?let [= \$s ${store_open}] [\$store:group-transfer \$s "${moved}" "1"]]\n')
		assert tr.contains('[group-transfer-ok') && grp_has(tr, 'leader', '1'), tr
	}
	// the leader is read from the daemons' serve.log lines, and a transfer or a
	// move answers before the new leader's 'leads group … in term …' line is
	// written: wait for the line (a read just after the transfer to 1, term 2,
	// on a loaded x86 box still named term 1's leader 2)
	for _ in 0 .. 100 {
		if grp_group_leader(ds, moved) == 1 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	lead0 := grp_group_leader(ds, moved)
	app := rebal('apply', 'apply: "true"')
	assert grp_has(app, 'applied', 'true') && grp_has(app, 'result', 'done') && grp_has(app, 'group', moved), app
	// the move's lease step (distributed_store.md, Replica move (3)): the
	// leaving voter 1 led the group, and the lease went to a voter that stays
	// (2 or 3), not to the voter the move added (4)
	for _ in 0 .. 100 {
		if grp_group_leader(ds, moved) != lead0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	lead1 := grp_group_leader(ds, moved)
	assert lead0 == 1 && lead1 in [2, 3], 'the lease of ${moved}: led by ${lead0} before the move, by ${lead1} after it'
	// a replica move left in flight: another of its group refuses, it runs again to its end
	fl := run('fl', libs + '[?let [= \$p [\$journal:open "${at1}" "system" {group: "placement" ${opts}}]]\n' +
		'  [\$journal:append \$p [move id="left" kind="replica" group="${other}" from="2" to="4" step="learner"] {actor: "op" authority: "placement" stream: "cx:placement"}]]\n')
	assert fl.contains('[entry'), fl
	to4 := '[voter id="4" url="${urls[3]}" did="${dids[3]}"]'
	rm := fn [run, libs, store_open, to4] (name string, group string, from string) string {
		return run(name, libs + '[?let [= \$s ${store_open}] [\$store:group-replica-move \$s "${group}" "${from}" ${to4}]]\n')
	}
	r3 := rm('rm3', other, '3')
	assert r3.contains('CXER5061') && r3.contains('in flight'), r3
	r2 := rm('rm2', other, '2')
	assert r2.contains('group-replica-moved') && grp_has(r2, 'from', '2') && grp_has(r2, 'to', '4'), r2
	grp_wait_pids([wpid], 180)
	a := os.read_file(acks) or { '' }
	assert a.count('OK ') == 600, 'every append acknowledged across the moves: ${a.split_into_lines().filter(!it.starts_with('OK '))}'
	mut per := map[string][]int{}
	for l in a.split_into_lines().filter(it.starts_with('OK ')) {
		f := l.fields()
		per[f[2]] << f[3].int()
	}
	for k, mut v in per {
		v.sort()
		assert v == []int{len: v.len, init: index + 1}, 'aggregate ${k} acknowledged once each, contiguous: ${v}'
	}
	again := rebal('again', '')
	assert grp_has(again, 'moves', '0'), 'nothing more to move: ${again}'
	// each move's steps recorded, and the slot map naming the new voters
	pl := recs('pl')
	for g in [moved, other] {
		assert pl.contains('MOVE ${g} learner\nMOVE ${g} lease\nMOVE ${g} replace\nMAP ')
			&& pl.contains('MOVE ${g} done'), 'the steps of ${g}, the slot map before the last: ${pl}'
	}
	last := pl.split_into_lines().filter(it.starts_with('MAP ')).last()
	want_v := fn [urls] (ids []int) string {
		return ids.map(urls[it - 1]).join(' ')
	}
	gv := last.all_after('MAP 1 2 ').split('|')
	assert gv.len == 2, last
	vm := if moved == 'g1' { gv[0] } else { gv[1] }
	vo := if moved == 'g1' { gv[1] } else { gv[0] }
	assert vm.fields().sorted() == want_v([2, 3, 4]).fields().sorted(), 'the slot map names ${moved} on 2-4: ${last}'
	assert vo.fields().sorted() == want_v([1, 3, 4]).fields().sorted(), 'the slot map names ${other} on 1, 3 and 4: ${last}'
	// the split: twice the slots, each child in its parent's group
	sp := run('split', libs + '[?let [= \$s ${store_open}] [\$store:placement-split \$s]]\n')
	assert sp.contains('slot-map') && grp_has(sp, 'b', '2'), sp
	assert recs('r9').split_into_lines().filter(it.starts_with('MAP ')).last().starts_with('MAP 2 4 '), 'four slots'
	w2 := run('w2', writer(601, 640))
	a2 := os.read_file(acks) or { '' }
	assert a2.count('OK ') == 640, 'the aggregates append where they did after the split: ${w2}'
	per = map[string][]int{}
	for l in a2.split_into_lines().filter(it.starts_with('OK ')) {
		f := l.fields()
		per[f[2]] << f[3].int()
	}
	time.sleep(1 * time.second)
	grp_down(mut ds)
	mut holders := map[string][]int{}
	holders[moved] = [2, 3, 4]
	holders[other] = [1, 3, 4]
	for g, hs in holders {
		for k in 0 .. 20 {
			agg := 'm${k}'
			if (grp_slot_of('t', agg, 1) == 0) != (g == 'g1') {
				continue
			}
			mut first := ''
			for h in hs {
				c := run('c${h}${agg}', libs + '[?let [= \$j [\$journal:open "file://${ds[h - 1].dir}/store" "t" {create: "false" read-only: "true"}]]\n' +
					'  [?for [in \$e [\$journal:since \$j 1 "${agg}"]] [where [= [\$name \$e] "entry"]] [yield [\$io:write-line [\$env:stdout] [\$concat "H " [\$string \$e@seq] " " [\$string \$e@hash]]]]]]\n')
				ch := c.split_into_lines().filter(it.starts_with('H ')).join('\n')
				assert ch.split_into_lines().len == per[agg].len, 'daemon ${h} holds ${agg} whole (${per[agg].len})'
				if first == '' {
					first = ch
				}
				assert ch == first, 'daemon ${h}: ${agg} differs'
			}
		}
	}
	for d in ds {
		v := run('v${d.id}', libs + '[?let [= \$j [\$journal:open "file://${d.dir}/store" "t" {create: "false" read-only: "true"}]] [\$journal:verify \$j]]\n')
		assert v.contains('valid=true') || v.contains("valid='true'"), 'daemon ${d.id}: ${v}'
	}
}

// distributed_store.md §5.3 (cx-platform-store#18 window 9 slice 2): a
// transaction over two groups — g's journal (tenant t) and h's (tenant u) on
// the same three daemons — commits both appends or neither. The program
// reads the debit stream at the transaction's timestamp, appends a debit to
// g and a credit to h, and commits; a second transaction whose body answers
// an error appends nothing; a plain append to the stream after the commit
// lands behind the debit; each daemon applies the same entries.
fn test_a_transaction_over_two_groups_commits_both_appends_or_neither() {
	root := os.join_path(os.temp_dir(), 'cx_grp_txn_${os.getpid()}')
	os.rmdir_all(root) or {}
	mut ds, _ := grp_up_opt(root, 3, [], true)
	defer {
		grp_down(mut ds)
		os.rmdir_all(root) or {}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	open := fn [ds, urls, did] (tenant string, group string) string {
		return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "${tenant}" {group: "${group}" group-read: "own-writes" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	}
	prog := os.join_path(root, 'txn.cx')
	os.write_file(prog, "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n" +
		'[?let [= \$a ${open('t', 'g')}]\n' +
		'      [= \$b ${open('u', 'h')}]\n' +
		'      [= \$seed [\$journal:append \$a [open n=100] {actor: "u" authority: "a" stream: "acct"}]]\n' +
		'      [= \$ok [\$journal:txn (\$a, \$b) [?fn (\$t) [?let\n' +
		'          [= \$seen [\$journal:txn-read \$t \$a "acct"]]\n' +
		'          [= \$d [\$journal:txn-append \$t \$a [debit n=5] {actor: "u" authority: "a" stream: "acct"}]]\n' +
		'          [= \$c [\$journal:txn-append \$t \$b [credit n=5] {actor: "u" authority: "a" stream: "acct"}]]\n' +
		'          [\$count \$seen]]]]]\n' +
		'      [= \$no [?match [\$journal:txn (\$a, \$b) [?fn (\$t) [?let\n' +
		'          [= \$d [\$journal:txn-append \$t \$a [debit n=9] {actor: "u" authority: "a" stream: "acct"}]]\n' +
		'          [err code="cx-err:CXER0100" message="the body refuses"]]]]\n' +
		'        [case [err \$e] [\$concat "ERR " \$e@code]] [else "COMMITTED"]]]\n' +
		'      [= \$late [\$journal:append \$a [late n=1] {actor: "u" authority: "a" stream: "acct"}]]\n' +
		'      [= \$ga [\$journal:since \$a 1 "acct"]]\n' +
		'      [= \$gb [\$journal:since \$b 1 "acct"]]\n' +
		'  [result [ok \$ok] [no \$no] [a [?splice \$ga]] [b [?splice \$gb]]]]\n') or {
		panic(err)
	}
	r := os.execute('${testenv.cx_bin()} --allow-all ${prog}')
	got := r.output
	assert r.exit_code == 0 && got.contains('[result'), 'the program ran: ${r.output}'
	assert got.contains('txn-commit'), 'the transaction committed: ${got}'
	ga := got.all_after('[a').all_before('[b')
	gb := got.all_after('[b')
	assert ga.contains('open') && ga.contains('debit') && ga.contains('late'), 'g holds the seed, the debit and the late append: ${ga}'
	assert ga.index('debit') or { 0 } < ga.index('late') or { 0 }, 'the late append lands behind the debit'
	assert gb.contains('credit'), 'h holds the credit: ${gb}'
	assert !got.contains('n=9'), 'the refused transaction appended nothing: ${got}'
	assert got.contains('CXER0100'), 'the refused transaction answers the body\'s error: ${got}'
}

// distributed_store.md §5.3 property 7: two transactions writing two streams
// in opposite orders both finish — a transaction whose intent meets a live
// one drops its own and runs again, so no cycle of waits forms. Two programs
// run eight transfers each at once, one writing g then h, the other h then
// g; every transfer commits.
fn test_transactions_writing_two_streams_in_opposite_orders_both_finish() {
	root := os.join_path(os.temp_dir(), 'cx_grp_txn2_${os.getpid()}')
	os.rmdir_all(root) or {}
	mut ds, _ := grp_up_opt(root, 3, [], true)
	defer {
		grp_down(mut ds)
		os.rmdir_all(root) or {}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	open := fn [ds, urls, did] (tenant string, group string) string {
		return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "${tenant}" {group: "${group}" group-read: "own-writes" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	}
	mut pids := []int{}
	for k, order in [['\$a', '\$b'], ['\$b', '\$a']] {
		out := os.join_path(root, 'p${k}.out')
		prog := os.join_path(root, 'p${k}.cx')
		text := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n" +
			'[?let [= \$a ${open('t', 'g')}]\n' +
			'      [= \$b ${open('u', 'h')}]\n' +
			'  [?for [in \$i [\$range 1 8]] [yield\n' +
			'    [?match [\$journal:txn (\$a, \$b) [?fn (\$t) [?let\n' +
			'        [= \$x [\$journal:txn-append \$t ${order[0]} [move p=${k} i=[\$string \$i]] {actor: "u" authority: "a" stream: "s"}]]\n' +
			'        [= \$y [\$journal:txn-append \$t ${order[1]} [move p=${k} i=[\$string \$i]] {actor: "u" authority: "a" stream: "s"}]]\n' +
			'        \$i]] {retries: 60}]\n' +
			'      [case [err \$e] [\$io:append-file "${out}" [\$concat "ERR " \$e@code "\\n"]]]\n' +
			'      [else [\$io:append-file "${out}" [\$concat "OK " [\$string \$i] "\\n"]]]]]]]\n'
		pids << grp_run_bg(text, prog, os.join_path(root, 'p${k}.log'))
	}
	grp_wait_pids(pids, 120)
	for k in 0 .. 2 {
		got := os.read_file(os.join_path(root, 'p${k}.out')) or { '' }
		assert got.count('OK ') == 8, 'program ${k} committed every transfer: ${got} ${os.read_file(os.join_path(root,
			'p${k}.log')) or { '' }}'
	}
}

// one transfer of the bank, as two ?let bindings: read both accounts, append
// a debit to one and a credit to the other; every attempt's reads and
// appends go to `attempts` (its id is its transaction's), and every commit's
// id (or a refusal) to `out`
fn grp_bank_txn(k int, i int, src_j string, src string, dst_j string, dst string, attempts string, out string) string {
	vd := 'p${k}-${i}-d'
	vc := 'p${k}-${i}-c'
	vals := fn (v string) string {
		return '[\$strings:join [?for [in \$e ${v}] [where [= [\$name \$e] "entry"]] [yield [\$string \$e/event/mv/@v]]] " "]'
	}
	return '      [= \$r${i} [\$journal:txn (\$a, \$b) [?fn (\$t) [?let\n' +
		'        [= \$rs [\$journal:txn-read \$t ${src_j} "${src}"]]\n' +
		'        [= \$rd [\$journal:txn-read \$t ${dst_j} "${dst}"]]\n' +
		'        [= \$vd [\$concat "${vd}-" [\$string \$t@id]]]\n' +
		'        [= \$vc [\$concat "${vc}-" [\$string \$t@id]]]\n' +
		'        [= \$x [\$journal:txn-append \$t ${src_j} [mv v=\$vd] {actor: "u" authority: "a" stream: "${src}"}]]\n' +
		'        [= \$y [\$journal:txn-append \$t ${dst_j} [mv v=\$vc] {actor: "u" authority: "a" stream: "${dst}"}]]\n' +
		'        [= \$l [\$io:append-file "${attempts}" [\$concat "[txn id=" [\$string \$t@id] " [r stream=${src} vals=\\"" ${vals('\$rs')} "\\"] [r stream=${dst} vals=\\"" ${vals('\$rd')} "\\"] [a stream=${src} val=" \$vd " ] [a stream=${dst} val=" \$vc "]]\\n"]]]\n' +
		'        0]] {retries: 60}]]\n' +
		'      [= \$w${i} [?match \$r${i} [case [err \$e] [\$io:append-file "${out}" [\$concat "ERR " \$e@code "\\n"]]] [else [\$io:append-file "${out}" [\$concat "COMMIT " [\$string \$r${i}@id] "\\n"]]]]]\n'
}

// distributed_store.md §5.3 properties 4 and 5 (txn-bank, the multi-process
// part): three programs run six transfers each at once between accounts on g
// (a1, a2) and on h (b1, b2), while the daemon leading g is killed -9 and
// restarted. Every committed transfer is whole — its debit and its credit,
// or neither — no failed attempt's append is read, and the history of every
// attempt passes tooling/txncheck.cx.
fn test_txn_bank_over_two_groups_under_a_leaseholder_kill() {
	grp_bank('bank', false)
}

// distributed_store.md §5.3 properties 5 and 7 (txn-abandoned, the
// multi-process part): the bank again, with one of its programs killed -9
// mid-run — its transaction in flight is abandoned, pending or staging. The
// others meet its intents, push it once its heartbeat expires (abort or
// recover), and finish every transfer; every transfer is whole, and the
// history (the killed program's unanswered attempts unknown) passes the
// checker.
fn test_txn_abandoned_by_a_killed_coordinator_is_recovered() {
	grp_bank('abandoned', true)
}

// grp_bank_final — the bank's final read: each account's whole order, the
// "[final [r stream= vals=]…]" transaction tooling/txncheck.cx grades as
// naming every stream's order (its header: "a final read of every stream
// names each stream's whole order"). So it reads `linearizable`: at the
// leaseholder after its read barrier (§5.2 Reads). A fresh `own-writes`
// handle has no head-set of its own and reads daemon 1 as it stands — the
// voter the bank restarts when it led g, which may still be catching up and
// answers a prefix: a committed debit or credit read as missing.
fn grp_bank_final(ds []GrpDaemon) string {
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	open := fn [ds, urls, did] (tenant string, group string) string {
		return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "${tenant}" {group: "${group}" group-read: "linearizable" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	}
	acct := fn (j string, st string) string {
		return '    [r stream=${st} vals=[\$strings:join [?for [in \$e [\$journal:since ${j} 1 "${st}"]] [yield [\$string \$e/event/mv/@v]]] " "]]\n'
	}
	return "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/strings']\n" +
		'[?let [= \$a ${open('t', 'g')}]\n' + '      [= \$b ${open('u', 'h')}]\n' + '  [final\n' +
		acct('\$a', 'a1') + acct('\$a', 'a2') + acct('\$b', 'b1') + acct('\$b', 'b2') + '  ]]\n'
}

// cx-platform-store#73 (box-p-rb73: 3 of 15 runs of the bank alone red with
// a G2 cycle through `final` or a transfer half there): the bank's final read
// names every acknowledged append even when daemon 1 — the voter it is
// opened on, and the one the bank restarts when it led g — is behind the
// group. Deterministic: daemon 1 is killed, three more appends are
// acknowledged by daemons 2 and 3, daemons 2 and 3 are stopped (SIGSTOP)
// while daemon 1 restarts, and the final read starts against daemon 1 alone;
// daemons 2 and 3 go on after it answers or 3 s.
fn test_the_bank_final_read_names_every_acknowledged_append_from_a_voter_left_behind() {
	root := os.join_path(os.temp_dir(), 'cx_grp_bankfin_${os.getpid()}')
	os.rmdir_all(root) or {}
	mut ds, dids := grp_up_opt(root, 3, [], true)
	defer {
		for d in ds {
			if d.pid > 0 {
				os.execute('kill -CONT ${d.pid} 2>/dev/null')
			}
		}
		grp_down(mut ds)
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	// appends to a1 through daemon 2 (acknowledged by a majority)
	app := fn [ds, urls, did, root] (first int, last int) string {
		prog := "[?lib 'cx-platform/journal']\n" +
			'[?let [= \$a [\$journal:open "cx-store+xsp://127.0.0.1:${ds[1].xport}/m" "t" {group: "g" group-read: "own-writes" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]]\n' +
			'  [?for [in \$i [\$range ${first} ${last}]] [yield\n' +
			'    [?match [\$journal:append \$a [mv v=[\$concat "x" [\$string \$i]]] {actor: "u" authority: "a" stream: "a1"}]\n' +
			'      [case [err \$e] [\$concat "ERR " \$e@code]] [else "ACK"]]]]]\n'
		path := os.join_path(root, 'app${first}.cx')
		os.write_file(path, prog) or { panic(err) }
		return os.execute('${testenv.cx_bin()} --allow-all ${path}').output
	}
	got1 := app(1, 3)
	assert got1.count('ACK') == 3, 'the first three appends: ${got1}'
	os.execute('kill -9 ${ds[0].pid} 2>/dev/null')
	ds[0].pid = 0
	got2 := app(4, 6)
	assert got2.count('ACK') == 3, 'three more, acknowledged by daemons 2 and 3: ${got2}'
	os.execute('kill -STOP ${ds[1].pid} ${ds[2].pid}')
	grp_start(mut ds[0], ds, dids)
	fin := grp_run_bg(grp_bank_final(ds), os.join_path(root, 'final.cx'), os.join_path(root,
		'final.out'))
	for _ in 0 .. 30 {
		if os.execute('kill -0 ${fin} 2>/dev/null').exit_code != 0 {
			break
		}
		time.sleep(100 * time.millisecond)
	}
	os.execute('kill -CONT ${ds[1].pid} ${ds[2].pid}')
	grp_wait_pids([fin], 60)
	final := os.read_file(os.join_path(root, 'final.out')) or { '' }
	assert final.contains("[r stream=a1 vals='x1 x2 x3 x4 x5 x6']"), 'the final read names all six acknowledged appends: ${final}'
}

fn grp_bank(tag string, kill_client bool) {
	root := os.join_path(os.temp_dir(), 'cx_grp_${tag}_${os.getpid()}')
	os.rmdir_all(root) or {}
	mut ds, dids := grp_up_opt(root, 3, [], true)
	defer {
		grp_down(mut ds)
		os.rmdir_all(root) or {}
	}
	did := code.did_key_from_seed(hex.decode(grp_client_seed) or { panic(err) }) or { panic(err) }
	mut urls := []string{}
	for d in ds {
		urls << 'xsp://127.0.0.1:${d.xport}'
	}
	open := fn [ds, urls, did] (tenant string, group string) string {
		return '[\$journal:open "cx-store+xsp://127.0.0.1:${ds[0].xport}/m" "${tenant}" {group: "${group}" group-read: "own-writes" group-voters: "${urls.join(' ')}" xsp-did: "${did}" xsp-seed-env: "CX_GRP_CLIENT_SEED"}]'
	}
	attempts := os.join_path(root, 'attempts.txt')
	mut pids := []int{}
	for k in 0 .. 3 {
		out := os.join_path(root, 'p${k}.out')
		mut text := "[?lib 'cx-platform/journal']\n[?lib 'cx-stdlib/io']\n[?lib 'cx-stdlib/strings']\n" +
			'[?let [= \$a ${open('t', 'g')}]\n' + '      [= \$b ${open('u', 'h')}]\n'
		for i in 1 .. 7 {
			ga := 'a${(k + i) % 2 + 1}'
			hb := 'b${(k + i + 1) % 2 + 1}'
			text += if i % 2 == 0 {
				grp_bank_txn(k, i, '\$a', ga, '\$b', hb, attempts, out)
			} else {
				grp_bank_txn(k, i, '\$b', hb, '\$a', ga, attempts, out)
			}
		}
		text += '  0]\n'
		pids << grp_run_bg(text, os.join_path(root, 'p${k}.cx'), os.join_path(root, 'p${k}.log'))
	}
	// kill -9 the daemon leading g while the transfers run, then restart it
	// (or, abandoned: kill -9 the third program mid-run)
	time.sleep(600 * time.millisecond)
	lead := if kill_client { 0 } else { grp_leader(ds) }
	if kill_client {
		time.sleep(300 * time.millisecond)
		os.execute('kill -9 ${pids[2]} 2>/dev/null')
	}
	if lead != 0 {
		os.execute('kill -9 ${ds[lead - 1].pid} 2>/dev/null')
		time.sleep(1500 * time.millisecond)
		grp_start(mut ds[lead - 1], ds, dids)
	}
	grp_wait_pids(pids, 180)
	mut commits := []string{}
	for k in 0 .. 3 {
		got := os.read_file(os.join_path(root, 'p${k}.out')) or { '' }
		if kill_client && k == 2 {
			for l in got.split_into_lines() {
				if l.starts_with('COMMIT ') {
					commits << l.all_after('COMMIT ').trim_space()
				}
			}
			continue
		}
		assert got.count('COMMIT ') + got.count('ERR ') == 6, 'program ${k} answered every transfer: ${got} ${os.read_file(os.join_path(root,
			'p${k}.log')) or { '' }}'
		for l in got.split_into_lines() {
			if l.starts_with('COMMIT ') {
				commits << l.all_after('COMMIT ').trim_space()
			}
		}
	}
	assert commits.len >= if kill_client { 10 } else { 12 }, 'most transfers commit across the kill: ${commits.len} of 18'
	// the final order of every account
	fin := grp_run_bg(grp_bank_final(ds), os.join_path(root, 'final.cx'), os.join_path(root,
		'final.out'))
	grp_wait_pids([fin], 60)
	final := os.read_file(os.join_path(root, 'final.out')) or { '' }
	assert final.contains('[final'), 'the final read: ${final}'
	mut hist := '[history\n'
	for l in (os.read_file(attempts) or { '' }).split_into_lines() {
		id := l.all_after('[txn id=').all_before(' ')
		// the killed program's unanswered attempts: unknown (a recovery may
		// have committed them)
		status := if id in commits {
			'ok'
		} else if kill_client && l.contains('val=p2-') {
			'info'
		} else {
			'fail'
		}
		hist += l.replace('[txn id=${id} ', '[txn id=${id} status=${status} ') + '\n'
	}
	hist += '[txn id=final status=ok ${final.all_after('[final').all_before_last(']')}]]\n'
	hpath := os.join_path(root, 'history.cx')
	os.write_file(hpath, hist) or { panic(err) }
	checker := os.real_path(os.join_path(os.dir(@FILE), '..', '..', 'tooling', 'txncheck.cx'))
	v := os.execute('${testenv.cx_bin()} --data=${hpath} ${checker}')
	assert v.output.contains('ok=true'), 'the history is serializable: ${v.output}\n${hist}'
	// whole transfers: a committed debit's credit is there, and nothing else
	for k in 0 .. 3 {
		for i in 1 .. 7 {
			d := final.contains('p${k}-${i}-d')
			c := final.contains('p${k}-${i}-c')
			assert d == c, 'transfer p${k}-${i} is whole: debit ${d}, credit ${c}'
		}
	}
}

// distributed_store.md §5.2 Compaction (cx-private#784, decision 179 (a)): a
// daemon's journal group compacts its log from images, keeping the newest
// 4,096 entries; a voter cut off past that tail catches up from the
// leaseholder's image (each stream taken from the leaseholder's journal,
// byte-identical) and every voter then holds the same verified chain.
fn test_a_voter_cut_off_past_the_tail_catches_up_from_an_image() {
	// a leaseholder keeps 64 MiB of its log for a voter behind it (§5.2
	// Compaction, cx-private#2060): with keep-bytes=0 the cut-off voter is
	// past what it keeps, and is sent an image
	os.setenv('CX_GRP_TEST_KEEP_BYTES', '0', true)
	defer {
		os.unsetenv('CX_GRP_TEST_KEEP_BYTES')
	}
	// cx-platform-store#178 slice 2: the 9,000 appends flush the group log at
	// `barrier` (F_BARRIERFSYNC), not `full` (F_FULLFSYNC an append on a voter);
	// a kill -9 keeps what the kernel holds either way, and the compaction, the
	// image and the chains are what this function reads
	os.setenv('CX_GRP_TEST_LOG_DURABILITY', 'barrier', true)
	defer {
		os.unsetenv('CX_GRP_TEST_LOG_DURABILITY')
	}
	root := os.join_path(os.temp_dir(), 'cx_grp_compact_${os.getpid()}')
	os.rmdir_all(root) or {}
	defer {
		if os.getenv('CX_GRP_KEEP') == '' {
			os.rmdir_all(root) or {}
		}
	}
	mut ds, dids := grp_up(root, 3, [])
	defer {
		grp_down(mut ds)
	}
	lead := grp_leader(ds)
	assert lead != 0
	cut := if lead == 3 { 2 } else { 3 }
	os.execute('kill -9 ${ds[cut - 1].pid}')
	ds[cut - 1].pid = 0
	live := ds.filter(it.pid > 0)
	acks := os.join_path(root, 'acks.txt')
	// three writers, 3,000 appends each: past twice the tail
	mut pids := []int{}
	for k in 0 .. 3 {
		pids << grp_run_bg(grp_client(live, 1 + k * 3000, 3000, acks), os.join_path(root, 'c${k}.cx'),
			os.join_path(root, 'c${k}.out'))
	}
	grp_wait_pids(pids, 900)
	a := os.read_file(acks) or { '' }
	assert a.count('OK ') == 9000, 'acknowledged ${a.count('OK ')} of 9,000'
	llog := os.read_file('${ds[lead - 1].dir}/serve.log') or { '' }
	assert llog.contains('group g compacted its log through '), 'the leaseholder never compacted its log after 9,000 entries'
	// the cut-off voter comes back behind the leaseholder's log: an image
	grp_start(mut ds[cut - 1], ds, dids)
	mut caught := false
	for _ in 0 .. 1200 {
		clog := os.read_file('${ds[cut - 1].dir}/serve.log') or { '' }
		if clog.contains('group g installed the image at ') {
			caught = true
			break
		}
		time.sleep(100 * time.millisecond)
	}
	clog := os.read_file('${ds[cut - 1].dir}/serve.log') or { '' }
	assert caught, 'the voter cut off past the tail installed no image:\n${clog}'
	time.sleep(3 * time.second)
	grp_down(mut ds)
	c1 := grp_chain(ds[lead - 1].dir, os.join_path(root, 'chain-lead.txt'))
	assert c1.contains('[chain'), c1
	assert c1.contains('seq=9000') || c1.contains('seq="9000"'), 'leaseholder head: ${c1}'
	for d in ds {
		c := grp_chain(d.dir, os.join_path(root, 'chain${d.id}.txt'))
		assert c == c1, 'voter ${d.id} chain differs:\n${c}\nvs\n${c1}'
	}
}

// What a test leaves behind when it fails mid-way (box-p cs137b, p2sr35e,
// p2sr35f: cx clients of test_a_voter_cut_off_past_the_tail_catches_up_from_an_image
// outlived the test file and held make's output pipe 55 min). A failed
// assert leaves its function through the function's defers, the path this
// one leaves by: a group of three daemons, one of them stopped mid-drain
// (it does not answer SIGTERM), and a client still appending. When the
// function is gone, none of the four processes it started is alive.
fn grp_leave_mid_way(root string, mut started []int) ! {
	mut ds, _ := grp_up(root, 3, [])
	defer {
		grp_down(mut ds)
	}
	for d in ds {
		started << d.pid
	}
	os.execute('kill -STOP ${ds[2].pid}')
	started << grp_run_bg(grp_client(ds, 1, 100000, os.join_path(root, 'acks.txt')), os.join_path(root,
		'c.cx'), os.join_path(root, 'c.out'))
	time.sleep(500 * time.millisecond)
	return error('leaves mid-way, as a failed assert does')
}

fn test_a_test_that_leaves_mid_way_leaves_no_daemon_and_no_client_behind() {
	root := os.join_path(os.temp_dir(), 'cx_grp_reap_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root) or { panic(err) }
	defer {
		os.rmdir_all(root) or {}
	}
	mut started := []int{}
	grp_leave_mid_way(root, mut started) or {}
	left := started.filter(it > 0 && os.execute('kill -0 ${it} 2>/dev/null').exit_code == 0)
	for p in left {
		// the red run leaves nothing behind either
		os.execute('kill -CONT ${p} 2>/dev/null; kill -9 ${p} 2>/dev/null')
	}
	assert started.len == 4, 'started ${started}'
	assert left.len == 0, 'alive after the function left: ${left} of ${started}'
}
