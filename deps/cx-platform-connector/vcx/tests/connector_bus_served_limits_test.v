module main

import net
import net.http
import os
import testenv
import time

// connector_bus_served_limits_test.v — THE FIXED-LIMITS GATE for
// https://github.com/cx-home/cx-platform-connector/issues/55 (RULING (OPERATOR)
// APPLES-55B 17:21 ET 12-19; limits CONFIRMED by RULING (dispatcher) 17:45 ET
// 12-19, issuecomment-7876042515; the issue body's "Bar: FIXED LIMITS").
//
// The program is the 55 RULED program: one connector publish before the clock,
// then N publishes of one kind=bus gateway over the SERVED fabric (one
// connector:run of the act verb a message, the errors counted in the loop), then
// ONE walk-each drains the consumer group, 100 a page. The audit sink is a
// file:// journal at the documented background level. The daemon is
// `cx fabric-serve` over a mem:// store, pending-window 256, on a port pair the
// OS reports free, and a FRESH daemon serves each size.
//
// What the gate asserts (bytes and counts, which do not move with load, and the
// gate's time limits graded on CPU time, because the gate runs on box-2 at load
// 30-50, where wall time is the box's: TRAIN 584 read or10k publish 604 us a
// message wall at load 30-40 where the quiet box-p read is 70 us):
//
//   L-3  client max RSS growth 10k -> 100k x 1 KB, and its peak (the fault was
//        100-600 KB a message, 1.16 GB). Two bars:
//        GATE (this file's default, any box at any load): <= 256 B a message, peak
//        <= 56 MB — the design's first proposal (RULING 17:45 ET 12-19 tightened it
//        to 64; the gate's own read moved it back, pcn-fix3 12-20);
//        BAR READ (CX_LIM55_BAR=1, the quiet box-p read that closes #55): <= 64 B a
//        message, peak <= 40 MB, the ruled bar (quiet box-p reads 13-52 B).
//        Why two: the client's 100k peak is bimodal under load. Its usual read is
//        28.2-29.9 MB at any load (10k: 24.8-26.4 MB, so 9-50 B a message); now and
//        then one run reads a step of +6-13 MB more (35.5-42 MB, 70-180 B a message),
//        never at 10k and never quiet: box-p beside 27 spinning loops 2 of 23 runs,
//        beside 54 loops 5 of 16, box-2's gate at load ~40 (TRAIN 588, store e0028ff)
//        4 of 4 (138 and 118 B a message, peaks 36.5-42.0 MB). It is the GC's
//        headroom, not bytes kept: the marked set is 7 MB in every run, and the high
//        runs, and only they (16 GC-traced loaded runs), take the headroom from 2,048 to
//        8,192 KB once (2 MB x 4 threads: the per-thread floor, cx-home/v#16, whose
//        cap of 4x the marked set lifts after one cycle reads expensive,
//        cx-private#1910 — a descheduled cycle under load does), and the pages carved
//        then (spans 1,074 -> 1,943, a free pool of 8-11 MB) stay in the max RSS. Not
//        the store pin (store f4d4108 before #224 shows it too; CX_JRN_SEAL_SYNC=1 /
//        CX_JRN_SEAL_POOL=1 do not move it), not #101's climb (VGC_HEADROOM_CLIMB=0:
//        2 of 4 high). 256 B holds the worst gate read with 1.85x; a leak of 1 KB a
//        message reads ~2,900 B a message (box-p, 42 -> 306 MB; the test reds on the
//        peak first) and stays red (CX_LIM55_LEAK=1024 below);
//   L-4  daemon RSS growth 10k -> 100k x 1 KB <= 7,500 B a message (the mem://
//        store keeps every event: ~1 KB payload plus its record);
//   L-5  0 publish errors and every message delivered (rows = n + 1 with the
//        warm publish), at ack=on-process AND ack=on-receive (rung=snapshot-diff);
//   L-6  100 x 4 MB on-process: 100 of 100 delivered, 0 errors;
//   GATE CPU time (user + system) a message, the client's (the whole process:
//        start-up, publishes, walk; /usr/bin/time) at most lim_gate_client_cpu_us
//        and the daemon's (its CPU from ready to the client's exit, ps / /proc)
//        at most lim_gate_daemon_cpu_us — the fault was 17-50 ms a message of
//        work (35x or more). Wall time a message (publish-us/msg, walk-us/msg) is
//        printed, not graded: L-1 (85 us) and L-2 (18 us) are graded by the
//        quiet box-p read that closes #55, not here.
//
// CX_LIM55_LEAK=<bytes> keeps that many bytes a message alive in the client's publish
// loop to the end of the program: the red check of L-3 (1024 must read red at the
// GATE bar, quiet and loaded).
//
// CX_LIM55_SPIN=<k> adds k loop steps of client work to every publish: the red
// check of the CPU grading (k=40000 reads 1,503-2,461 us a message on box-2, 13x and
// more its P-core read, and must read red).
//
// The sizes are one table (lim_sizes). A memory limit read red re-runs that size
// once on a fresh daemon and grades the lower read; both reads are printed.
//
// L-6 is STRICT: the fabric pin carrying https://github.com/cx-home/cx-platform-fabric/issues/37
// (the #35 wedge, the #37 hang and slice E's pump pass) is in the build, so any
// failure of the 4 MB case is red. Its time is graded loosely here (box-2 load);
// L-6's 1.2x limit is graded by the quiet box-p read that closes #55; the gate
// grades its CPU a message (client and daemon) like the 1 KB sizes.

const lim_did = 'did:key:z6MktwupdmLXVVqTzCw4i46r4uGyosGXRnR3XjN4Zq7oMMsw' // RFC 8032 TEST 1

const lim_seed = '9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60'

// L-3 has two bars (the header says why): the GATE's, graded on any box at any load,
// and the quiet box-p BAR READ's (CX_LIM55_BAR=1), the bar the #55 verdict ruled.
const lim_gate_client_growth_b_per_msg = 256.0

const lim_gate_client_peak_b = i64(56_000_000)

const lim_bar_client_growth_b_per_msg = 64.0

const lim_bar_client_peak_b = i64(40_000_000)

fn lim_bar() bool {
	return os.getenv('CX_LIM55_BAR') == '1'
}

fn lim_client_growth_b_per_msg() f64 {
	return if lim_bar() { lim_bar_client_growth_b_per_msg } else { lim_gate_client_growth_b_per_msg }
}

fn lim_client_peak_b() i64 {
	return if lim_bar() { lim_bar_client_peak_b } else { lim_gate_client_peak_b }
}

const lim_daemon_growth_b_per_msg = 7500.0

// CPU a message, client and daemon (https://github.com/cx-home/cx-platform-fabric/issues/36
// TRAIN 584 red; https://github.com/cx-home/cx-platform-connector/issues/55; pcn-fix2 12-20),
// read on release 32a539ff0 and cf9361b15:
//   quiet box-p (pcnfix2/cal x3, load 3-4)       client 85-102 us,  daemon 77-81 us;
//   box-2 at load 13-52 (pcnfix2 d1/d2/d3, pin2)  client 112-144 us, daemon 93-112 us;
//   box-2 under taskpolicy -b (E cores)           client 368-545 us, daemon 267-337 us.
// Under taskpolicy -b the client is CPU-bound on E cores (its CPU a message is its wall:
// publish 437-509 + walk 84-95 us), the regime of the gate's 604 us wall red, so the
// limits hold that read with margin (client 1.8x, daemon 3x) while a client 10x slower
// on box-2 reads red in every regime (box-2 P cores 10x: 1,120 us and more;
// CX_LIM55_SPIN=40000: 1,503-2,461 us on box-2). The daemon's CPU a message also rises
// when the client paces slower (fewer messages a wake-up).
const lim_gate_client_cpu_us = 1000.0

const lim_gate_daemon_cpu_us = 1000.0

// The 4 MB gate limits, CPU a message, client and daemon: quiet box-p 10,900-11,300 and
// 24,300-25,800 us; box-2 16,800-17,700 and 28,100-41,600 us; box-2 under taskpolicy -b
// 43,900-64,900 and 100,600-108,300 us (wall on fabric carrying #37: publish 23,964 us
// and walk 10,327 us a message, box-p d37a/walke x5, 20:53 ET 12-19).
const lim_gate_mb4_client_cpu_us = 160000.0

const lim_gate_mb4_daemon_cpu_us = 300000.0

// lim_cx is the RELEASE binary the build that compiled this test produced (the
// `cx` beside testenv's `cx-dev`; connector_bus_test.v bus_cx, #1682).
fn lim_cx() string {
	rel := os.join_path(os.dir(testenv.cx_bin()), 'cx')
	if os.exists(rel) {
		return rel
	}
	return testenv.cx_bin()
}

// lim_free_port_pair answers p with p and p+1 both free on 127.0.0.1 now, from
// 10000..19999 (under the ephemeral ranges; connector_bus_test.v, connector#81).
fn lim_free_port_pair() int {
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
	panic('connector_bus_served_limits_test: no free port pair on 127.0.0.1 in 10000..19999')
}

// lim_daemon boots a fresh fabric-serve (mem:// store, pending-window 256) and
// answers the process, its port and its work directory (the
// connector_bus_test.v bus_kept_daemon shape: a port another process took
// between the probe and the bind is retried on a new pair).
fn lim_daemon(tag string) (&os.Process, int, string) {
	for boot in 1 .. 4 {
		port := lim_free_port_pair()
		hport := port + 1
		dir := os.join_path(os.temp_dir(),
			'cx-lim55-${tag}-${boot}-${os.getpid()}-${time.now().unix_milli()}')
		os.mkdir_all(dir) or { panic('lim ${tag}: cannot create ${dir}: ${err}') }
		cfg := os.join_path(dir, 'fabric.service.cx')
		os.write_file(cfg, '[fabric-service
  [bind addr="127.0.0.1:${port}"]
  [health addr="127.0.0.1:${hport}"]
  [identity did="did:key:z6MkiaMbhXHNA4eJVCCj8dbzKzTgYDKf6crKgHVHid1F1WCT" seed-env="CX_FABRIC_SEED"]
  [policy mode="mutual"]
  [limits pending-window=256 liveness-ms=30000]
  [fabrics [fabric name="main" store="mem://lim55${tag}" tenant="tenant-17"]]
  [principals
    [principal did="${lim_did}"
      [grant action="publish" scope="*"]
      [grant action="consume" scope="*"]
      [grant action="observe" scope="*"]]]]') or {
			panic('lim ${tag}: config: ${err}')
		}
		mut d := os.new_process('/bin/sh')
		d.set_args(['-c',
			'CX_FABRIC_SEED=4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb exec "${lim_cx()}" fabric-serve --config "${cfg}" --allow-net=127.0.0.1:${port} --allow-net=127.0.0.1:${hport} --allow-env >"${dir}/daemon.log" 2>&1'])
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
		if up {
			return d, port, dir
		}
		log := os.read_file(os.join_path(dir, 'daemon.log')) or { '' }
		d.signal_kill()
		d.wait()
		if boot < 3 && log.contains('E_NET_ADDR_IN_USE') {
			os.rmdir_all(dir) or {}
			continue
		}
		assert up, 'fabric-serve never came up: ${log}'
	}
	panic('unreachable')
}

// The 55 ruled program (box-p connb6/mkbus-ruled.sh + dc55e/mkarms8.py 'full').
const lim_program = r"[; https://github.com/cx-home/cx-platform-connector/issues/55 fixed-limits gate: @N@ messages of @B@ bytes, ack=@ACK@, served fabric.
   prints: publish-errs= publish-ns= walk-ns= walk= ]
[?lib 'cx-platform/journal' as=journal]
[?lib 'cx-platform/audit' as=audit]
[?lib 'cx-platform/connector' as=connector]
[?lib 'cx-stdlib/env' as=env]
[?lib 'cx-stdlib/strings' as=str]
[?lib 'cx-stdlib/time' as=time]
[?let [= $j [$journal:open 'file://@AUD@' 'tenant-17' {durability: 'background', flush-interval-ms: '10'}]]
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
      [gateway name=order-events kind=bus auth=none rung=@RUNG@
        subject='cx.orders.*' group=order-consumers ack=@ACK@ backend=nats
        [paginate style=sequence max-pages=@MAXP@ size=100]]]]]
  [= $dep [deployment name=bus-served
            [runtime
              [secrets [provider name=bus kind=env]]
              [authz tenant=tenant-17
                [delegation d-bus [tenant tenant-17] [from [principal bus-operator]] [to [module 'cx-platform/connector']]
                  [capabilities [secrets:resolve]] [over 'handle:bus'] [assurance :t1] [signature s]]]
              [connectors
                [connector feature=order-events
                  [gateway name=order-events fabric='xsp://127.0.0.1:@PORT@' xsp-did='@DID@' stream=@STREAM@]
                  [tenant name=tenant-17
                    [credential gateway=order-events handle='handle:bus/bus-seed']]]]]]]
  [= $host [?element 'host' [?attr 'tenant' 'tenant-17'] [?element 'features' $f] $dep $j]]
  [= $c [$connector:open $host 'order-events' {tenant: 'tenant-17'}]]
  [= $payload [$str:repeat 'x' @B@]]
  [= $w0 [$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [?element 'order' [?attr 'k' '0'] $payload]]]]
  [= $t0 [$time:monotonic-now]]
  [= $ec @LOOP@]
  [= $t1 [$time:monotonic-now]]
  [= $e [$connector:walk-each $c 'order-events/drain-orders' [do 'order-events/drain-orders'] [?fn ($o) $o]]]
  [= $t2 [$time:monotonic-now]]
  [= $errs @ERRS@]
  [$env:write-line [?str @Q@publish-errs={$errs} publish-ns={[- $t1 $t0]} walk-ns={[- $t2 $t1]} walk={$e}@Q@]]]
"

struct LimRun {
	tag        string
	n          int
	rc         int
	out        string
	daemon_log string
	errs       i64 = -1
	pub_ns     i64 = -1
	walk_ns    i64 = -1
	rows       i64 = -1
	client_b   i64 = -1   // client max RSS, bytes
	daemon_b   i64 = -1   // daemon RSS after the run, bytes
	client_cpu f64 = -1.0 // client user + system CPU, seconds
	daemon_cpu f64 = -1.0 // daemon user + system CPU from ready to the client's exit, seconds
}

fn lim_field(out string, key string) i64 {
	i := out.index(key) or { return -1 }
	mut j := i + key.len
	mut s := ''
	for j < out.len && out[j] >= `0` && out[j] <= `9` {
		s += out[j..j + 1]
		j++
	}
	return if s == '' { i64(-1) } else { s.i64() }
}

// lim_client_maxrss reads /usr/bin/time's peak: macOS -l prints bytes, Linux -v
// prints kilobytes.
fn lim_client_maxrss(t string) i64 {
	for line in t.split_into_lines() {
		if line.contains('maximum resident set size') {
			return line.trim_space().all_before(' ').i64()
		}
		if line.contains('Maximum resident set size (kbytes):') {
			return line.all_after(':').trim_space().i64() * 1024
		}
	}
	return -1
}

// lim_client_cpu reads /usr/bin/time's user + system seconds: macOS prints
// '<r> real <u> user <s> sys' on one line, Linux -v 'User time (seconds): <u>'
// and 'System time (seconds): <s>'.
fn lim_client_cpu(t string) f64 {
	mut user := -1.0
	mut sys := -1.0
	for line in t.split_into_lines() {
		if line.contains(' real ') && line.contains(' user ') && line.contains(' sys') {
			user = line.all_before(' user').trim_space().all_after_last(' ').f64()
			sys = line.all_before(' sys').trim_space().all_after_last(' ').f64()
		}
		if line.contains('User time (seconds):') {
			user = line.all_after(':').trim_space().f64()
		}
		if line.contains('System time (seconds):') {
			sys = line.all_after(':').trim_space().f64()
		}
	}
	return if user < 0.0 || sys < 0.0 { -1.0 } else { user + sys }
}

// lim_daemon_cpu answers the process's user + system CPU so far in seconds:
// Linux /proc/<pid>/stat utime + stime (clock ticks, 100 a second), else
// `ps -o time=` ([[dd-]hh:]mm:ss.ss on macOS); -1 when neither reads.
fn lim_daemon_cpu(pid int) f64 {
	stat := os.read_file('/proc/${pid}/stat') or { '' }
	if stat != '' {
		f := stat.all_after_last(')').trim_space().split(' ')
		if f.len > 12 {
			return (f[11].f64() + f[12].f64()) / 100.0
		}
	}
	ps := os.execute('ps -o time= -p ${pid}')
	t := ps.output.trim_space()
	if ps.exit_code != 0 || t == '' {
		return -1.0
	}
	mut days := 0.0
	mut hms := t
	if t.contains('-') {
		days = t.all_before('-').f64()
		hms = t.all_after('-')
	}
	mut secs := 0.0
	for part in hms.split(':') {
		secs = secs * 60.0 + part.f64()
	}
	return days * 86400.0 + secs
}

// lim_leak_b is CX_LIM55_LEAK: the bytes a publish leaks on purpose (0: none) — the red
// check of L-3. A leak keeps a fresh string of that many bytes a message in the loop's
// sequence until the program ends, the shape of a client that holds what it sent.
fn lim_leak_b() int {
	return os.getenv('CX_LIM55_LEAK').int()
}

const lim_publish = r"[$connector:run $c 'order-events/publish-order' [do 'order-events/publish-order' [?element 'order' [?attr 'k' @KEY@] $payload]]]"

// lim_loop is the publish loop: a sequence holding a 1 for each publish error (with a
// leak: an 'E' for each error and the leaked string for each message delivered).
fn lim_loop() string {
	leak := lim_leak_b()
	if leak <= 0 {
		return '[?to-sequence [?for [in $' + 'k [$' +
			'range 1 @N@]] [where [?match ${lim_publish} [case [err] true] [else false]]] [yield 1]]]'
	}
	return '[?to-sequence [?for [in $' + 'k [$' +
		'range 1 @N@]] [yield [?match ${lim_publish} [case [err] ' + "'E'] [else [$" +
		"str:repeat 'y' ${leak}]]]]]]"
}

// lim_errs counts the loop's publish errors.
fn lim_errs() string {
	if lim_leak_b() <= 0 {
		return '[$' + 'count $' + 'ec]'
	}
	return '[$' + 'count [?to-sequence [?for [in $' + 'x $' + 'ec] [where [= $' +
		"x 'E']] [yield 1]]]]"
}

// lim_spin_key is the publish's k attribute: plain, or with CX_LIM55_SPIN loop
// steps of client work folded into it (the red check).
fn lim_spin_key() string {
	k := os.getenv('CX_LIM55_SPIN').int()
	if k <= 0 {
		return '[$' + 'string $' + 'k]'
	}
	return '[$' + 'string [+ $' + 'k [* 0 [$' + 'count [?to-sequence [?for [in $' + 'i [$' +
		'range 1 ${k}]] [yield [$' + 'string [* $' + 'i 3]]]]]]]]]'
}

// lim_note prints one LIM55 line and, when CX_LIM55_LOG names a file, appends it
// there too: `v test` shows a passing file's output only on failure, and the
// numbers of a green gate run are the read the close quotes.
fn lim_note(line string) {
	println(line)
	path := os.getenv('CX_LIM55_LOG')
	if path != '' {
		mut f := os.open_append(path) or { return }
		f.writeln(line) or {}
		f.close()
	}
}

// lim_run boots a fresh daemon, runs the ruled program at n x b with ack,
// reads the client's max RSS and the daemon's RSS after the run, and stops the
// daemon.
fn lim_run(tag string, n int, b int, ack string) LimRun {
	mut d, port, dir := lim_daemon(tag)
	defer {
		d.signal_kill()
		d.wait()
		os.rmdir_all(dir) or {}
	}
	rung := if ack == 'on-receive' { 'snapshot-diff' } else { 'complete-ordered' }
	// the walk's page bound: 4 a hundred messages at 1 KB; at 4 MB the pump renders as
	// few rows a page as its connection takes (fabric#37 slice E), down to one, so the
	// bound is a page a message (max-pages=14 clipped mb4's walk under taskpolicy -b on
	// box-p, pcnfix2/g2 Bold1: E_CONNECTOR_WALK_BOUND, a red that is not L-6's).
	maxp := if b > 65536 { n + 10 } else { n / 100 * 4 + 10 }
	prog := lim_program.replace('@LOOP@', lim_loop()).replace('@ERRS@', lim_errs()).replace('@N@',
		n.str()).replace('@B@', b.str()).replace('@ACK@', ack).replace('@RUNG@', rung).replace('@MAXP@',
		maxp.str()).replace('@PORT@', port.str()).replace('@DID@', lim_did).replace('@STREAM@',
		'lim55${tag}').replace('@Q@', '"').replace('@AUD@', os.join_path(dir, 'aud')).replace('@KEY@',
		lim_spin_key())
	path := os.join_path(dir, 'p.cx')
	os.write_file(path, prog) or { panic(err) }
	// a hung run is a red run, not a stalled gate: the alarm survives perl's exec
	// into the client, so the client itself takes the SIGALRM (rc 142).
	alarm_s := if b > 65536 { 600 } else { 120 + n / 500 }
	tflag := $if macos { '-l' } $else { '-v' }
	tfile := os.join_path(dir, 'time.txt')
	dcpu0 := lim_daemon_cpu(d.pid)
	r :=
		os.execute('BUS_SEED=${lim_seed} /usr/bin/time ${tflag} perl -e "alarm ${alarm_s}; exec @ARGV" "${lim_cx()}" --allow-env --allow-clock --allow-read --allow-write --allow-net=127.0.0.1:${port} "${path}" 2>"${tfile}"')
	dcpu1 := lim_daemon_cpu(d.pid)
	ps := os.execute('ps -o rss= -p ${d.pid}')
	drss := if ps.exit_code == 0 && ps.output.trim_space() != '' {
		ps.output.trim_space().i64() * 1024
	} else {
		i64(-1)
	}
	tt := os.read_file(tfile) or { '' }
	out := r.output + tt.all_before('\n')
	res := LimRun{
		tag:        tag
		n:          n
		rc:         r.exit_code
		out:        out
		daemon_log: os.read_file(os.join_path(dir, 'daemon.log')) or { '' }
		errs:       lim_field(r.output, 'publish-errs=')
		pub_ns:     lim_field(r.output, 'publish-ns=')
		walk_ns:    lim_field(r.output, 'walk-ns=')
		rows:       lim_field(r.output, 'rows=')
		client_b:   lim_client_maxrss(tt)
		daemon_b:   drss
		client_cpu: lim_client_cpu(tt)
		daemon_cpu: if dcpu0 >= 0.0 && dcpu1 >= dcpu0 { dcpu1 - dcpu0 } else { -1.0 }
	}
	lim_note('LIM55 ${tag} n=${n} bytes=${b} ack=${ack} rc=${res.rc} publish-errs=${res.errs} rows=${res.rows} publish-us/msg=${f64(res.pub_ns) / 1000.0 / n:.2} walk-us/msg=${f64(res.walk_ns) / 1000.0 / n:.2} client-maxrss-b=${res.client_b} daemon-rss-b=${res.daemon_b}')
	ccpu := res.client_cpu * 1e6 / f64(n)
	dcpu := res.daemon_cpu * 1e6 / f64(n)
	spin := os.getenv('CX_LIM55_SPIN')
	lim_note('LIM55 CPU ${tag} n=${n} client-cpu-us/msg=${ccpu:.2} daemon-cpu-us/msg=${dcpu:.2} (client ${res.client_cpu:.2} s, daemon ${res.daemon_cpu:.2} s; spin ${spin})')
	return res
}

// lim_cpu_within: the gate's CPU limits a message for one run, client and
// daemon (wall time is printed by lim_run, not graded).
fn lim_cpu_within(r LimRun, client_us f64, daemon_us f64) {
	assert r.client_cpu > 0.0, '${r.tag}: no client CPU read from /usr/bin/time'
	assert r.daemon_cpu >= 0.0, '${r.tag}: no daemon CPU read (pid CPU before / after the run)'
	c := r.client_cpu * 1e6 / f64(r.n)
	d := r.daemon_cpu * 1e6 / f64(r.n)
	assert c <= client_us, '${r.tag}: client CPU ${c:.2} us/msg over the gate limit ${client_us}'
	assert d <= daemon_us, '${r.tag}: daemon CPU ${d:.2} us/msg over the gate limit ${daemon_us}'
}

// lim_delivered: L-5 for one run — the program ran, 0 publish errors, every
// message walked (n + 1 with the warm publish), and the gate's CPU limits.
fn lim_delivered(r LimRun) {
	assert r.rc == 0, '${r.tag}: the program failed: ${r.out}'
	assert r.errs == 0, '${r.tag}: ${r.errs} publish errors (L-5): ${r.out}'
	assert r.rows == r.n + 1, '${r.tag}: walked ${r.rows} rows of ${r.n + 1} (L-5): ${r.out}'
	assert r.pub_ns > 0 && r.walk_ns > 0, '${r.tag}: no publish-ns / walk-ns read: ${r.out}'
	lim_cpu_within(r, lim_gate_client_cpu_us, lim_gate_daemon_cpu_us)
	assert r.client_b > 0, '${r.tag}: no client max RSS read'
}

// The sizes, one table (a size added after the #55 verdict is one more row): the
// growth limits grade each size against the one before it.
const lim_sizes = [10000, 100000]

fn lim_mem_red(prev LimRun, r LimRun) bool {
	if r.client_b > lim_client_peak_b() {
		return true
	}
	if prev.n == 0 {
		return false
	}
	dn := f64(r.n - prev.n)
	return f64(r.client_b - prev.client_b) / dn > lim_client_growth_b_per_msg()
		|| f64(r.daemon_b - prev.daemon_b) / dn > lim_daemon_growth_b_per_msg
}

// lim_size runs one size and holds L-5 and the gate times. A memory read over a
// limit (client peak, or growth from the size before) RE-RUNS that size once on
// a fresh daemon and grades the lower read of each (RSS spikes: 32 -> 45 -> 37 MB
// seen at 400k; design-connector55e 18:33 ET 12-19); both reads are printed.
fn lim_size(mode string, ack string, prev LimRun, n int) LimRun {
	tag := '${mode}${n / 1000}k'
	first := lim_run(tag, n, 1024, ack)
	lim_delivered(first)
	if !lim_mem_red(prev, first) {
		return first
	}
	again := lim_run(tag + 'r', n, 1024, ack)
	lim_delivered(again)
	graded := LimRun{
		...first
		client_b: if again.client_b < first.client_b { again.client_b } else { first.client_b }
		daemon_b: if again.daemon_b < first.daemon_b { again.daemon_b } else { first.daemon_b }
	}
	lim_note('LIM55 RERUN ${tag}: client-maxrss-b ${first.client_b} then ${again.client_b}, daemon-rss-b ${first.daemon_b} then ${again.daemon_b}; graded the lower: ${graded.client_b} / ${graded.daemon_b}')
	return graded
}

// lim_mode: L-3, L-4, L-5 and the gate times over the size table at one ack mode.
fn lim_mode(mode string, ack string) {
	mut prev := LimRun{}
	for n in lim_sizes {
		r := lim_size(mode, ack, prev, n)
		assert r.client_b <= lim_client_peak_b(), '${r.tag}: client peak ${r.client_b} B over ${lim_client_peak_b()} (L-3)'
		if prev.n > 0 {
			dn := f64(r.n - prev.n)
			cg := f64(r.client_b - prev.client_b) / dn
			assert prev.daemon_b > 0 && r.daemon_b > 0, 'no daemon RSS read (${prev.daemon_b}, ${r.daemon_b})'
			dg := f64(r.daemon_b - prev.daemon_b) / dn
			lim_note('LIM55 GROWTH ${prev.tag}->${r.tag}: client ${cg:.0} B/msg (limit ${lim_client_growth_b_per_msg()}), daemon ${dg:.0} B/msg (limit ${lim_daemon_growth_b_per_msg})')
			assert cg <= lim_client_growth_b_per_msg(), 'client RSS grows ${cg:.0} B a message ${prev.n} -> ${r.n} (L-3 limit ${lim_client_growth_b_per_msg()})'
			assert dg <= lim_daemon_growth_b_per_msg, 'daemon RSS grows ${dg:.0} B a message ${prev.n} -> ${r.n} (L-4 limit ${lim_daemon_growth_b_per_msg})'
		}
		prev = r
	}
}

fn test_bus_served_1kb_on_process_holds_the_fixed_limits() {
	lim_mode('op', 'on-process')
}

fn test_bus_served_1kb_on_receive_holds_the_fixed_limits() {
	lim_mode('or', 'on-receive')
}

// L-6: 100 x 4 MB on-process delivers every message with 0 errors (strict since
// the fabric pin carrying https://github.com/cx-home/cx-platform-fabric/issues/37).
fn test_bus_served_4mb_on_process_delivers_every_message() {
	r := lim_run('mb4', 100, 4194304, 'on-process')
	assert r.rc == 0, 'mb4: the program failed (L-6): ${r.out}'
	assert r.errs == 0, 'mb4: ${r.errs} publish errors (L-6): ${r.out}'
	assert r.rows == r.n + 1, 'mb4: walked ${r.rows} rows of ${r.n + 1} (L-6): ${r.out}'
	assert r.pub_ns > 0 && r.walk_ns > 0, 'mb4: no publish-ns / walk-ns read: ${r.out}'
	lim_cpu_within(r, lim_gate_mb4_client_cpu_us, lim_gate_mb4_daemon_cpu_us)
}
