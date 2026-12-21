module store

import code { caps_set_all, did_key_from_seed, is_err_value, net_handle_id, net_mut_handle, render_canonical, ring2_registry_seal }
import cx
import cxnet
import net
import net.http
import os
import sync
import testenv
import time

// cx-platform-store#139 (DESIGN-139 cause 1): a cx-store+xsp:// client that idles between
// the daemon's liveness window and its own reuse-probe threshold (2,000 ms) sent its next
// request on a connection the daemon's sweeper had already closed, and answered
// CXER1101 'docs-put on cx-store+xsp://…' with no reconnect. Under the release gate's suite
// load the umbrella's slow clients (a 4,000-document build off the wire) idled past the
// test daemon's 300 ms window this way (trains 343, 410, 412). The idle here is V's
// time.sleep in-process: cx's ?sleep runs on logical time.

fn testsuite_begin() {
	store_ring2_register()
	journal_ring2_register()
	audit_ring2_register()
	store_ft_ring2_register()
	live_ring2_register()
	store_ring2_register_env_main()
	live_ring2_register_env_main()
	ring2_registry_seal()
}

// iw139_free_ports is two distinct free loopback ports: both listeners are held open together, so
// the pair never repeats a port; another process can still take one before store-serve binds it,
// which is why iw139_boot_ports retries a boot that reads ADDR_IN_USE
// iw139_boot_tries bounds iw139_boot_ports' boots (each on a fresh pair after an ADDR_IN_USE)
const iw139_boot_tries = 5

fn iw139_free_ports() (int, int) {
	mut a := net.listen_tcp(.ip, '127.0.0.1:0') or { return 0, 0 }
	mut b := net.listen_tcp(.ip, '127.0.0.1:0') or {
		a.close() or {}
		return 0, 0
	}
	pa := int(a.addr() or { return 0, 0 }.port() or { return 0, 0 })
	pb := int(b.addr() or { return 0, 0 }.port() or { return 0, 0 })
	a.close() or {}
	b.close() or {}
	return pa, pb
}

// iw139_put_after_idle opens a fresh cx-store+xsp:// handle, idles `idle_ms` with nothing on
// the wire, then puts 10 documents: '' when the put answered 10 keys, else what it answered
fn iw139_put_after_idle(xport int, cdid string, idle_ms int, row string) string {
	r, _ := iw139_put_after_idle_lv(xport, cdid, idle_ms, row)
	return r
}

// iw139_put_after_idle_lv is iw139_put_after_idle and the liveness window the session read at
// its open (0: none read — no heartbeat; -1: the open failed)
fn iw139_put_after_idle_lv(xport int, cdid string, idle_ms int, row string) (string, i64) {
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_IW139_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [
		cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/main'),
		idopts,
	]) or { return 'open: ${err}', -1 }
	if is_err_value(hx) {
		return 'open: ${render_canonical(hx)}', -1
	}
	mut lv := i64(0)
	ms, _, ok := store_get_open(hx)
	if ok && ms.remote != unsafe { nil } && ms.remote.xsp != unsafe { nil } {
		lv = ms.remote.xsp.liveness_ms
	}
	time.sleep(idle_ms * time.millisecond)
	mut docs := []cx.Node{}
	for i in 0 .. 10 {
		docs << (cx.parse('[doc id=${row}-${i} [n ${i}] [title \'idle ${idle_ms} ms\']]') or {
			return 'parse', lv
		}).elements[0]
	}
	got := store_stdlib_builtin_inner('store-put-docs', [hx, store_seq(docs)]) or {
		return 'put-docs: ${err}', lv
	}
	if is_err_value(got) {
		return render_canonical(got), lv
	}
	if store_seq_items(got).len != 10 {
		return 'put-docs answered ${render_canonical(got)}', lv
	}
	store_stdlib_builtin_inner('store-close', [hx]) or {}
	return '', lv
}

// iw139_boot starts a store daemon with a 300 ms liveness window: (xsp port, did, tmp dir, process)
fn iw139_boot() (int, string, string, &os.Process) {
	return iw139_boot_window(300)
}

fn iw139_boot_window(window_ms int) (int, string, string, &os.Process) {
	xport, cdid, tmp, proc, _ := iw139_boot_ports(window_ms, 0, 0)
	return xport, cdid, tmp, proc
}

// iw139_boot_ports boots the daemon, first on (first_cport, first_xport) when both are non-zero,
// else on a fresh pair; a boot whose daemon could not bind (daemon.log reads ADDR_IN_USE: a port
// taken between iw139_free_ports and store-serve's bind, as on a loaded box) is killed and booted
// again on a fresh pair, up to iw139_boot_tries tries: (xsp port, did, tmp dir, process, tries)
fn iw139_boot_ports(window_ms int, first_cport int, first_xport int) (int, string, string, &os.Process, int) {
	cxbin := testenv.cx_bin()
	tmp := os.join_path(os.temp_dir(), 'cx-iw139-${os.getpid()}-${window_ms}')
	sseed := []u8{len: 32, init: 0x66}
	sdid := did_key_from_seed(sseed) or { panic('sdid: ${err}') }
	os.setenv('CX_IW139_SEED', sseed.hex(), true)
	cseed := []u8{len: 32, init: 0x65}
	cdid := did_key_from_seed(cseed) or { panic('cdid: ${err}') }
	os.setenv('CX_IW139_CSEED', cseed.hex(), true)
	mut last_log := ''
	for attempt in 1 .. iw139_boot_tries + 1 {
		mut cport, mut xport := iw139_free_ports()
		if attempt == 1 && first_cport != 0 && first_xport != 0 {
			cport, xport = first_cport, first_xport
		}
		assert cport != 0 && xport != 0
		os.rmdir_all(tmp) or {}
		os.mkdir_all(tmp) or { panic('mkdir: ${err}') }
		cfg := '[cxstore-service
  [bind addr="127.0.0.1:${cport}"]
  [stores [store name="main" url="file://${tmp}/store"] [store name="h0" url="file://${tmp}/h0"] [store name="h1" url="file://${tmp}/h1"] [store name="h2" url="file://${tmp}/h2"]]
  [xsp enabled=true addr="127.0.0.1:${xport}"
    [identity did="${sdid}" seed-env="CX_IW139_SEED"]
    [policy mode=floor floor="guest"]
    [limits liveness-ms=${window_ms}]]]'
		cfg_path := os.join_path(tmp, 'svc.cx')
		os.write_file(cfg_path, cfg) or { panic('cfg: ${err}') }
		log_path := os.join_path(tmp, 'daemon.log')
		mut proc := os.new_process('/bin/sh')
		proc.set_args(['-c',
			'exec "${cxbin}" store-serve --config "${cfg_path}" --exit-on-stdin-eof --allow-read --allow-write --allow-net=127.0.0.1:${cport} --allow-net=127.0.0.1:${xport} --allow-env >"${log_path}" 2>&1'])
		proc.set_redirect_stdio()
		proc.run()
		mut up := false
		mut in_use := false
		for _ in 0 .. 150 {
			time.sleep(100 * time.millisecond)
			if (os.read_file(log_path) or { '' }).contains('ADDR_IN_USE') {
				in_use = true
				break
			}
			r0 := http.get('http://127.0.0.1:${cport}/cx-store/v1/ready') or { continue }
			if r0.status_code == 200 && r0.body.contains('[accepting true]') {
				up = true
				break
			}
		}
		last_log = os.read_file(log_path) or { '' }
		if up {
			caps_set_all()
			return xport, cdid, tmp, proc, attempt
		}
		proc.signal_kill()
		proc.wait()
		proc.close()
		if !in_use {
			break
		}
		eprintln('idle window 139: boot ${attempt} could not bind 127.0.0.1:${cport} / ${xport} (ADDR_IN_USE) — booting again on a fresh pair')
	}
	assert false, 'the store daemon never came up: ${last_log}'
	panic('unreachable')
}

fn test_a_client_idle_inside_the_liveness_window_gap_still_puts() {
	if !os.exists(testenv.cx_bin()) {
		eprintln('idle window 139: SKIP — no cx binary')
		return
	}
	xport, cdid, tmp, mut proc := iw139_boot()
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	// 100 ms: inside the window (green today); 160 ms: past window/2, the S2 probe row;
	// 800 / 1500 ms: past the window and its 250 ms sweep, under the old 2,000 ms probe
	// threshold (red before S2); 2500 ms: the probe path (green today)
	mut reds := []string{}
	for idle in [100, 160, 800, 1500, 2500] {
		r := iw139_put_after_idle(xport, cdid, idle, 'r${idle}')
		if r != '' {
			reds << 'idle ${idle} ms: ${r}'
		}
	}
	log := os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }
	assert reds.len == 0, '${reds.len} of 5 idle rows red:\n${reds.join('\n')}\n| daemon: ${log}'
}

// S2b: the session itself survives the idle — the client's heartbeat is a frame inside every
// window, so the daemon sweeps nothing and the put needs no redial (a redial's handshake waits on
// the daemon's lock behind other clients' puts: 'xsp attach: no M4' at load 12 on 8 cores,
// box-d3 23:33 ET 12-03)
fn test_an_idle_session_is_kept_inside_the_window_not_redialed() {
	if !os.exists(testenv.cx_bin()) {
		eprintln('idle window 139: SKIP — no cx binary')
		return
	}
	xport, cdid, tmp, mut proc := iw139_boot()
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	r := iw139_put_after_idle(xport, cdid, 1500, 'k1500')
	log := os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }
	assert r == '', 'idle 1500 ms: ${r} | daemon: ${log}'
	missed := log.count('missed the liveness window')
	assert missed == 0, 'the daemon swept ${missed} connection(s) of a client idle 1500 ms inside a 300 ms window (want 0: the client heartbeats) | daemon: ${log}'
}

// S2c (design-store139a 00:37 ET 12-04): the client read the daemon's [session] answer for two idle
// ticks (2 s) only. The daemon answers it under srv.mu, so behind another client's long turn the
// reply came late, liveness_ms stayed 0, the heartbeat never started (it needs liveness_ms > 0) and
// the 2,000 ms probe gap was back exactly under load; the late reply was then skipped by stream.
// iw139_stub_peer is that daemon, deterministic: it reads the client's [session] request, waits
// `delay_ms`, then answers it on its stream (or hangs up instead).
fn iw139_stub_peer(mut l net.TcpListener, stream i64, delay_ms int, hang_up bool) {
	mut c := l.accept() or { return }
	c.set_read_timeout(10 * time.second)
	mut buf := []u8{len: 4096}
	c.read(mut buf) or {}
	time.sleep(delay_ms * time.millisecond)
	if !hang_up {
		b := sx_frame_text('reply', stream,
			'[store-session profiles="store" features="" liveness-ms=300 pending-window=8]', false) or {
			return
		}
		c.write(b) or {}
		time.sleep(500 * time.millisecond)
	}
	c.close() or {}
}

// iw139_stub_session is a client session attached (as far as it knows) to the stub at `port`,
// its handle on the post-M4 idle tick
fn iw139_stub_session(port int) &XspClientSession {
	caps_set_all()
	conn := cxnet.net_dial_impl('net-dial-tcp', [cx.mk_string('tcp://127.0.0.1:${port}'),
		cx.mk_map([cx.mk_entry('read-deadline', cx.mk_int(i64(xsp_idle_tick_ms)))])])
	assert !is_err_value(conn), 'stub dial: ${render_canonical(conn)}'
	net_id := net_handle_id(conn) or { panic('stub dial: no handle id') }
	mut h := net_mut_handle(conn) or { panic('stub dial: no handle') }
	h.read_deadline_ms = xsp_idle_tick_ms
	return &XspClientSession{
		mu:        sync.new_mutex()
		host:      '127.0.0.1'
		port:      port
		connected: true
		net_id:    net_id
		handle:    h
	}
}

fn test_a_late_session_limits_reply_is_read_not_dropped() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	mut s := iw139_stub_session(port)
	th := spawn iw139_stub_peer(mut l, s.next_stream + 1, 3000, false)
	xcl_read_session_limits_locked(mut s)
	th.wait()
	l.close() or {}
	got := s.liveness_ms
	connected := s.connected
	xcl_teardown_locked(mut s)
	assert connected, 'the session was torn down by a [session] reply that came 3 s late'
	assert got == 300, 'liveness_ms ${got} after a [session] reply 3 s late (want 300: the reply is waited for, not dropped — behind a daemon turn of >= 2 s the heartbeat never started)'
}

// the same, end to end: holder clients keep the daemon's lock busy with put-docs turns while a
// client opens, idles 800 ms (past the 300 ms window) and puts 10 documents — want [put 10] and
// none of its connection's frames swept. Each holder has its own store (h0, h1, h2: a handle on the
// same URL shares one session), opened before the load.
fn iw139_holder(xport int, cdid string, k int, n int, started &int, stop &int, turns &int) {
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_IW139_CSEED')),
	])
	hx := store_stdlib_builtin_inner('store-open-opts', [
		cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/h${k}'),
		idopts,
	]) or { return }
	if is_err_value(hx) {
		eprintln('idle window 139: holder ${k} open answered ${render_canonical(hx)}')
		return
	}
	mut docs := []cx.Node{cap: n}
	for i in 0 .. n {
		docs << (cx.parse('[doc id=h${k}-${i} [n ${i}] [title \'holder ${k}\']]') or { return }).elements[0]
	}
	batch := store_seq(docs)
	unsafe {
		*started = 1
		for *stop == 0 {
			t0 := time.now()
			got := store_stdlib_builtin_inner('store-put-docs', [hx, batch]) or {
				cx.mk_string('none')
			}
			if is_err_value(got) {
				eprintln('idle window 139: holder ${k} put of ${n} docs answered ${render_canonical(got)#[..300]}')
				break
			}
			eprintln('idle window 139: holder ${k} put ${n} docs in ${time.since(t0).milliseconds()} ms')
			(*turns)++
		}
	}
	store_stdlib_builtin_inner('store-close', [hx]) or {}
}

fn test_a_client_that_opens_behind_a_long_turn_still_heartbeats() {
	if !os.exists(testenv.cx_bin()) {
		eprintln('idle window 139: SKIP — no cx binary')
		return
	}
	xport, cdid, tmp, mut proc := iw139_boot()
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	// three holders of 20,000 documents (a put of 65,536 had its connection reset; 30,000 hold
	// 5-16 s on box-d3): the holders' turns queue back to back in
	// the daemon's arrival-order gate, so each frame of the client's (its M1, M3, [session])
	// waits behind them
	n := (os.getenv_opt('CX_IW139_HOLD_DOCS') or { '20000' }).int()
	k := (os.getenv_opt('CX_IW139_HOLDERS') or { '3' }).int()
	mut started := []int{len: k}
	mut stop := 0
	mut turns := []int{len: k}
	mut hs := []thread{}
	for i in 0 .. k {
		hs << spawn iw139_holder(xport, cdid, i, n, unsafe { &started[i] }, &stop,
			unsafe { &turns[i] })
	}
	// the idle client opens just after every holder's first put is on the wire
	for _ in 0 .. 1200 {
		if started.all(it != 0) {
			break
		}
		time.sleep(50 * time.millisecond)
	}
	time.sleep(150 * time.millisecond)
	t0 := time.now()
	r, lv := iw139_put_after_idle_lv(xport, cdid, 800, 'b800')
	took := time.since(t0).milliseconds()
	stop = 1
	hs.wait()
	eprintln('idle window 139: behind ${k} holders of ${n} docs (turns ${turns}): open + 800 ms idle + put 10 took ${took} ms; the session read liveness-ms ${lv}')
	log := os.read_file(os.join_path(tmp, 'daemon.log')) or { '' }
	missed := log.count('missed the liveness window')
	assert lv == 300, 'the session opened behind long turns read liveness-ms ${lv} (want 300: its [session] reply waited for, so its heartbeat runs)'
	assert r == '', 'behind long turns, idle 800 ms: ${r} (holder turns ${turns}) | daemon: ${log}'
	assert missed == 0, 'the daemon swept ${missed} connection(s) of a client that opened behind a long turn and idled 800 ms (want 0: it reads the window late and heartbeats) | daemon: ${log}'
}

// S2c (a): a daemon that closes the session while the client reads its limits fails the attach by
// name — connect answered none there, and its caller wrote its request on the torn-down session's
// nil handle
fn test_a_session_closed_reading_its_limits_fails_the_attach() {
	mut l := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
	port := l.addr() or { panic('addr') }.port() or { panic('port') }
	mut s := iw139_stub_session(port)
	th := spawn iw139_stub_peer(mut l, s.next_stream + 1, 200, true)
	got := xcl_after_attach_locked(mut s)
	th.wait()
	l.close() or {}
	assert !s.connected, 'the session read closed but is still marked connected'
	e := got or { cx.mk_string('none') }
	assert render_canonical(e).contains('closed reading the session limits'), 'the attach answered ${render_canonical(e)} (want CXER1101 xsp attach: closed reading the session limits)'
}

// S2c: 200 handles opened (their sessions heartbeat), 100 closed and 100 dropped unclosed: every
// heartbeat thread ends within the beat span (60 s) + the window — none outlives its session
fn test_two_hundred_handles_opened_and_dropped_leave_no_heartbeat() {
	if !os.exists(testenv.cx_bin()) {
		eprintln('idle window 139: SKIP — no cx binary')
		return
	}
	// a 3,000 ms window: 200 sessions ping once a second each (at 300 ms, every 100 ms: load1 ~105
	// on box-d3's 8 cores, a neighbour to every suite file beside it)
	xport, cdid, tmp, mut proc := iw139_boot_window(3000)
	defer {
		proc.signal_kill()
		os.rmdir_all(tmp) or {}
	}
	idopts := cx.mk_map([
		sw_kv('xsp-did', cx.mk_string(cdid)),
		sw_kv('xsp-seed-env', cx.mk_string('CX_IW139_CSEED')),
	])
	// each session's own heartbeat, read right after its open: a count of the live threads at the
	// end would miss the first ones' (they end 60 s after their last answer, and 200 opens take
	// 30-320 s on box-d3 as its load runs)
	mut hs := []cx.Node{}
	mut beating := 0
	for i in 0 .. 200 {
		hx := store_stdlib_builtin_inner('store-open-opts', [
			cx.mk_string('cx-store+xsp://127.0.0.1:${xport}/main'),
			idopts,
		]) or { panic('open ${i}: ${err}') }
		assert !is_err_value(hx), 'open ${i}: ${render_canonical(hx)}'
		ms, _, ok := store_get_open(hx)
		if ok && ms.remote != unsafe { nil } && ms.remote.xsp != unsafe { nil }
			&& ms.remote.xsp.beating {
			beating++
		}
		hs << hx
	}
	assert beating == 200, '${beating} of 200 sessions heartbeating right after their open (want 200: each attach read the window)'
	for i in 0 .. 100 {
		store_stdlib_builtin_inner('store-close', [hs[i]]) or {}
	}
	hs.clear()
	t0 := time.now()
	// cx-platform-store#198: the bound is the beat span + the window + any time this process did not
	// run: beside the test-v pool on box-p one 500 ms sleep of this loop took ~87 s (151 s read against
	// a 64 s bound; the runner SIGSTOPs a cell's processes for a timed row), so the loop ended before
	// any heartbeat thread had woken to see its span over, and read all 100 live. A sleep that took
	// more than 1 s over its 500 ms adds what it took over to the bound
	mut stalled := i64(0)
	for xcl_beats_live() > 0 && time.since(t0).milliseconds() < xcl_beat_span_ms + 4000 + stalled {
		s0 := time.now()
		time.sleep(500 * time.millisecond)
		over := time.since(s0).milliseconds() - 500
		if over > 1000 {
			stalled += over
		}
	}
	left := xcl_beats_live()
	assert left == 0, '${left} heartbeat thread(s) still running ${time.since(t0).milliseconds()} ms after 100 handles were dropped (want 0 within the 60 s span + the window; the loop stalled ${stalled} ms)'
	eprintln('idle window 139: 200 handles, ${beating} heartbeating at open, all ended ${time.since(t0).milliseconds()} ms after the drop')
}

// a port taken between iw139_free_ports and store-serve's bind (box-2 store-put28/m1 run 3: the
// 200-handle row's daemon read E_NET_ADDR_IN_USE on 127.0.0.1:62498) boots again on a fresh pair:
// hold a listener on the first xsp port, then on the first http port, and boot with each
fn test_a_boot_whose_port_was_taken_boots_again_on_a_fresh_pair() {
	if !os.exists(testenv.cx_bin()) {
		eprintln('idle window 139: SKIP — no cx binary')
		return
	}
	for which in ['xsp', 'http'] {
		mut held := net.listen_tcp(.ip, '127.0.0.1:0') or { panic('listen: ${err}') }
		hport := int(held.addr() or { panic('addr') }.port() or { panic('port') })
		other, _ := iw139_free_ports()
		cport := if which == 'http' { hport } else { other }
		xp := if which == 'xsp' { hport } else { other }
		xport, cdid, tmp, mut proc, tries := iw139_boot_ports(300, cport, xp)
		held.close() or {}
		assert tries >= 2, '${which} port ${hport} held: the boot came up on try ${tries} (want >= 2: the first could not bind)'
		assert xport != hport, '${which}: the daemon serves xsp on the held port ${hport}'
		r := iw139_put_after_idle(xport, cdid, 0, 'p${which}')
		assert r == '', '${which} port held: put 10 after the re-boot answered ${r}'
		eprintln('idle window 139: ${which} port ${hport} held -> up on try ${tries}, put 10 answered')
		proc.signal_kill()
		proc.wait()
		proc.close()
		os.rmdir_all(tmp) or {}
	}
}
