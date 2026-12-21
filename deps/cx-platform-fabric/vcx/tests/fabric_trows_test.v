// fabric_trows_test.v — the transient plane's rows (cx-platform-fabric#11; fabric.md §6, §12; decision 79 (a)):
// the plane measured against NATS core on the same shapes, run only under CX_FABRIC_TROWS=1 (skipped otherwise).
// One `cx fabric-serve` daemon; every client a raw XSP connection of this process (xsp.md §2 frames, attached with
// the $xsp-auth calculus), so the rows measure the daemon and one monotonic clock times every step. The NATS arm
// (CX_FABRIC_TROWS_ARM=nats) runs the same workload with fabric_trows_nats/FabricTrowsNats.java (the NATS client
// protocol, no library) in a JDK image against one server of the official nats image, or on the host against a host
// nats-server under CX_FABRIC_TROWS_NATS_SERVER (where containers run in a VM). One row per run:
//   fanout     one publisher, S live subscribers (1 / 10 / 100): E events one at a time, each sent once every
//              subscriber holds the one before; latency = the last subscriber's receipt - the send (p50, p99)
//   rate       1 KB events, 10 subscribers: one publisher (pubs=1) or ten (pubs=10) sending N events as fast as the
//              connection takes them; events/s = N / (the last subscriber's last receipt - the first send)
//   latest     a 10,000-event burst with one slow subscriber (window=1, one credit per 10 ms) beside a fast one:
//              the publisher's burst time with and without it, what the slow one holds last
//   memory     the daemon's resident set: idle, with 100 subscribers attached, at the peak of the pubs=10 run
// Every receipt is counted per subscriber: lost = sent - received on an undeclared subscription, doubled = a
// receipt of one event twice. A subscriber's reader records its receipts with no lock across subscribers (its own
// row of receipt times and its own counter; the per-event count and the doubled count are atomic adds): one mutex
// across ten readers at NATS core's rate (1.4 to 3.2 million receipts a second) measures the mutex — the NATS
// arm's client records the same way.
module main

import code
import encoding.base64
import encoding.hex
import net
import os
import sync.stdatomic
import testenv
import time

const ft_eph_priv_hex = '77076d0a7318a57d3c16c17251b26645df4c2f87ebc0992ab177fba51db92c2a' // RFC 7748 alice
const ft_eph_pub_hex = '8520f0098930a754748b7ddcb43ef75a0dbf3a0d26381af4eba4a98eaa9b4e6a'
const ft_host_seed = '3333333333333333333333333333333333333333333333333333333333333333'
const ft_client_seed = '5555555555555555555555555555555555555555555555555555555555555555'
const ft_prelude = "[?lib 'cx-stdlib/xsp' as=xsp]\n[?lib 'cx-platform/xsp-auth']\n[?lib 'cx-stdlib/bytes' as=bytes]\n" +
	"[?lib 'cx-stdlib/io' as=io]\n[?lib 'cx-stdlib/strings' as=str]\n"

fn ft_on() bool {
	return os.getenv('CX_FABRIC_TROWS') == '1'
}

fn ft_cx() string {
	c := os.getenv('CX_FABRIC_TROWS_CX')
	return if c != '' { c } else { testenv.cx_bin() }
}

fn ft_int_env(name string, d int) int {
	v := os.getenv(name)
	return if v == '' { d } else { v.int() }
}

fn ft_row(s string) {
	println(s)
	out := os.getenv('CX_FABRIC_TROWS_OUT')
	if out != '' {
		mut f := os.open_append(out) or { panic(err) }
		f.writeln(s) or {}
		f.close()
	}
}

fn ft_now() i64 {
	return i64(time.sys_mono_now())
}

fn ft_pct(xs []f64, p f64) f64 {
	if xs.len == 0 {
		return 0
	}
	mut s := xs.clone()
	s.sort()
	mut i := int(p * f64(s.len) + 0.999999) - 1
	if i < 0 {
		i = 0
	}
	if i >= s.len {
		i = s.len - 1
	}
	return s[i]
}

fn ft_ms(ns f64) string {
	v := ns / 1e6
	return '${v:.2f}'
}

fn ft_free_port() int {
	for p in 28700 .. 28900 {
		mut ok := true
		for q in p .. p + 2 {
			mut l := net.listen_tcp(.ip, '127.0.0.1:${q}') or {
				ok = false
				break
			}
			l.close() or {}
		}
		if ok {
			return p
		}
	}
	panic('no free port pair in 28700-28900')
}

fn ft_rss_kb(pid int) int {
	return os.execute('ps -o rss= -p ${pid}').output.trim_space().int()
}

// ── the daemon ──────────────────────────────────────────────────────────────

struct FtDaemon {
mut:
	root string
	port int
	pid  int
	hdid string
	cdid string
}

fn ft_did(seed string) string {
	return code.did_key_from_seed(hex.decode(seed) or { panic(err) }) or { panic(err) }
}

fn ft_up(dids []string) !FtDaemon {
	root := os.join_path(os.temp_dir(), 'cx_ftrows_${os.getpid()}')
	os.rmdir_all(root) or {}
	os.mkdir_all(root)!
	port := ft_free_port()
	os.setenv('CX_FT_HOST_SEED', ft_host_seed, true)
	cfg := '[fabric-service
  [bind addr="127.0.0.1:${port}"]
  [health addr="127.0.0.1:${port + 1}"]
  [identity did="${dids[0]}" seed-env="CX_FT_HOST_SEED"]
  [policy mode="mutual"]
  [limits pending-window=64 liveness-ms=600000]
  [fabrics [fabric name="main" store="file://${root}/store" tenant="t"]]
  [principals [principal did="${dids[1]}" [grant action="publish" scope="*"] [grant action="observe" scope="*"]]]]'
	os.write_file(os.join_path(root, 'fabric.service.cx'), cfg)!
	r := os.execute('${ft_cx()} fabric-serve --config ${root}/fabric.service.cx --allow-all >${root}/daemon.log 2>&1 & echo \$!')
	pid := r.output.trim_space().int()
	for _ in 0 .. 150 {
		h := os.execute('curl -s -o /dev/null -w "%{http_code}" --max-time 2 http://127.0.0.1:${port + 1}/ready')
		if h.output.trim_space() == '200' {
			return FtDaemon{
				root: root
				port: port
				pid:  pid
				hdid: dids[0]
				cdid: dids[1]
			}
		}
		time.sleep(100 * time.millisecond)
	}
	os.execute('kill -9 ${pid}')
	return error('fabric-serve did not come up: ${os.read_file(os.join_path(root, 'daemon.log')) or { '' }}')
}

fn (mut d FtDaemon) down() {
	if d.pid > 0 {
		os.execute('kill -9 ${d.pid} 2>/dev/null')
		d.pid = 0
	}
	if os.getenv('CX_FABRIC_TROWS_KEEP') == '' {
		os.rmdir_all(d.root) or {}
	}
}

// ── frames (xsp.md §2: 17 + P + L) ──────────────────────────────────────────

struct FtFrame {
	ftype   u8 // 1 request 2 event 3 reply 7 error 8 credit
	flags   u8
	stream  u64
	payload []u8
}

fn ft_frame(ftype u8, flags u8, stream u64, pl []u8) []u8 {
	mut buf := []u8{cap: 17 + pl.len}
	buf << u8(0x01)
	buf << ftype
	for i := 7; i >= 0; i-- {
		buf << u8(stream >> (u64(i) * 8))
	}
	buf << flags
	buf << u8(0)
	buf << u8(0)
	buf << u8(pl.len >> 24)
	buf << u8(pl.len >> 16)
	buf << u8(pl.len >> 8)
	buf << u8(pl.len)
	buf << pl
	return buf
}

fn ft_req(stream u64, text string) []u8 {
	return ft_frame(1, 0, stream, text.bytes())
}

// a credit frame (xsp.md §5.2: type 8, the payload the data-bin int n)
fn ft_credit(stream u64, n int) []u8 {
	d := n.str().bytes()
	mut pl := []u8{}
	pl << u8(0x11 + d.len)
	pl << [u8(0), 0, 0, 6, 0, 0, 1, 0, 3, 3, 0, 0, 0, 0x69, 0x6e, 0x74]
	pl << u8(d.len)
	pl << [u8(0), 0, 0]
	pl << d
	return ft_frame(8, 1, stream, pl)
}

struct FtConn {
mut:
	conn  &net.TcpConn = unsafe { nil }
	carry []u8
	at    int // the first unread byte of carry
	buf   []u8
}

fn (mut c FtConn) send(b []u8) {
	c.conn.write(b) or { panic('frame write: ${err}') }
}

// read one frame within `wait`, or none; bytes past it stay for the next call
// (read from carry at c.at: the bytes after a frame are not copied down frame
// by frame — a 64 KB read of 1 KB frames copied ~2 MB, and the subscribers'
// readers fell behind a daemon that sends faster, cx-platform-fabric#11).
// The frame's payload is the caller's own array.
fn (mut c FtConn) read(wait time.Duration) ?FtFrame {
	f := c.read_view(wait)?
	return FtFrame{
		ftype:   f.ftype
		flags:   f.flags
		stream:  f.stream
		payload: f.payload.clone()
	}
}

// read_view — read, the frame's payload a view of the connection's buffer,
// good until the next read on it: a reader that only stamps a receipt makes
// no allocation a frame (cx-platform-fabric#11). The client is built with the
// collector that stops every thread to collect (-gc e), and it has ~110
// threads: with a payload copy, a buffer copy and an environment read for
// every receipt, the 100-subscriber fan-out row (50,000 receipts) and the
// rate rows (200,000 receipts of 1 KB) ran the client's collector inside
// the measurement — each collection a pause every subscriber's reader sits
// out, which the NATS arm's Java client (a concurrent collector) never has.
fn (mut c FtConn) read_view(wait time.Duration) ?FtFrame {
	c.conn.set_read_timeout(wait)
	for {
		avail := c.carry.len - c.at
		if avail >= 17 {
			b := c.at
			plen := int(u16(c.carry[b + 11]) << 8 | u16(c.carry[b + 12]))
			if avail >= 17 + plen {
				mut l := u32(0)
				for i in b + 13 + plen .. b + 17 + plen {
					l = (l << 8) | u32(c.carry[i])
				}
				total := 17 + plen + int(l)
				if avail >= total {
					mut stream := u64(0)
					for i in b + 2 .. b + 10 {
						stream = (stream << 8) | u64(c.carry[i])
					}
					f := FtFrame{
						ftype:   c.carry[b + 1]
						flags:   c.carry[b + 10]
						stream:  stream
						payload: unsafe { (&u8(c.carry.data) + b + 17 + plen).vbytes(total - 17 - plen) }
					}
					c.at += total
					return f
				}
			}
		}
		if c.at > 0 {
			// a partial frame's octets move down; the buffer is kept
			if avail > 0 {
				unsafe { vmemmove(c.carry.data, &u8(c.carry.data) + c.at, avail) }
			}
			c.carry.trim(avail)
			c.at = 0
		}
		if c.buf.len == 0 {
			c.buf = []u8{len: 65536}
		}
		n := c.conn.read(mut c.buf) or { return none }
		if n <= 0 {
			return none
		}
		unsafe { c.carry.push_many(c.buf.data, n) }
	}
	return none
}

fn (mut c FtConn) request(stream u64, text string) FtFrame {
	c.send(ft_req(stream, text))
	for {
		f := c.read(10 * time.second) or { panic('no answer to ${text}') }
		if f.stream == stream && (f.ftype == 3 || f.ftype == 7) {
			return f
		}
	}
	panic('unreachable')
}

fn ft_run_cx(root string, name string, prog string) string {
	p := os.join_path(root, name)
	os.write_file(p, prog) or { panic(err) }
	// stdout alone is the answer: os.execute folds stderr into r.output, and a child's stderr (VGC_GCTRACE=1's
	// [gc N] lines, inherited) would land in the frame bytes (cx-platform-fabric#13); stderr goes to a side
	// file, read back only when the child fails.
	ep := '${p}.stderr'
	r := os.execute('${ft_cx()} --allow-read ${p} 2>${ep}')
	if r.exit_code != 0 {
		panic('cx ${name}: ${r.output} ${os.read_file(ep) or { '' }}')
	}
	return r.output.trim_space().trim("'")
}

// cx-platform-fabric#13: ft_run_cx's answer is the child's STDOUT alone. A child that writes to stderr
// (VGC_GCTRACE=1's [gc N] lines, inherited from the harness's environment) must not reach the frame bytes the
// harness base64-decodes and sends — with it there, M3 went out malformed and the daemon waited out its
// handshake budget (no M4 on connection 1000).
fn test_ft_run_cx_answers_stdout_alone() {
	root := os.join_path(os.temp_dir(), 'cx_ftrows_runcx_${os.getpid()}')
	os.mkdir_all(root) or { panic(err) }
	old := os.getenv('VGC_GCTRACE')
	os.setenv('VGC_GCTRACE', '1', true)
	defer {
		if old == '' {
			os.unsetenv('VGC_GCTRACE')
		} else {
			os.setenv('VGC_GCTRACE', old, true)
		}
		os.rmdir_all(root) or {}
	}
	// enough allocation for the child's collector to run (and, under VGC_GCTRACE=1, print [gc N] lines on stderr)
	prog := '[?let [= \$x [?to-array [?for [in \$i [\$range 1 300000]] [yield [?str "n{\$i}"]]]]] [?if [> [\$count \$x] 0] [then "AQID"] [else "none"]]]\n'
	assert ft_run_cx(root, 'noise.cx', prog) == 'AQID'
}

// attach one XSP session as the client principal (xsp-auth hello / prove)
fn ft_attach(d FtDaemon, n int) &FtConn {
	endpoint := 'tcp://127.0.0.1:${d.port}'
	nn := n + 1
	nonce := '${nn:064x}'
	hello := '[\$xsp-auth:hello {did: "${d.cdid}", nonce: [\$bytes:from-hex "${nonce}"], eph: [\$bytes:from-hex "${ft_eph_pub_hex}"], endpoint: "${endpoint}", offer-profiles: "xap", offer-features: "credit publish-batch resume rotate"}]'
	mut c := &FtConn{
		conn: net.dial_tcp('127.0.0.1:${d.port}') or { panic('dial: ${err}') }
	}
	c.conn.set_write_timeout(30 * time.second)
	m1 := ft_run_cx(d.root, 'm1-${n}.cx', ft_prelude + '[?let [= \$m1 ${hello}]\n[\$bytes:to-base64 [\$xsp:encode [frame type=request stream=0 [payload \$m1]]]]]\n')
	c.send(base64.decode(m1))
	m2 := c.read(10 * time.second) or { panic('no M2 on connection ${n}') }
	m2p := os.join_path(d.root, 'm2-${n}.b64')
	os.write_file(m2p, base64.encode(ft_frame(m2.ftype, m2.flags, m2.stream, m2.payload))) or { panic(err) }
	m3 := ft_run_cx(d.root, 'm3-${n}.cx', ft_prelude + '[?let\n  [= \$m1 ${hello}]\n' +
		'  [= \$d2 [\$xsp:decode [\$bytes:from-base64 [\$str:trim [\$io:read-file "${m2p}"]]]]]\n' +
		'  [= \$m3 [\$xsp-auth:prove \$m1 \$d2/payload {eph-priv: [\$bytes:from-hex "${ft_eph_priv_hex}"], key: [\$bytes:from-hex "${ft_client_seed}"], attach: [attach [tenant "t"] [session mirror]]}]]\n' +
		'  [\$bytes:to-base64 [\$xsp:encode [frame type=request stream=0 [payload \$m3]]]]]\n')
	c.send(base64.decode(m3))
	m4 := c.read(10 * time.second) or { panic('no M4 on connection ${n}') }
	if m4.ftype != 3 {
		panic('attach ${n} refused: ${m4.payload.bytestr()}')
	}
	return c
}

// subscribe on the bench stream; answers the subscription id
fn ft_subscribe(mut c FtConn, window int) u64 {
	w := if window > 0 { ' window=${window}' } else { '' }
	r := c.request(9, '[subscribe channel="bench/s"${w} [pattern "m"]]')
	body := r.payload.bytestr()
	if os.getenv('CX_FABRIC_TROWS_DEBUG') == '1' {
		eprintln('ft-debug subscribe: ${r.ftype} ${body}')
	}
	if r.ftype != 3 {
		panic('subscribe refused: ${body}')
	}
	i := body.index('id=') or { panic('no sub id: ${body}') }
	mut id := u64(0)
	for k := i + 3; k < body.len && body[k].is_digit(); k++ {
		id = id * 10 + u64(body[k] - `0`)
	}
	return id
}

// the event number a pushed [channel-value … [m i=N …]] carries (-1 none)
fn ft_event_i(pl []u8) int {
	// read from the payload's octets: no string is made of a 1 KB payload for its first few octets
	mut k := -1
	for x := 0; x + 2 < pl.len; x++ {
		if pl[x] == ` ` && pl[x + 1] == `i` && pl[x + 2] == `=` {
			k = x
			break
		}
	}
	if k < 0 {
		return -1
	}
	mut v := 0
	mut j := k + 3
	if j < pl.len && (pl[j] == `"` || pl[j] == `'`) {
		j++
	}
	for ; j < pl.len && pl[j].is_digit(); j++ {
		v = v * 10 + int(pl[j] - `0`)
	}
	return v
}

// ── receivers ───────────────────────────────────────────────────────────────

// ft_pad — a subscriber's counters stand this many i64 apart (128 octets), so no two readers write one cache line
const ft_pad = 16

struct FtRecv {
mut:
	at    [][]i64 // [subscriber][event] receipt time (0 none); row s is written by subscriber s's reader alone
	count []i64 // receipts per event across subscribers (atomic adds)
	dup   i64 // (atomic adds)
	gots  []i64 // receipts per subscriber, at s * ft_pad (written by its reader, read with ft_got)
	lasts []i64 // the last event each subscriber received, at s * ft_pad
}

fn ft_new_recv(subs int, events int) &FtRecv {
	return &FtRecv{
		at:    [][]i64{len: subs, init: []i64{len: events}}
		count: []i64{len: events}
		gots:  []i64{len: (subs + 1) * ft_pad}
		lasts: []i64{len: (subs + 1) * ft_pad, init: -1}
	}
}

fn (r &FtRecv) got(s int) int {
	return int(stdatomic.load_i64(&r.gots[s * ft_pad]))
}

fn (r &FtRecv) last(s int) int {
	return int(stdatomic.load_i64(&r.lasts[s * ft_pad]))
}

fn (r &FtRecv) doubled() int {
	return int(stdatomic.load_i64(&r.dup))
}

// one subscriber's reader: every pushed event stamped, until `events` or the deadline
fn ft_reader(mut c FtConn, mut r FtRecv, s int, events int, deadline_ms int, credit_ms int, sub_id u64) {
	end := ft_now() + i64(deadline_ms) * 1_000_000
	mut next_credit := ft_now()
	mut got := i64(0)
	debug := os.getenv('CX_FABRIC_TROWS_DEBUG') == '1' && s == 0
	for ft_now() < end {
		if credit_ms > 0 && ft_now() >= next_credit {
			c.send(ft_credit(sub_id, 1))
			next_credit = ft_now() + i64(credit_ms) * 1_000_000
		}
		wait := if credit_ms > 0 { time.Duration(credit_ms) * time.millisecond } else { 500 * time.millisecond }
		f := c.read_view(wait) or { continue }
		if debug {
			eprintln('ft-debug reader ${s}: type ${f.ftype} flags ${f.flags} stream ${f.stream} ${f.payload.bytestr()}')
		}
		if f.ftype != 2 {
			continue
		}
		t := ft_now()
		i := ft_event_i(f.payload)
		if i < 0 || i >= events {
			continue
		}
		if r.at[s][i] != 0 {
			stdatomic.add_i64(&r.dup, 1)
		} else {
			r.at[s][i] = t
			stdatomic.add_i64(&r.count[i], 1)
			got++
			stdatomic.store_i64(&r.gots[s * ft_pad], got)
		}
		stdatomic.store_i64(&r.lasts[s * ft_pad], i64(i))
		done := got >= events
		if done && credit_ms == 0 {
			return
		}
	}
}

fn ft_payload(i int, size int) string {
	pad := if size > 0 { ' p="${'x'.repeat(size)}"' } else { '' }
	return '[emit channel="bench/s" [value [m i="${i}"${pad}]]]'
}

// ── rows (cx arm) ───────────────────────────────────────────────────────────

fn ft_fanout_row(d FtDaemon, mut subs []&FtConn, mut pubc FtConn, s int, measured int, pass int) {
	// CX_FABRIC_TROWS_WARM=W (0 unless set): W events sent the same way before the measured ones and left out
	// of the percentiles (every one of them still counted for lost / doubled) — the row's S reader threads
	// start with the row, and 10 to 30 ms into it the box moves them to other cores once (box-p, cpu numbers
	// at each receipt: cx-platform-fabric#11); the NATS arm's client takes the same W
	warm := ft_int_env('CX_FABRIC_TROWS_WARM', 0)
	events := warm + measured
	mut ids := []u64{}
	for k in 0 .. s {
		ids << ft_subscribe(mut subs[k], 0)
	}
	mut r := ft_new_recv(s, events)
	mut ths := []thread{}
	for k in 0 .. s {
		ths << spawn ft_reader(mut subs[k], mut r, k, events, 120000, 0, 0)
	}
	mut sent := []i64{len: events}
	for i in 0 .. events {
		sent[i] = ft_now()
		pubc.send(ft_req(u64(100 + i), ft_payload(i, 0)))
		for {
			n := int(stdatomic.load_i64(&r.count[i]))
			if n >= s || ft_now() - sent[i] > 5_000_000_000 {
				break
			}
			// no sleep between two looks: the NATS arm's client waits the same way (FabricTrowsNats.java:
			// Thread.onSpinWait) — a publisher that sleeps leaves every thread of the row parked between events
		}
	}
	ths.wait()
	for k in 0 .. s {
		subs[k].request(8, '[unsubscribe sub=${ids[k]}]')
	}
	ft_drain_replies(mut pubc)
	mut lat := []f64{}
	mut lost := 0
	for i in 0 .. events {
		mut last := i64(0)
		for k in 0 .. s {
			if r.at[k][i] == 0 {
				lost++
			} else if r.at[k][i] > last {
				last = r.at[k][i]
			}
		}
		if last > 0 && i >= warm {
			lat << f64(last - sent[i])
		}
	}
	ft_row('[run part=fanout arm=cx pass=${pass} subscribers=${s} events=${measured} warm=${warm} fanout-p50-ms=${ft_ms(ft_pct(lat,
		0.5))} fanout-p99-ms=${ft_ms(ft_pct(lat, 0.99))} fanout-max-ms=${ft_ms(ft_pct(lat, 1.0))} fanout-p90-ms=${ft_ms(ft_pct(lat, 0.9))} fanout-p95-ms=${ft_ms(ft_pct(lat, 0.95))} lost=${lost} doubled=${r.doubled()} daemon-rss-mb=${ft_rss_kb(d.pid) / 1024} result=${if
		lost == 0 && r.doubled() == 0 { 'pass' } else { 'fail' }}]')
}

// read every reply already sent back on the publishing connection
fn ft_drain_replies(mut c FtConn) {
	for {
		c.read_view(200 * time.millisecond) or { return }
	}
}

// ft_emit_into appends the request frame of ft_payload(i, size) on stream `stream` to `out` — the octets
// ft_req(stream, ft_payload(i, size)) makes — with no allocation of its own (`pad` is ft_pad_octets(size))
fn ft_emit_into(mut out []u8, stream u64, i int, pad []u8) {
	head := '[emit channel="bench/s" [value [m i="'
	mut digits := [20]u8{}
	mut nd := 0
	mut v := i
	for {
		digits[nd] = u8(`0` + v % 10)
		nd++
		v /= 10
		if v == 0 {
			break
		}
	}
	plen := head.len + nd + 1 + pad.len + 3
	out << u8(0x01)
	out << u8(1)
	for k := 7; k >= 0; k-- {
		out << u8(stream >> (u64(k) * 8))
	}
	out << u8(0)
	out << u8(0)
	out << u8(0)
	out << u8(plen >> 24)
	out << u8(plen >> 16)
	out << u8(plen >> 8)
	out << u8(plen)
	unsafe { out.push_many(head.str, head.len) }
	for k := nd - 1; k >= 0; k-- {
		out << digits[k]
	}
	out << `"`
	if pad.len > 0 {
		unsafe { out.push_many(pad.data, pad.len) }
	}
	out << `]`
	out << `]`
	out << `]`
}

// the ` p="xxx…"` attribute of ft_payload at `size` (nothing at 0)
fn ft_pad_octets(size int) []u8 {
	return if size > 0 { ' p="${'x'.repeat(size)}"'.bytes() } else { []u8{} }
}

// a publisher's burst: n events from `from`, written in chunks of ~64 KB. The frames are built in one buffer the
// sender keeps (ft_emit_into) — a string and four arrays an event ran the client's collector, which stops every
// subscriber's reader, inside the rate rows (cx-platform-fabric#11, read_view)
fn ft_sender(mut c FtConn, from int, n int, size int, mut first []i64, slot int) {
	pad := ft_pad_octets(size)
	mut chunk := []u8{cap: 65536 + 2 * (size + 128)}
	first[slot] = ft_now()
	for i in from .. from + n {
		ft_emit_into(mut chunk, u64(1000 + i), i, pad)
		if chunk.len > 65536 {
			c.send(chunk)
			chunk.clear()
		}
	}
	if chunk.len > 0 {
		c.send(chunk)
	}
}

fn ft_reply_reader(mut c FtConn, n int, mut errs []int, slot int) {
	mut got := 0
	for got < n {
		f := c.read_view(30 * time.second) or { break }
		if f.ftype == 3 || f.ftype == 7 {
			got++
			if f.ftype == 7 {
				errs[slot]++
			}
		}
	}
}

fn ft_rate_row(d FtDaemon, mut subs []&FtConn, mut pubs []&FtConn, npubs int, events int, size int, pass int) {
	s := subs.len
	mut ids := []u64{}
	for k in 0 .. s {
		ids << ft_subscribe(mut subs[k], 0)
	}
	mut r := ft_new_recv(s, events)
	mut ths := []thread{}
	for k in 0 .. s {
		ths << spawn ft_reader(mut subs[k], mut r, k, events, 120000, 0, 0)
	}
	mut first := []i64{len: npubs}
	mut errs := []int{len: npubs}
	per := events / npubs
	mut peak := 0
	mut ps := []thread{}
	mut rs := []thread{}
	for p in 0 .. npubs {
		rs << spawn ft_reply_reader(mut pubs[p], per, mut errs, p)
		ps << spawn ft_sender(mut pubs[p], p * per, per, size, mut first, p)
	}
	ps.wait()
	for {
		m := ft_rss_kb(d.pid)
		if m > peak {
			peak = m
		}
		mut done := true
		for k in 0 .. s {
			if r.got(k) < events {
				done = false
			}
		}
		if done {
			break
		}
		time.sleep(50 * time.millisecond)
		if ft_now() - first[0] > 120_000_000_000 {
			break
		}
	}
	ths.wait()
	rs.wait()
	for k in 0 .. s {
		subs[k].request(8, '[unsubscribe sub=${ids[k]}]')
	}
	mut t0 := first[0]
	for f in first {
		if f < t0 {
			t0 = f
		}
	}
	mut tend := i64(0)
	mut lost := 0
	for k in 0 .. s {
		for i in 0 .. events {
			if r.at[k][i] == 0 {
				lost++
			} else if r.at[k][i] > tend {
				tend = r.at[k][i]
			}
		}
	}
	secs := f64(tend - t0) / 1e9
	eps := f64(events) / secs
	dps := f64(events * s) / secs
	mut nerr := 0
	for e in errs {
		nerr += e
	}
	ft_row('[run part=rate arm=cx pass=${pass} publishers=${npubs} subscribers=${s} events=${events} payload-bytes=${size} events-per-s=${eps:.0f} deliveries-per-s=${dps:.0f} errors=${nerr} lost=${lost} doubled=${r.doubled()} daemon-peak-rss-mb=${peak / 1024} result=${if
		lost == 0 && r.doubled() == 0 && nerr == 0 { 'pass' } else { 'fail' }}]')
}

// the burst with (slow=true) and without the slow subscriber: the publisher's burst time; the fast subscriber
// takes every event; the slow one (window=1, a credit every 10 ms) what it holds last
fn ft_latest_row(d FtDaemon, mut fast FtConn, mut slow FtConn, mut pubc FtConn, events int, with_slow bool, pass int) {
	fid := ft_subscribe(mut fast, 0)
	sid := if with_slow { ft_subscribe(mut slow, 1) } else { u64(0) }
	mut r := ft_new_recv(2, events)
	mut ths := []thread{}
	ths << spawn ft_reader(mut fast, mut r, 0, events, 60000, 0, 0)
	if with_slow {
		ths << spawn ft_reader(mut slow, mut r, 1, events, 3000, 10, sid)
	}
	mut errs := []int{len: 1}
	mut first := []i64{len: 1}
	rr := spawn ft_reply_reader(mut pubc, events, mut errs, 0)
	t0 := ft_now()
	ft_sender(mut pubc, 0, events, 0, mut first, 0)
	rr.wait()
	burst := ft_now() - t0
	ths.wait()
	fast.request(8, '[unsubscribe sub=${fid}]')
	if with_slow {
		slow.request(8, '[unsubscribe sub=${sid}]')
	}
	slow_last := if with_slow { r.last(1) } else { -1 }
	slow_got := if with_slow { r.got(1) } else { 0 }
	latest := !with_slow || slow_last == events - 1
	ft_row('[run part=latest arm=cx pass=${pass} events=${events} slow-subscriber=${with_slow} burst-ms=${ft_ms(f64(burst))} fast-received=${r.got(0)} slow-received=${slow_got} slow-last=${slow_last} slow-holds-latest=${latest} errors=${errs[0]} result=${if
		r.got(0) == events && latest && errs[0] == 0 { 'pass' } else { 'fail' }}]')
}

fn ft_cx_rows(passes int, want []string) {
	dids := [ft_did(ft_host_seed), ft_did(ft_client_seed)]
	for pass in 1 .. passes + 1 {
		mut d := ft_up(dids) or { panic(err) }
		idle := ft_rss_kb(d.pid)
		mut pubs := []&FtConn{}
		for p in 0 .. 10 {
			pubs << ft_attach(d, 1000 + p)
		}
		mut subs := []&FtConn{}
		for k in 0 .. 100 {
			subs << ft_attach(d, k)
		}
		if 'memory' in want {
			mut ids := []u64{}
			for k in 0 .. 100 {
				ids << ft_subscribe(mut subs[k], 0)
			}
			time.sleep(500 * time.millisecond)
			ft_row('[run part=memory arm=cx pass=${pass} idle-rss-mb=${idle / 1024} subscribers=100 daemon-rss-mb=${ft_rss_kb(d.pid) / 1024}]')
			for k in 0 .. 100 {
				subs[k].request(8, '[unsubscribe sub=${ids[k]}]')
			}
		}
		if 'fanout' in want {
			for s in [1, 10, 100] {
				mut part := subs[..s].clone()
				ft_fanout_row(d, mut part, mut pubs[0], s, ft_int_env('CX_FABRIC_TROWS_E', 500), pass)
			}
		}
		if 'rate' in want {
			n := ft_int_env('CX_FABRIC_TROWS_N', 20000)
			for np in [1, 10] {
				mut part := subs[..10].clone()
				mut pp := pubs[..np].clone()
				ft_rate_row(d, mut part, mut pp, np, n, 1024, pass)
			}
		}
		if 'latest' in want {
			for ws in [false, true] {
				ft_latest_row(d, mut subs[0], mut subs[1], mut pubs[0], 10000, ws, pass)
			}
		}
		d.down()
	}
}

// ── the NATS arm ────────────────────────────────────────────────────────────

fn nt_docker() string {
	return os.getenv('CX_FABRIC_TROWS_DOCKER')
}

// the NATS arm on the host (CX_FABRIC_TROWS_NATS_SERVER names a nats-server binary, CX_FABRIC_TROWS_NATS_JAVA_HOME a
// JDK): on a box where containers run inside a VM (macOS), the daemon and the cx clients run on the host, so the NATS
// server and its clients run there too — one fresh server per pass on loopback, the monitoring port 8222
fn ft_nats_host_rows(passes int, want []string, server string) {
	jh := os.getenv('CX_FABRIC_TROWS_NATS_JAVA_HOME')
	javac := if jh != '' { os.join_path(jh, 'bin', 'javac') } else { 'javac' }
	java := if jh != '' { os.join_path(jh, 'bin', 'java') } else { 'java' }
	src := os.join_path(os.dir(@FILE), 'fabric_trows_nats', 'FabricTrowsNats.java')
	cls := os.join_path(os.vtmp_dir(), 'cx-ftrows-nats-${os.getpid()}')
	os.mkdir_all(cls) or { panic(err) }
	cr := os.execute('${javac} -d ${cls} ${src}')
	if cr.exit_code != 0 {
		panic('javac: ${cr.output}')
	}
	port := ft_int_env('CX_FABRIC_TROWS_NATS_PORT', 14222)
	for pass in 1 .. passes + 1 {
		mut p := os.new_process(server)
		p.set_args(['-a', '127.0.0.1', '-p', '${port}', '-m', '8222'])
		p.set_redirect_stdio()
		p.run()
		time.sleep(1 * time.second)
		r := os.execute('${java} -cp ${cls} FabricTrowsNats 127.0.0.1:${port} ${want.join(',')} ${pass} ${ft_int_env('CX_FABRIC_TROWS_E',
			500)} ${ft_int_env('CX_FABRIC_TROWS_N', 20000)}')
		for l in r.output.split_into_lines() {
			if l.starts_with('[run ') {
				ft_row(l)
			}
		}
		if r.exit_code != 0 {
			eprintln(r.output)
		}
		p.signal_term()
		p.wait()
		p.close()
	}
}

fn ft_nats_rows(passes int, want []string) {
	server := os.getenv('CX_FABRIC_TROWS_NATS_SERVER')
	if server != '' {
		ft_nats_host_rows(passes, want, server)
		return
	}
	dk := nt_docker()
	if dk == '' {
		panic('CX_FABRIC_TROWS_DOCKER names the docker client')
	}
	image := if os.getenv('CX_FABRIC_TROWS_NATS_IMAGE') != '' { os.getenv('CX_FABRIC_TROWS_NATS_IMAGE') } else { 'nats:2.12' }
	jdk := if os.getenv('CX_FABRIC_TROWS_NATS_JDK') != '' { os.getenv('CX_FABRIC_TROWS_NATS_JDK') } else { 'eclipse-temurin:21-jdk' }
	src := os.join_path(os.dir(@FILE), 'fabric_trows_nats')
	net_name := 'cx-ftrows-${os.getpid()}'
	for pass in 1 .. passes + 1 {
		os.execute('${dk} network create ${net_name}')
		os.execute('${dk} run -d --name ${net_name}-n --network ${net_name} ${image} -m 8222')
		time.sleep(1 * time.second)
		parts := want.join(',')
		r := os.execute('${dk} run --rm --name ${net_name}-c --network ${net_name} -e CX_FABRIC_TROWS_WARM=${ft_int_env('CX_FABRIC_TROWS_WARM', 0)} -v ${src}:/src:ro ${jdk} sh -c "cd /tmp && javac -d . /src/FabricTrowsNats.java && timeout 900 java -cp . FabricTrowsNats ${net_name}-n:4222 ${parts} ${pass} ${ft_int_env('CX_FABRIC_TROWS_E',
			500)} ${ft_int_env('CX_FABRIC_TROWS_N', 20000)}"')
		for l in r.output.split_into_lines() {
			if l.starts_with('[run ') {
				ft_row(l)
			}
		}
		if r.exit_code != 0 {
			eprintln(r.output)
		}
		os.execute('${dk} rm -f ${net_name}-n')
		os.execute('${dk} network rm ${net_name}')
	}
}

// cx-platform-fabric#11: the burst sender's frame (ft_emit_into) is ft_req(stream, ft_payload(i, size)) octet for octet
fn test_ft_emit_into_is_the_request_frame() {
	for size in [0, 1, 1024] {
		pad := ft_pad_octets(size)
		mut out := []u8{}
		mut want := []u8{}
		for i in [0, 7, 10, 999, 19999, 1234567] {
			ft_emit_into(mut out, u64(1000 + i), i, pad)
			want << ft_req(u64(1000 + i), ft_payload(i, size))
		}
		assert out == want
	}
}

fn test_fabric_trows() {
	if !ft_on() {
		println('fabric_trows_test: skipped (CX_FABRIC_TROWS=1 runs the transient plane rows, cx-platform-fabric#11)')
		return
	}
	passes := ft_int_env('CX_FABRIC_TROWS_PASSES', 1)
	pe := os.getenv('CX_FABRIC_TROWS_PARTS')
	want := if pe != '' { pe.split(',') } else { ['memory', 'fanout', 'rate', 'latest'] }
	if os.getenv('CX_FABRIC_TROWS_ARM') == 'nats' {
		ft_nats_rows(passes, want)
	} else {
		ft_cx_rows(passes, want)
	}
}
